import AlloyCore
@testable import AlloyRemote
import AlloyRPC
import Foundation
import Testing

extension Handshake.Windows {
    /// 256 KiB on every channel (so tests can use any channel with `Mux.initialCredit`); not a handshake default.
    static let uniform = Handshake.Windows(control: 256 * 1024, blob: 256 * 1024, other: 256 * 1024)
}

/// What went over a wire, decoded; `events` yields once per frame so tests can await without polling.
private final class Tap: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder = FrameDecoder()
    private var seen: [Frame] = []
    private var waiters: [(predicate: ([Frame]) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []
    let events: AsyncStream<Frame>
    private let eventsContinuation: AsyncStream<Frame>.Continuation
    init() { (events, eventsContinuation) = AsyncStream.makeStream() }
    func record(_ data: Data) {
        let frames = lock.withLock { (try? decoder.append(data)) ?? [] }
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            seen += frames
            let done = waiters.filter { $0.predicate(seen) }.map(\.continuation)
            waiters.removeAll { $0.predicate(seen) }
            return done
        }
        for frame in frames { eventsContinuation.yield(frame) }
        for continuation in ready { continuation.resume() }
    }
    var frames: [Frame] { lock.withLock { seen } }

    /// Returns once the frames seen so far satisfy `predicate` (at once if they already do).
    func wait(until predicate: @escaping ([Frame]) -> Bool) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = lock.withLock { () -> Bool in
                if predicate(seen) { return true }
                waiters.append((predicate, continuation))
                return false
            }
            if now { continuation.resume() }
        }
    }
}

/// Two muxes joined back to back: A is the client, B the daemon. `tapAB` sees what A sends, `tapBA` what B sends.
private func pair(windowA: Handshake.Windows = .uniform, windowB: Handshake.Windows = .uniform)
    -> (a: Mux, b: Mux, tapAB: Tap, tapBA: Tap) {
    let (bIn, toB) = AsyncStream<Data>.makeStream()
    let (aIn, toA) = AsyncStream<Data>.makeStream()
    let tapAB = Tap()
    let tapBA = Tap()
    let a = Mux(send: { tapAB.record($0); toB.yield($0) }, incoming: aIn, role: .client, localWindow: windowA, peerWindow: windowB)
    let b = Mux(send: { tapBA.record($0); toA.yield($0) }, incoming: bIn, role: .daemon, localWindow: windowB, peerWindow: windowA)
    return (a, b, tapAB, tapBA)
}

/// A control frame as the wire carries it: type, channel, and for a grant the amount.
private func controlFrame(_ type: UInt8, channel: UInt32, amount: UInt32? = nil, flag: UInt8? = nil) -> Data {
    var payload = Data([type])
    Frame.appendBE(channel, to: &payload)
    if let amount { Frame.appendBE(amount, to: &payload) }
    if let flag { payload.append(flag) }
    return Frame(channel: 0, kind: .control, payload: payload).encoded()
}

private func isControl(_ frame: Frame, _ type: UInt8, channel: UInt32? = nil) -> Bool {
    guard frame.kind == .control, frame.channel == 0, frame.payload.first == type, frame.payload.count >= 5 else { return false }
    guard let channel else { return true }
    return Array(frame.payload[1..<5]) == [UInt8(channel >> 24), UInt8(truncatingIfNeeded: channel >> 16),
                                          UInt8(truncatingIfNeeded: channel >> 8), UInt8(truncatingIfNeeded: channel)]
}

/// A round trip over channel 1 of a pair: when `round()` returns, everything either side sent before it has been processed by
/// the other (the wire is ordered), so tests need no sleeps.
private final class RoundTrip: @unchecked Sendable {
    private let aCh: MuxChannel
    private let bCh: MuxChannel
    private var aIn: AsyncStream<Data>.Iterator
    private var bIn: AsyncStream<Data>.Iterator
    init(_ a: Mux, _ b: Mux) async {
        aCh = await a.open(1)
        bCh = await b.open(1)
        aIn = aCh.incoming.makeAsyncIterator()
        bIn = bCh.incoming.makeAsyncIterator()
    }
    func round() async throws {
        try await aCh.send(Data("a".utf8))
        _ = await bIn.next()
        try await bCh.send(Data("b".utf8))
        _ = await aIn.next()
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private final class Reasons: @unchecked Sendable {
    let stream: AsyncStream<MuxCloseReason>
    private let continuation: AsyncStream<MuxCloseReason>.Continuation
    init() { (stream, continuation) = AsyncStream.makeStream() }
    var callback: @Sendable (MuxCloseReason) -> Void { { [continuation] in continuation.yield($0) } }
    func first() async -> MuxCloseReason? { for await reason in stream { return reason }; return nil }
}

@Suite struct MuxTests {
    @Test func jsonRPCOverMuxChannel() async throws {
        let (a, b, _, _) = pair()
        let server = JSONRPCConnection(channel: await b.open(1))
        await server.onRequest { method, _ in .success(.string("pong:" + method)) }
        await server.start()
        let client = JSONRPCConnection(channel: await a.open(1))
        await client.start()
        let result = try await client.request("ping", nil)
        #expect(result == .string("pong:ping"))
        await client.close()
        await server.close()
        await a.close()
        await b.close()
    }

    /// A binary message that fits the window is delivered whole, however little credit is left when it is sent: stream items
    /// are decoded one delivery at a time.
    @Test func binaryMessageThatFitsTheWindowIsNotCutByLowCredit() async throws {
        let (a, b, _, _) = pair()
        let aOut = await a.openNew()
        let bIn = await b.open(aOut.id)
        let sizes = [200_000, 100_000, 60_000, 30_000]  // 256 KiB window: the second does not fit what the first left
        let received = Task { () -> [Int] in
            var got: [Int] = []
            for await chunk in bIn.binary { got.append(chunk.count); if got.count == sizes.count { break } }
            return got
        }
        for size in sizes { try await aOut.sendBinary(Data(count: size)) }
        #expect(await received.value == sizes)
        await a.close()
        await b.close()
    }

    @Test func largeBinaryDoesNotStarveJSON() async throws {
        let (a, b, tap, _) = pair()
        let bulkIn = await b.open(2)
        let pingIn = await b.open(1)
        let aBulk = await a.open(2)
        let aPing = await a.open(1)
        let total = 64 << 20
        let received = Task { () -> Int in
            var n = 0
            for await chunk in bulkIn.binary { n += chunk.count; if n >= total { break } }
            return n
        }
        let pingArrived = Task { () -> Data? in
            for await data in pingIn.incoming { return data }
            return nil
        }
        let sender = Task { try await aBulk.sendBinary(Data(count: total)) }
        // Wait until the bulk transfer is on the wire.
        for await frame in tap.events where frame.channel == 2 { break }
        let mark = tap.frames.count
        try await aPing.send(Data("ping".utf8))
        let frames = tap.frames
        let pingIndex = try #require(frames.firstIndex { $0.channel == 1 && $0.kind == .json })
        #expect(pingIndex - mark <= 2)
        #expect(await pingArrived.value == Data("ping".utf8))
        try await sender.value
        #expect(await received.value == total)
        await a.close()
        await b.close()
    }

    @Test func creditStopsSenderUntilGranted() async throws {
        let tap = Tap()
        let (aIn, aFeed) = AsyncStream<Data>.makeStream()
        let a = Mux(send: { tap.record($0) }, incoming: aIn, localWindow: .uniform, peerWindow: .uniform)
        let ch = await a.open(2)
        let other = await a.open(1)
        let size = Mux.initialCredit * 2
        let sender = Task { try await ch.sendBinary(Data(count: size)) }
        var sent = 0
        for await frame in tap.events where frame.channel == 2 {
            sent += frame.payload.count
            if sent == Mux.initialCredit { break }
        }
        // A frame on another channel comes out; channel 2 does not move without credit.
        try await other.send(Data("x".utf8))
        #expect(tap.frames.filter { $0.channel == 2 }.reduce(0) { $0 + $1.payload.count } == Mux.initialCredit)
        aFeed.yield(controlFrame(1, channel: 2, amount: UInt32(Mux.initialCredit)))
        try await sender.value
        #expect(tap.frames.filter { $0.channel == 2 }.reduce(0) { $0 + $1.payload.count } == size)
        await a.close()
    }

    @Test func largeJSONRPCSplitAcrossFrames() async throws {
        let (a, b, _, _) = pair()
        let server = JSONRPCConnection(channel: await b.open(1))
        await server.onRequest { _, params in .success(params?["text"] ?? .null) }
        await server.start()
        let client = JSONRPCConnection(channel: await a.open(1))
        await client.start()
        let text = String(repeating: "x", count: 1 << 20)
        let result = try await client.request("echo", .object(["text": .string(text)]), timeout: .seconds(30))
        #expect(result == .string(text))
        await client.close()
        await server.close()
        await a.close()
        await b.close()
    }

    @Test func inboundOverCreditFailsMux() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform)
        let ch = await mux.open(1)
        feed.yield(Frame(channel: 1, kind: .binary, payload: Data(count: Mux.initialCredit + 1)).encoded())
        for await _ in ch.binary {}  // ends when the mux fails
        await #expect(throws: MuxError.self) { try await ch.send(Data("x".utf8)) }
    }

    @Test func tooManyUnknownChannelsFailsMux() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform)
        let ch = await mux.open(1)
        for id in 0...UInt32(Mux.maxUnopenedChannels) {
            feed.yield(Frame(channel: 100 + id, kind: .json, payload: Data("x".utf8)).encoded())
        }
        for await _ in ch.incoming {}
        await #expect(throws: MuxError.self) { try await ch.send(Data("x".utf8)) }
    }

    @Test func closeEndsPeerChannelAndFailsPendingSends() async throws {
        let (a, b, _, _) = pair()
        let aCh = await a.open(1)
        let bCh = await b.open(1)
        // More than the credit, so the send is pending (nobody reads on b).
        let pending = Task { try await aCh.sendBinary(Data(count: Mux.initialCredit * 2)) }
        let eof = Task { () -> Bool in
            for await _ in bCh.incoming {}
            return true
        }
        try await Task.sleep(for: .milliseconds(50))
        await bCh.close()
        #expect(await eof.value)
        await #expect(throws: MuxError.self) { try await pending.value }
        // The peer's side is closed too: new sends fail, and its readers see EOF.
        await #expect(throws: MuxError.self) { try await aCh.send(Data("x".utf8)) }
        var sawData = false
        for await _ in aCh.incoming { sawData = true }
        #expect(!sawData)
        await a.close()
        await b.close()
    }

    @Test func dataDiscardedOnClosedChannelGrantsNothing() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let tap = Tap()
        let mux = Mux(send: { tap.record($0) }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform)
        let closedCh = await mux.open(1)
        let live = await mux.open(2)
        await closedCh.close()
        feed.yield(Frame(channel: 1, kind: .binary, payload: Data(count: 1000)).encoded())
        // Half a window, so consuming it makes the mux send a grant for 2 (grants are coalesced), after the data for 1 was seen.
        feed.yield(Frame(channel: 2, kind: .binary, payload: Data(count: Mux.initialCredit / 2)).encoded())
        for await _ in live.binary { break }
        await tap.wait { $0.contains { isControl($0, 1) } }
        let grants = tap.frames.filter { isControl($0, 1) }.map { Array($0.payload[1..<5]) }
        #expect(grants == [[0, 0, 0, 2]])
        await mux.close()
    }

    @Test func unopenedChannelClosedByPeerReleasesSlotAndIsAcked() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let tap = Tap()
        let mux = Mux(send: { tap.record($0) }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform)
        // 3 rounds of 40 ids: data (uses a slot) then the peer's close (releases it). Without release this passes 64 and fails.
        for round in 0..<3 {
            for i in 0..<40 {
                let id = UInt32(100 + round * 40 + i)
                feed.yield(Frame(channel: id, kind: .json, payload: Data("x".utf8)).encoded())
                feed.yield(controlFrame(2, channel: id))
            }
        }
        var acks = 0
        for await frame in tap.events where isControl(frame, 3) {
            acks += 1
            if acks == 120 { break }
        }
        #expect(acks == 120)
        let ch = await mux.open(1)
        try await ch.send(Data("x".utf8))  // the mux is still up
        await mux.close()
    }

    @Test func noStaleCreditAcrossChannelReuse() async throws {
        let (a, b, _, _) = pair()
        let aCh = await a.open(1)
        let bCh = await b.open(1)
        let pending = Task { try? await aCh.sendBinary(Data(count: Mux.initialCredit * 2)) }
        try await Task.sleep(for: .milliseconds(50))
        await bCh.close()
        _ = await pending.value
        await aCh.close()
        try await Task.sleep(for: .milliseconds(50))
        let a2 = await a.open(1)
        let b2 = await b.open(1)
        let total = Mux.initialCredit * 3
        let received = Task { () -> Int in
            var n = 0
            for await chunk in b2.binary { n += chunk.count; if n >= total { break } }
            return n
        }
        try await a2.sendBinary(Data(count: total))
        #expect(await received.value == total)
        await a.close()
        await b.close()
    }

    @Test func onCloseRunsWhenDecodeFailsWithoutEOF() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let reasons = Reasons()
        let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform, onClose: reasons.callback)
        feed.yield(Data([0, 0, 0, 1, 9, 0, 0, 0, 0]))  // kind 9 does not exist; the stream itself stays open
        #expect(await reasons.first() == .decodeError)
        _ = mux
    }

    @Test func closeOfUnopenedChannelsUsesNoSlot() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let tap = Tap()
        let mux = Mux(send: { tap.record($0) }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform)
        // Far more closes than unopened slots: they are ignored, so the mux stays up.
        for id in 0..<UInt32(Mux.maxUnopenedChannels * 3) {
            feed.yield(controlFrame(2, channel: 100 + id))
        }
        let ch = await mux.open(1)
        try await ch.send(Data("x".utf8))  // would throw .closed if the mux had failed
        await mux.close()
    }

    @Test func channelCanBeReopenedAfterBothSidesClose() async throws {
        let (a, b, _, _) = pair()
        let aCh = await a.open(1)
        let bCh = await b.open(1)
        await aCh.close()
        for await _ in bCh.incoming {}  // peer sees EOF
        await bCh.close()
        try await Task.sleep(for: .milliseconds(50))
        let again = await a.open(1)
        let peer = await b.open(1)
        #expect(again !== aCh)
        try await again.send(Data("hi".utf8))
        var got: Data?
        for await chunk in peer.incoming { got = chunk; break }
        #expect(got == Data("hi".utf8))
        await a.close()
        await b.close()
    }

    // MARK: - Close-ack, ids, typed control, windows

    @Test func channelIDsAreNeverReused() async throws {
        let (a, b, _, _) = pair()
        let sync = await RoundTrip(a, b)
        let baseline = await a.channelCount
        let first = await a.openNew()
        let second = await a.openNew()
        #expect([first.id, second.id] == [3, 5])  // client: odd, from 3
        let theirs = await b.openNew()
        #expect(theirs.id == 4)  // daemon: even, from 4
        // Data and a close, then the ack: the id is forgotten, yet never handed out again.
        try await first.send(Data("x".utf8))  // B never opens it: data only, then the close
        await first.close()
        try await sync.round()
        #expect(await a.channelCount == baseline + 1)  // only `second` is left
        let third = await a.openNew()
        #expect(third.id == 7)
        await a.close()
        await b.close()
    }

    @Test func lateCloseNeverHitsAReopenedChannel() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let tap = Tap()
        let mux = Mux(send: { tap.record($0) }, incoming: feedIn, role: .client, localWindow: .uniform, peerWindow: .uniform)
        let old = await mux.openNew()
        await old.close()
        feed.yield(controlFrame(3, channel: old.id, flag: 0))  // the ack: the id is forgotten
        let fresh = await mux.openNew()
        #expect(fresh.id != old.id)
        // A late close for the old id (the peer was slow): acked, and the new channel is untouched.
        feed.yield(controlFrame(2, channel: old.id))
        await tap.wait { $0.contains { isControl($0, 3, channel: old.id) } }
        try await fresh.send(Data("still open".utf8))
        let data = tap.frames.first { $0.channel == fresh.id }
        #expect(data?.payload == Data("still open".utf8))
        await mux.close()
    }

    @Test func unknownControlTypeFailsMux() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let reasons = Reasons()
        let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform, onClose: reasons.callback)
        let ch = await mux.open(1)
        feed.yield(controlFrame(9, channel: 1))
        #expect(await reasons.first() == .protocolViolation)
        await #expect(throws: MuxError.self) { try await ch.send(Data("x".utf8)) }
    }

    @Test func wrongLengthControlFailsMux() async throws {
        // A grant without its amount, an empty control frame, and a close for channel 0 and a short ack are all violations.
        let bad: [Data] = [
            controlFrame(1, channel: 1),
            Frame(channel: 0, kind: .control, payload: Data()).encoded(),
            controlFrame(2, channel: 0),
            controlFrame(3, channel: 1),  // an ack without its flag byte
        ]
        for frame in bad {
            let (feedIn, feed) = AsyncStream<Data>.makeStream()
            let reasons = Reasons()
            let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform, onClose: reasons.callback)
            feed.yield(frame)
            #expect(await reasons.first() == .protocolViolation)
            _ = mux
        }
    }

    @Test func closeReleasesHandles() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        _ = feed
        let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform)
        weak var weakChannel: MuxChannel?
        do {
            let channel = await mux.open(1)
            weakChannel = channel
            #expect(weakChannel != nil)
        }
        await mux.close()
        #expect(weakChannel == nil)
        #expect(await mux.channelCount == 0)
    }

    @Test func onCloseCarriesReason() async throws {
        // clean: close()
        do {
            let (feedIn, _) = AsyncStream<Data>.makeStream()
            let reasons = Reasons()
            let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform, onClose: reasons.callback)
            await mux.close()
            #expect(await reasons.first() == .clean)
        }
        // clean: the stream ends
        do {
            let (feedIn, feed) = AsyncStream<Data>.makeStream()
            let reasons = Reasons()
            let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform, onClose: reasons.callback)
            feed.finish()
            #expect(await reasons.first() == .clean)
            _ = mux
        }
        // decode error
        do {
            let (feedIn, feed) = AsyncStream<Data>.makeStream()
            let reasons = Reasons()
            let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform, onClose: reasons.callback)
            feed.yield(Data([0, 0, 0, 1, 9, 0, 0, 0, 0]))
            #expect(await reasons.first() == .decodeError)
            _ = mux
        }
        // protocol violation: over the window
        do {
            let (feedIn, feed) = AsyncStream<Data>.makeStream()
            let reasons = Reasons()
            let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform, onClose: reasons.callback)
            _ = await mux.open(1)
            feed.yield(Frame(channel: 1, kind: .json, payload: Data(count: Mux.initialCredit + 1)).encoded())
            #expect(await reasons.first() == .protocolViolation)
        }
        // send failure
        do {
            struct Broken: Error {}
            let (feedIn, _) = AsyncStream<Data>.makeStream()
            let reasons = Reasons()
            let mux = Mux(send: { _ in throw Broken() }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform, onClose: reasons.callback)
            let ch = await mux.open(1)
            await #expect(throws: Broken.self) { try await ch.send(Data("x".utf8)) }
            #expect(await reasons.first() == .sendFailure)
        }
    }

    @Test func failAllRunsOnClose() async throws {
        // The failure path (not `close()`) ends the mux, fails pending sends, and runs onClose exactly once.
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let counter = Counter()
        let reasons = Reasons()
        let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform, onClose: { reason in
            counter.increment()
            reasons.callback(reason)
        })
        let ch = await mux.open(1)
        let pending = Task { try await ch.sendBinary(Data(count: Mux.initialCredit * 2)) }  // blocks on credit
        try await Task.sleep(for: .milliseconds(50))
        feed.yield(controlFrame(9, channel: 1))
        #expect(await reasons.first() == .protocolViolation)
        await #expect(throws: MuxError.self) { try await pending.value }
        await mux.close()  // already ended: no second onClose
        try await Task.sleep(for: .milliseconds(50))
        #expect(counter.value == 1)
    }

    @Test func localCloseWithoutDataIsReclaimedAfterAck() async throws {
        let (a, b, tapAB, tapBA) = pair()
        let sync = await RoundTrip(a, b)
        let baseline = await a.channelCount
        let ch = await a.openNew()
        #expect(await a.channelCount == baseline + 1)
        await ch.close()
        #expect(await a.channelCount == baseline + 1)  // not yet: the peer has not acked
        try await sync.round()
        #expect(await a.channelCount == baseline)  // the peer knew nothing of the id, acked all the same
        #expect(tapAB.frames.filter { isControl($0, 2, channel: ch.id) }.count == 1)
        #expect(tapBA.frames.filter { isControl($0, 3, channel: ch.id) }.count == 1)
        await a.close()
        await b.close()
    }

    @Test func idReopensAfterCloseWithNoData() async throws {
        let (a, b, _, _) = pair()
        let sync = await RoundTrip(a, b)
        let ch = await a.open(2)  // a reserved id; the peer never opened it
        await ch.close()
        try await sync.round()
        let again = await a.open(2)
        #expect(again !== ch)
        let peer = await b.open(2)
        try await again.send(Data("hi".utf8))
        var got: Data?
        for await chunk in peer.incoming { got = chunk; break }
        #expect(got == Data("hi".utf8))
        await a.close()
        await b.close()
    }

    @Test func ackIsNeverAcked() async throws {
        let (a, b, tapAB, tapBA) = pair()
        let sync = await RoundTrip(a, b)
        let ch = await a.openNew()
        let peer = await b.open(ch.id)
        try await ch.send(Data("x".utf8))
        await ch.close()
        for _ in 0..<3 { try await sync.round() }  // plenty of time for a ping-pong to show
        // One close one way, one ack back, and nothing else of that kind.
        #expect(tapAB.frames.filter { $0.kind == .control && $0.payload.first == 2 }.count == 1)
        #expect(tapBA.frames.filter { $0.kind == .control && $0.payload.first == 3 }.count == 1)
        #expect(!tapAB.frames.contains { $0.kind == .control && $0.payload.first == 3 })
        // The peer then closes its end: one more close, one more ack, still no echo of acks.
        await peer.close()
        for _ in 0..<3 { try await sync.round() }
        #expect(tapBA.frames.filter { $0.kind == .control && $0.payload.first == 2 }.count == 1)
        #expect(tapAB.frames.filter { $0.kind == .control && $0.payload.first == 3 }.count == 1)
        #expect(tapBA.frames.filter { $0.kind == .control && $0.payload.first == 3 }.count == 1)
        await a.close()
        await b.close()
    }

    @Test func strayAckGetsNoAnswer() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let tap = Tap()
        let mux = Mux(send: { tap.record($0) }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform)
        feed.yield(controlFrame(3, channel: 77, flag: 0))
        let ch = await mux.open(1)
        try await ch.send(Data("x".utf8))
        #expect(!tap.frames.contains { $0.kind == .control })
        await mux.close()
    }

    @Test func pendingGrantsCapFailsMux() async throws {
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let (gateStream, gate) = AsyncStream<Void>.makeStream()
        let reasons = Reasons()
        // The wire never drains: every close the peer sends queues an ack.
        let mux = Mux(send: { _ in for await _ in gateStream {} }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform, onClose: reasons.callback)
        for id in 0..<UInt32(Mux.maxPendingControl + 8) { feed.yield(controlFrame(2, channel: 100 + id)) }
        #expect(await reasons.first() == .protocolViolation)
        gate.finish()
        _ = mux
    }

    @Test func grantsAreCoalesced() async throws {
        let (a, b, tapAB, tapBA) = pair()
        let sender = await a.openNew()
        let receiver = await b.open(sender.id)
        let messages = 1024
        let size = 4096  // 4 MiB in small pieces: an uncoalesced receiver would grant once per piece
        let received = Task { () -> Int in
            var n = 0
            for await chunk in receiver.binary { n += chunk.count; if n >= messages * size { break } }
            return n
        }
        for _ in 0..<messages { try await sender.sendBinary(Data(count: size)) }
        #expect(await received.value == messages * size)
        let data = tapAB.frames.filter { $0.channel == sender.id && $0.kind == .binary }.count
        let grants = tapBA.frames.filter { $0.kind == .control && $0.payload.first == 1 }.count
        #expect(data >= messages)
        // One per half window consumed (128 KiB): 4 MiB is 32 of them, one more at most for rounding.
        #expect(grants >= 1 && grants <= messages * size / (Mux.initialCredit / 2) + 1)
        await a.close()
        await b.close()
    }

    @Test func windowNegotiatedInHandshake() async throws {
        // Defaults: 256 KiB for control, 4 MiB for blobs, 256 KiB for the rest.
        let defaults = Handshake(appVersion: HostPaths.version, role: .client).window
        #expect(defaults == Handshake.Windows(control: 256 * 1024, blob: 4 * 1024 * 1024, other: 256 * 1024))
        #expect(Handshake.decode(Data(#"{"protocolMajor":1,"appVersion":"x","role":"client"}"#.utf8))?.window == defaults)

        // The daemon's answer carries its own window; a window outside the sane range is refused.
        let client = Handshake(appVersion: HostPaths.version, role: .client, window: .init(control: 16 * 1024, blob: 32 * 1024, other: 64 * 1024))
        let reply = HandshakeReply.answer(to: client.line().dropLast())
        let daemon = try #require(reply.handshake)
        #expect(daemon.window == defaults)
        let tiny = Handshake(appVersion: HostPaths.version, role: .client, window: .init(control: 1, blob: 32 * 1024, other: 64 * 1024))
        #expect(HandshakeReply.answer(to: tiny.line().dropLast()).error != nil)

        // Each side's mux takes its receive window from its own handshake and its send credit from the peer's: the daemon
        // (B) may send exactly what the client (A) declared, per channel.
        let (a, b, _, tapBA) = pair(windowA: client.window, windowB: daemon.window)
        let control = await b.open(Handshake.controlChannel)
        let blob = await b.open(Handshake.blobChannel)
        let other = await b.open(9)
        let big = Data(count: 1 << 20)
        let sends = [Task { try? await control.sendBinary(big) }, Task { try? await blob.sendBinary(big) },
                     Task { try? await other.sendBinary(big) }]
        func bytes(_ frames: [Frame], _ channel: UInt32) -> Int {
            frames.filter { $0.channel == channel && $0.kind == .binary }.reduce(0) { $0 + $1.payload.count }
        }
        await tapBA.wait { bytes($0, 1) == 16 * 1024 && bytes($0, 2) == 32 * 1024 && bytes($0, 9) == 64 * 1024 }
        // Nothing more follows (a frame on a fourth channel flushes the scheduler).
        let marker = await b.open(11)
        try await marker.send(Data("m".utf8))
        let frames = tapBA.frames
        #expect(bytes(frames, 1) == 16 * 1024)
        #expect(bytes(frames, 2) == 32 * 1024)
        #expect(bytes(frames, 9) == 64 * 1024)
        // And the receiving side enforces its own window: A may not take more than 16 KiB unconsumed on channel 1.
        let (feedIn, feed) = AsyncStream<Data>.makeStream()
        let reasons = Reasons()
        let strict = Mux(send: { _ in }, incoming: feedIn, role: .client, localWindow: client.window, peerWindow: daemon.window,
                         onClose: reasons.callback)
        _ = await strict.open(1)
        feed.yield(Frame(channel: 1, kind: .binary, payload: Data(count: 16 * 1024 + 1)).encoded())
        #expect(await reasons.first() == .protocolViolation)
        for task in sends { task.cancel() }
        await a.close()
        await b.close()
    }

    @Test func halfOpenPeerKeepsIDFromBeingReopened() async throws {
        let (a, b, _, _) = pair()
        let sync = await RoundTrip(a, b)
        let mine = await a.open(2)
        let theirs = await b.open(2)  // both sides hold channel 2
        await mine.close()
        try await sync.round()  // B acked while its handle is still open
        // A may not get a fresh channel 2 while B is half-open: it gets the closed one back, and sends fail.
        let again = await a.open(2)
        #expect(again === mine)
        await #expect(throws: MuxError.self) { try await again.send(Data("lost".utf8)) }
        // B's close arrives; it must not end anything new. Afterwards both sides can reopen and talk.
        await theirs.close()
        try await sync.round()
        let fresh = await a.open(2)
        #expect(fresh !== mine)
        let freshPeer = await b.open(2)
        try await fresh.send(Data("hello".utf8))
        var got: Data?
        for await chunk in freshPeer.incoming { got = chunk; break }
        #expect(got == Data("hello".utf8))
        try await freshPeer.send(Data("back".utf8))
        var back: Data?
        for await chunk in fresh.incoming { back = chunk; break }
        #expect(back == Data("back".utf8))
        await a.close()
        await b.close()
    }

    @Test func openAfterCloseStoresNoHandle() async throws {
        let (feedIn, _) = AsyncStream<Data>.makeStream()
        let mux = Mux(send: { _ in }, incoming: feedIn, localWindow: .uniform, peerWindow: .uniform)
        await mux.close()
        weak var weakChannel: MuxChannel?
        do {
            let channel = await mux.open(1)
            weakChannel = channel
            await #expect(throws: MuxError.self) { try await channel.send(Data("x".utf8)) }
            var sawData = false
            for await _ in channel.incoming { sawData = true }
            #expect(!sawData)
        }
        #expect(weakChannel == nil)
        #expect(await mux.channelCount == 0)
    }
}
