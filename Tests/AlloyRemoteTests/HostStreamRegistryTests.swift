import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing

/// Collects the frames of one stream channel on the client side of a back-to-back mux pair.
private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [StreamItem] = []
    private var task: Task<Void, Never>?
    let channel: MuxChannel

    init(_ channel: MuxChannel) {
        self.channel = channel
        task = Task { [weak self] in
            for await data in channel.binary {
                if let item = StreamFrame.decode(data) { self?.lock.withLock { self?.frames.append(item) } }
            }
        }
    }

    var items: [StreamItem] { lock.withLock { frames } }
    var seqs: [UInt64] { items.map(\.seq) }
    var texts: [String] { items.filter { $0.kind == StreamItem.dataKind }.map { String(decoding: $0.payload, as: UTF8.self) } }

    /// Waits (a failure guard, not a delay) until `count` frames arrived.
    func wait(count: Int) async -> Bool { await eventually(10) { items.count >= count } }
    func stop() { task?.cancel() }
}

@Suite(.serialized) final class HostStreamRegistryTests {
    private let markerDir = TempDir("idle-marker")
    private let previousMarker = Idle.markerOverride

    init() { Idle.markerOverride = markerDir.file("idle") }
    deinit { Idle.markerOverride = previousMarker }

    private static func idleDropCapture() -> (StreamRegistry, Locked<[@Sendable () -> Void]>) {
        let drops = Locked<[@Sendable () -> Void]>([])
        return (StreamRegistry(registerIdle: { drop in drops.withLock { $0.append(drop) } }), drops)
    }

    @Test func streamOutlivesItsConnection() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let a = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        a.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .agent, root: "/p", ringCap: 1 << 20)
        defer { stream.end(status: 0, detail: "") }
        stream.publish(StreamItem.dataKind, Data("one".utf8))
        let (_, first) = try await attachClient(registry, stream, after: 0, via: a, pair: pair)
        #expect(await first.wait(count: 1))
        // The connection ends: the stream, its ring and its process stay.
        a.closed()
        #expect(await eventually { !stream.hasSubscriber })
        #expect(registry.stream(stream.id) === stream)
        stream.publish(StreamItem.dataKind, Data("two".utf8))
        // Another connection (the Mac reconnected) continues from what it saw.
        let b = HostConnection(token: 2, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        b.identity = a.identity
        let (_, second) = try await attachClient(registry, stream, after: 1, via: b, pair: pair)
        #expect(await second.wait(count: 1))
        #expect(second.seqs == [2] && second.texts == ["two"])
        first.stop(); second.stop()
    }

    @Test func attachReplaysThenGoesLive() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .pty, root: "/p", ringCap: 1 << 20)
        defer { stream.end(status: 0, detail: "") }
        for text in ["a", "b", "c"] { stream.publish(StreamItem.dataKind, Data(text.utf8)) }
        let (result, collector) = try await attachClient(registry, stream, after: 0, via: connection, pair: pair)
        #expect(!result.gap && result.lastSeq == 3 && result.epoch == stream.epoch)
        stream.publish(StreamItem.dataKind, Data("d".utf8))
        stream.publish(StreamItem.dataKind, Data("e".utf8))
        #expect(await collector.wait(count: 5))
        // Replay first, then live, in order, each seq once.
        #expect(collector.seqs == [1, 2, 3, 4, 5] && collector.texts == ["a", "b", "c", "d", "e"])
        collector.stop()
    }

    /// An attach reports whether its first item starts a message (R14): a reader's assembler needs `afterGap` only when it does not.
    @Test func attachReportsWhetherItStartsOnAMessageBoundary() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .agent, root: "/p", ringCap: ReplayRing.agentCap, maxItemBytes: HostStream.maxMessageItem)
        defer { stream.end(status: 0, detail: "") }
        let small = Data("one".utf8)
        let long = Data(repeating: 7, count: HostStream.maxMessageItem * 2 + 500)
        stream.publishMessage(small)  // seq 1: data
        stream.publishMessage(long)   // seq 2, 3: continued; seq 4: data
        stream.publishMessage(small)  // seq 5: data
        for (after, boundary) in [(UInt64(0), true), (1, true), (2, false), (3, false), (4, true), (5, true)] as [(UInt64, Bool)] {
            let (result, collector) = try await attachClient(registry, stream, after: after, via: connection, pair: pair)
            #expect(result.atBoundary == boundary, "after \(after)")
            collector.stop()
        }
        // A live attach (after: nil) on a boundary: the next whole message is delivered, not dropped.
        let (live, liveItems) = try await attachClient(registry, stream, after: nil, via: connection, pair: pair)
        #expect(live.atBoundary && !live.gap)
        let next = Data("next message".utf8)
        stream.publishMessage(next)
        #expect(await liveItems.wait(count: 1))
        var assembler = StreamItemAssembler(afterGap: live.gap || !live.atBoundary)
        #expect(liveItems.items.compactMap { assembler.push($0) } == [next])
        liveItems.stop()

        // A stream whose message is still open when the reader attaches: only the torn tail is discarded.
        let mid = registry.create(kind: .agent, root: "/q", ringCap: ReplayRing.agentCap, maxItemBytes: HostStream.maxMessageItem)
        defer { mid.end(status: 0, detail: "") }
        mid.publishMessage(small)  // seq 1
        mid.publish(StreamItem.continuedKind, Data("head-".utf8))  // seq 2, the message is open
        let (torn, tornItems) = try await attachClient(registry, mid, after: nil, via: connection, pair: pair)
        #expect(!torn.atBoundary && !torn.gap)
        mid.publish(StreamItem.continuedKind, Data("middle-".utf8))  // seq 3
        mid.publish(StreamItem.dataKind, Data("tail".utf8))          // seq 4: completes the message the reader never saw the head of
        mid.publishMessage(next)                                       // seq 5
        #expect(await tornItems.wait(count: 3))
        var tornAssembler = StreamItemAssembler(afterGap: torn.gap || !torn.atBoundary)
        #expect(tornItems.items.compactMap { tornAssembler.push($0) } == [next])
        tornItems.stop()
    }

    /// Every stream's items are one fixed size, sized for the default window; a reader whose window is too small for them is refused
    /// rather than risk a torn message, and the daemon tells such a client of no stream features in the hello (B17).
    @Test func aSmallWindowIsRefusedAtAttachAndToldOfNoStreamFeatures() async throws {
        let normal = Handshake.Windows.otherDefault
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let (never, _) = AsyncStream<Data>.makeStream()
        let small = Handshake.Windows(control: normal, blob: normal, other: 64 << 10)
        let smallMux = Mux(send: { _ in }, incoming: never, role: .daemon, localWindow: Handshake.Windows(), peerWindow: small)
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: smallMux)
        connection.identity = .init(clientID: UUID(), clientName: "Small")
        let big = registry.create(kind: .agent, root: "/p", ringCap: 1 << 20, maxItemBytes: HostStream.maxMessageItem)
        defer { big.end(status: 0, detail: "") }
        do {
            _ = try await registry.attach(big.id, epoch: big.epoch, after: 0, connection: connection)
            Issue.record("a client whose window is too small for the items was attached")
        } catch { #expect((error as? JSONRPCError)?.code == -32602, "refused with the wrong error: \(error)") }
        #expect(HostInfoService.features(agentsAvailable: true, streamWindow: 64 << 10) == [])
        #expect(HostInfoService.features(agentsAvailable: true, streamWindow: normal) == ["pty", "agents", "whileAwayCursor"])
    }

    /// B17: the runs of continued items are dropped with the ring, never by count, so a reader's position in a message is never forgotten
    /// while the ring still holds the message.
    @Test func continuedRunsOutliveAnyCountWhileTheRingHoldsThem() async throws {
        let registry = StreamRegistry()
        // Small items, so that more runs than any count limit fit the ring.
        let stream = registry.create(kind: .agent, root: "/p", ringCap: 4 << 20, maxItemBytes: 1024)
        defer { stream.end(status: 0, detail: "") }
        let message = Data(repeating: 0x41, count: 1500)  // two items: one continued, one data
        for _ in 0 ..< 700 { stream.publishMessage(message) }
        // The first message's items are still in the ring: a reader that has seen only its first item is inside it.
        #expect(stream.ring.oldestSeq == 1, "the test needs the ring to still hold the first message")
        #expect(!stream.isAtBoundary(cursor: 1), "the oldest run was forgotten by count")
        #expect(stream.isAtBoundary(cursor: 2))
    }

    @Test func attachWithNilAfterIsLiveOnly() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .pty, root: "/p", ringCap: 1 << 20)
        defer { stream.end(status: 0, detail: "") }
        for text in ["a", "b", "c"] { stream.publish(StreamItem.dataKind, Data(text.utf8)) }
        let (result, collector) = try await attachClient(registry, stream, after: nil, via: connection, pair: pair)
        #expect(result.lastSeq == 3 && !result.gap)
        stream.publish(StreamItem.dataKind, Data("d".utf8))
        #expect(await collector.wait(count: 1))
        #expect(collector.seqs == [4] && collector.texts == ["d"])
        collector.stop()
    }

    @Test func gapSendsNoteThenOldest() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        // The smallest ring (4096 B) holds a handful of 400-byte items.
        let stream = registry.create(kind: .pty, root: "/p", ringCap: 4096)
        defer { stream.end(status: 0, detail: "") }
        for i in 0 ..< 30 { stream.publish(StreamItem.dataKind, Data(("\(i):" + String(repeating: "x", count: 400)).utf8)) }
        let ring = stream.ring
        let oldest = ring.oldestSeq
        #expect(oldest > 2 && ring.lastSeq == 30)
        let (result, collector) = try await attachClient(registry, stream, after: 0, via: connection, pair: pair)
        #expect(result.gap && result.oldest == oldest && result.lastSeq == 30)
        let expected = Int(30 - oldest + 1) + 1
        #expect(await collector.wait(count: expected))
        let items = collector.items
        // The note first, numbered just below the oldest item kept, then everything the ring holds, contiguous.
        #expect(items[0].kind == StreamItem.noteKind && items[0].seq == oldest - 1)
        #expect(String(decoding: items[0].payload, as: UTF8.self) == "earlier output trimmed")
        #expect(items.dropFirst().map(\.seq) == Array(oldest ... 30))
        collector.stop()
    }

    @Test func ackFreesRing() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .agent, root: "/p", ringCap: 1 << 20)
        defer { stream.end(status: 0, detail: "") }
        for text in ["a", "b", "c", "d"] { stream.publish(StreamItem.dataKind, Data(text.utf8)) }
        let (_, collector) = try await attachClient(registry, stream, after: 0, via: connection, pair: pair)
        #expect(await collector.wait(count: 4))
        let full = stream.ring.byteCount
        try registry.acknowledge(stream.id, through: 2, connection: connection)
        #expect(stream.ring.byteCount == full / 2)
        try registry.acknowledge(stream.id, through: 4, connection: connection)
        #expect(stream.ring.byteCount == 0)
        // Only the subscriber may acknowledge.
        let stranger = HostConnection(token: 9, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        #expect(throws: HostRPCError.notAttached) { try registry.acknowledge(stream.id, through: 4, connection: stranger) }
        collector.stop()
    }

    /// U1: a pty's ring is its scrollback. An ack must not evict it, or a reattach shows only the unacknowledged tail.
    @Test func ptyAckNeverEvictsTheRingSoAReattachReplaysItAll() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .pty, root: "/p", ringCap: 1 << 20)
        defer { stream.end(status: 0, detail: "") }
        for text in ["a", "b", "c", "d"] { stream.publish(StreamItem.dataKind, Data(text.utf8)) }
        let (_, first) = try await attachClient(registry, stream, after: 0, via: connection, pair: pair)
        #expect(await first.wait(count: 4))
        let full = stream.ring.byteCount
        try registry.acknowledge(stream.id, through: 4, connection: connection)
        #expect(stream.ring.byteCount == full, "a pty ack freed scrollback")
        first.stop()
        let again = HostConnection(token: 2, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        again.identity = connection.identity
        let (result, second) = try await attachClient(registry, stream, after: 0, via: again, pair: pair)
        #expect(!result.gap && result.oldest == 1)
        #expect(await second.wait(count: 4))
        #expect(second.texts == ["a", "b", "c", "d"])
        second.stop()
    }

    /// D1: an ended stream's ring is released when it is dropped (end-ack, `drop`, idle), and whoever holds a session for it is told.
    @Test func droppingAnEndedStreamReleasesItsRingAndTellsObservers() async throws {
        let pair = await BlobPair.make()
        let (registry, drops) = Self.idleDropCapture()
        let removed = Locked<[UUID]>([])
        registry.addRemovalObserver { id in removed.withLock { $0.append(id) } }
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        func full(_ kind: HostRPC.StreamKind) -> HostStream {
            let stream = registry.create(kind: kind, root: "/p", ringCap: 1 << 20)
            for _ in 0 ..< 20 { stream.publish(StreamItem.dataKind, Data(repeating: 7, count: 4096)) }
            return stream
        }
        // Acknowledged end of a pty (its ring was kept through the acks).
        let acked = full(.pty)
        acked.end(status: 0, detail: "")
        let (_, collector) = try await attachClient(registry, acked, after: 0, via: connection, pair: pair)
        #expect(await collector.wait(count: 21))
        try registry.acknowledge(acked.id, through: acked.ring.lastSeq, connection: connection)
        #expect(registry.stream(acked.id) == nil)
        #expect(acked.ring.byteCount == 0, "the end-acked pty kept its ring")
        // Dropped while running.
        let dropped = full(.pty)
        registry.drop(dropped.id)
        #expect(dropped.ring.byteCount == 0)
        // Ended and never acknowledged: released on idle.
        let detached = full(.agent)
        detached.end(status: 0, detail: "")
        #expect(detached.ring.byteCount > 0)
        for drop in drops.withLock({ $0 }) { drop() }
        #expect(detached.ring.byteCount == 0, "idle kept the ended stream's ring")
        #expect(Set(removed.withLock { $0 }) == [acked.id, dropped.id, detached.id])
        collector.stop()
    }

    /// D2: two tasks publishing messages to one stream (the event pump and an approval) must not interleave their chunks.
    @Test func concurrentPublishMessageNeverInterleavesChunks() async {
        let registry = StreamRegistry()
        let stream = registry.create(kind: .agent, root: "/p", ringCap: 32 << 20)
        defer { stream.end(status: 0, detail: "") }
        let big = Data((0 ..< (stream.itemLimit * 5 + 17)).map { UInt8($0 % 251) })
        let small = Data("small".utf8)
        await withTaskGroup(of: Void.self) { group in
            for round in 0 ..< 40 {
                group.addTask { stream.publishMessage(big) }
                group.addTask { stream.publishMessage(small); _ = round }
            }
        }
        let resume = stream.ring.resume(after: 0)
        guard case .items(let entries) = resume else { Issue.record("gap"); return }
        var assembler = StreamItemAssembler()
        var messages: [Data] = []
        for entry in entries {
            guard let item = StreamFrame.decode(entry.payload) else { continue }
            if let whole = assembler.push(item) { messages.append(whole) }
        }
        #expect(messages.count == 80)
        #expect(messages.filter { $0 == big }.count == 40, "a large message was torn")
        #expect(messages.filter { $0 == small }.count == 40)
    }

    @Test func endCountsWorkExactlyOnce() {
        let registry = StreamRegistry()
        let before = Idle.workCount
        let stream = registry.create(kind: .agent, root: "/p", ringCap: 1 << 20)
        #expect(Idle.workCount == before + 1)
        stream.end(status: 0, detail: "done")
        #expect(Idle.workCount == before)
        stream.end(status: 1, detail: "again")   // the second end changes nothing
        #expect(Idle.workCount == before)
        stream.publish(StreamItem.dataKind, Data("late".utf8))  // nothing is appended after the end item
        #expect(stream.ring.lastSeq == 1)
        // Dropping an ended stream does not count again; dropping a running one stops its work once.
        registry.drop(stream.id)
        #expect(Idle.workCount == before)
        let running = registry.create(kind: .pty, root: "/p", ringCap: 1 << 20)
        #expect(Idle.workCount == before + 1)
        registry.drop(running.id)
        #expect(Idle.workCount == before)
        running.end(status: 0, detail: "")
        #expect(Idle.workCount == before)
    }

    @Test func closedAckedStreamIsDroppedOnIdle() async throws {
        let pair = await BlobPair.make()
        let (registry, drops) = Self.idleDropCapture()
        #expect(drops.withLock { $0.count } == 1, "the registry registers its drop with Idle")
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let acked = registry.create(kind: .pty, root: "/p", ringCap: 1 << 20)
        let unacked = registry.create(kind: .pty, root: "/p", ringCap: 1 << 20)
        let running = registry.create(kind: .pty, root: "/p", ringCap: 1 << 20)
        defer { running.end(status: 0, detail: "") }
        acked.publish(StreamItem.dataKind, Data("x".utf8))
        acked.end(status: 0, detail: "")
        unacked.end(status: 0, detail: "")
        let (_, collector) = try await attachClient(registry, acked, after: 0, via: connection, pair: pair)
        #expect(await collector.wait(count: 2))
        // Acknowledging the end item drops the stream at once.
        try registry.acknowledge(acked.id, through: 2, connection: connection)
        #expect(registry.stream(acked.id) == nil)
        // An ended stream nobody acknowledged goes when the daemon idles; a running one stays.
        #expect(registry.stream(unacked.id) != nil)
        for drop in drops.withLock({ $0 }) { drop() }
        #expect(registry.stream(unacked.id) == nil)
        #expect(registry.stream(running.id) != nil)
        collector.stop()
    }

    @Test func takeoverClosesOldSubscriberChannel() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let projects = Projects(storeRoot: "/nowhere", drainDeadline: .milliseconds(400))
        registry.bind(to: projects)
        let idA = HostConnection.Identity(clientID: UUID(), clientName: "Alpha")
        let idB = HostConnection.Identity(clientID: UUID(), clientName: "Beta")
        let a = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        a.identity = idA
        _ = try await projects.attach(root: "/proj", takeOver: true, identity: idA)
        let inside = registry.create(kind: .pty, root: "/proj/sub", ringCap: 1 << 20)
        let elsewhere = registry.create(kind: .pty, root: "/other", ringCap: 1 << 20)
        defer { inside.end(status: 0, detail: ""); elsewhere.end(status: 0, detail: "") }
        let (_, collector) = try await attachClient(registry, inside, after: nil, via: a, pair: pair)
        let (_, other) = try await attachClient(registry, elsewhere, after: nil, via: a, pair: pair)
        #expect(inside.hasSubscriber)
        // Beta takes the project: Alpha's subscription to the stream under it ends, and its channel closes.
        _ = try await projects.attach(root: "/proj", takeOver: true, identity: idB)
        #expect(!inside.hasSubscriber)
        await collector.channel.waitClosed()
        // The stream goes on, and a stream under another root is untouched.
        inside.publish(StreamItem.dataKind, Data("still running".utf8))
        #expect(inside.ring.lastSeq == 1 && !inside.hasEnded)
        #expect(elsewhere.hasSubscriber)
        collector.stop(); other.stop()
    }

    @Test func unknownOrStaleStreamIsMinus33008() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .pty, root: "/p", ringCap: 1 << 20)
        defer { stream.end(status: 0, detail: "") }
        func code(_ id: UUID, _ epoch: UInt64) async -> Int? {
            do { _ = try await registry.attach(id, epoch: epoch, after: 0, connection: connection) } catch { return RPCErrors.map(error).code }
            return nil
        }
        #expect(await code(UUID(), stream.epoch) == -33008)
        #expect(await code(stream.id, stream.epoch &+ 1) == -33008)
        #expect(!stream.hasSubscriber)
        // A dropped stream is unknown too.
        registry.drop(stream.id)
        #expect(await code(stream.id, stream.epoch) == -33008)
    }

    @Test func streamInputReachesTheOwner() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .pty, root: "/p", ringCap: 1 << 20)
        defer { stream.end(status: 0, detail: "") }
        let received = Locked<[String]>([])
        stream.onInput = { data in received.withLock { $0.append(String(decoding: data, as: UTF8.self)) } }
        let (_, collector) = try await attachClient(registry, stream, after: nil, via: connection, pair: pair)
        try await collector.channel.sendBinary(Data("ls\n".utf8))
        #expect(await eventually { received.withLock { $0 } == ["ls\n"] })
        collector.stop()
    }

    @Test func largePayloadsAreChunkedIntoOrderedItems() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .agent, root: "/p", ringCap: 32 << 20)
        defer { stream.end(status: 0, detail: "") }
        let big = Data((0 ..< 200_000).map { UInt8($0 % 251) })
        stream.publish(StreamItem.dataKind, big)
        let (_, collector) = try await attachClient(registry, stream, after: 0, via: connection, pair: pair)
        let chunks = (big.count + HostStream.maxChunk - 1) / HostStream.maxChunk
        #expect(await collector.wait(count: chunks))
        #expect(collector.seqs == Array(1 ... UInt64(chunks)))
        #expect(collector.items.reduce(Data()) { $0 + $1.payload } == big)
        collector.stop()
    }

    // MARK: Daemon -> client requests

    @Test func clientRequestReachesOwnerAndTimesOut() async throws {
        let pair = await BlobPair.make()
        let clientRPC = JSONRPCConnection(channel: await pair.a.open(Handshake.controlChannel))
        let hold = Gate()
        await clientRPC.onRawRequest { request in
            switch HostRPC.ClientMethod(rawValue: request.method) {
            case .acpFsRead?:
                return RawResponse(result: .success(Data(#"{"content":"hello"}"#.utf8)))
            case .mcpCall?:
                await hold.wait()  // never answered within the caller's timeout
                return RawResponse(result: .success(Data("{}".utf8)))
            default:
                return RawResponse(result: .failure(JSONRPCError(code: JSONRPCError.methodNotFoundCode, message: "no handler")))
            }
        }
        await clientRPC.start()
        let projects = Projects(storeRoot: "/nowhere", drainDeadline: .milliseconds(400))
        let identity = HostConnection.Identity(clientID: UUID(), clientName: "Alpha")
        let owner = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        owner.identity = identity
        let serverRPC = JSONRPCConnection(channel: await pair.b.open(Handshake.controlChannel))
        owner.bind(rpc: serverRPC, drain: {})
        await serverRPC.start()
        projects.connected(owner, identity)
        #expect(projects.ownerConnection(root: "/proj") == nil, "nobody owns it yet")
        _ = try await projects.attach(root: "/proj", takeOver: true, identity: identity)
        let found = try #require(projects.ownerConnection(root: "/proj/deep/er"))
        #expect(found === owner)
        #expect(projects.ownerConnection(root: "/elsewhere") == nil)

        let session = UUID()
        let read: HostRPC.AcpFsReadResult = try await found.request(.acpFsRead, HostRPC.AcpFsReadParams(sessionID: session, path: "/proj/a", line: 3, limit: 5),
                                                                    timeout: .seconds(5))
        #expect(read.content == "hello")
        // A method the client has no handler for is the client's error answer.
        await #expect(throws: JSONRPCError.self) {
            let _: HostRPC.Empty = try await found.request(.hookCall, HostRPC.HookCallParams(sessionID: session, event: "e", body: .null), timeout: .seconds(5))
        }
        // A request nobody answers fails with the timeout, after about that long.
        let started = ContinuousClock.now
        do {
            let _: HostRPC.McpCallResult = try await found.request(.mcpCall, HostRPC.McpCallParams(sessionID: session, message: .object([:])),
                                                                   timeout: .milliseconds(300))
            Issue.record("the request should time out")
        } catch let error as JSONRPCError {
            #expect(error == .timedOut)
        }
        #expect(started.duration(to: .now) >= .milliseconds(250))
        await hold.open()
        // The owner's connection ends: no live connection left.
        owner.closed()
        #expect(projects.ownerConnection(root: "/proj") == nil)
        await #expect(throws: JSONRPCError.self) {
            let _: HostRPC.AcpFsReadResult = try await owner.request(.acpFsRead, HostRPC.AcpFsReadParams(sessionID: session, path: "/p"), timeout: .seconds(1))
        }
    }

    @Test func everyClientMethodHasTypes() throws {
        #expect(Set(HostRPC.ClientMethod.allCases.map(\.rawValue)) == ["acp.fs.read", "acp.fs.write", "agent.leadingContext", "mcp.call", "hook.call"])
        let session = UUID()
        let message = JSONValue.object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/list")])
        func samples(_ method: HostRPC.ClientMethod) -> (any Encodable, any Encodable) {
            typealias R = HostRPC
            switch method {
            case .acpFsRead: return (R.AcpFsReadParams(sessionID: session, path: "/p/a", line: 2, limit: 10), R.AcpFsReadResult(content: "x"))
            case .acpFsWrite: return (R.AcpFsWriteParams(sessionID: session, path: "/p/a", content: "y"), R.Empty())
            case .agentLeadingContext: return (R.AgentLeadingContextParams(sessionID: session), R.AgentLeadingContextResult(text: "ctx"))
            case .mcpCall: return (R.McpCallParams(sessionID: session, message: message), R.McpCallResult(reply: message))
            case .hookCall: return (R.HookCallParams(sessionID: session, event: "PreToolUse", body: message), R.HookCallResult(reply: message))
            }
        }
        for method in HostRPC.ClientMethod.allCases {
            let (params, result) = samples(method)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let paramsJSON = try encoder.encode(params), resultJSON = try encoder.encode(result)
            #expect(try encoder.encode(JSONDecoder().decode(method.paramsType, from: paramsJSON)) == paramsJSON, "params of \(method.rawValue)")
            #expect(try encoder.encode(JSONDecoder().decode(method.resultType, from: resultJSON)) == resultJSON, "result of \(method.rawValue)")
            #expect(type(of: params) == method.paramsType && type(of: result) == method.resultType, "\(method.rawValue)")
        }
        // Optional fields may be absent on the wire.
        let bare = try JSONDecoder().decode(HostRPC.AcpFsReadParams.self, from: Data(#"{"sessionID":"\#(session.uuidString)","path":"/p"}"#.utf8))
        #expect(bare.line == nil && bare.limit == nil)
        #expect(try JSONDecoder().decode(HostRPC.McpCallResult.self, from: Data("{}".utf8)).reply == nil)
        #expect(try JSONDecoder().decode(HostRPC.AgentLeadingContextResult.self, from: Data("{}".utf8)).text == nil)
    }

    @Test func requestsToTheClientAreCappedAtWhatTheClientServes() async throws {
        // D3: the daemon never sends more at once than the Mac serves (it would answer the surplus `clientBusy`).
        #expect(HostConnection.maxClientRequests <= RemoteHost.maxClientRequests)
        let pair = await BlobPair.make()
        let clientRPC = JSONRPCConnection(channel: await pair.a.open(Handshake.controlChannel))
        let hold = Gate()
        await clientRPC.onRawRequest { _ in
            await hold.wait()
            return RawResponse(result: .success(Data("{}".utf8)))
        }
        await clientRPC.start()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        let serverRPC = JSONRPCConnection(channel: await pair.b.open(Handshake.controlChannel))
        connection.bind(rpc: serverRPC, drain: {})
        await serverRPC.start()
        let session = UUID()
        let tasks = (0 ..< HostConnection.maxClientRequests).map { _ in
            Task { () -> Bool in
                do { let _: HostRPC.Empty = try await connection.request(.acpFsWrite, HostRPC.AcpFsWriteParams(sessionID: session, path: "/p", content: ""), timeout: .seconds(30)); return true } catch { return false }
            }
        }
        #expect(await eventually { connection.outstandingRequests == HostConnection.maxClientRequests })
        // One past the cap throws at once; it does not wait for a slot.
        let started = ContinuousClock.now
        do {
            let _: HostRPC.Empty = try await connection.request(.acpFsWrite, HostRPC.AcpFsWriteParams(sessionID: session, path: "/p", content: ""), timeout: .seconds(30))
            Issue.record("the request past the cap must throw")
        } catch let error as JSONRPCError {
            #expect(error.code == HostRPC.ErrorCode.clientBusy.rawValue)
        }
        #expect(started.duration(to: .now) < .seconds(2))
        await hold.open()
        for task in tasks { #expect(await task.value) }
        #expect(connection.outstandingRequests == 0)
    }

    /// D7: a takeover that lands between the caller's ownership check and the subscribe leaves no subscriber behind.
    @Test func anAttachThatLosesTheRaceToATakeoverLeavesNoSubscriber() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .pty, root: "/p", ringCap: 1 << 20)
        defer { stream.end(status: 0, detail: "") }
        await #expect(throws: HostRPCError.takenOver) {
            _ = try await registry.attachDeferred(stream.id, epoch: stream.epoch, after: 0, connection: connection, recheck: { throw HostRPCError.takenOver })
        }
        #expect(!stream.hasSubscriber)
    }

    /// D8: a request in flight to the Mac that loses a root is cancelled and answers as a link failure, so the caller serves it another way.
    @Test func aTakeoverCancelsTheRequestsToTheMacThatLostTheRoot() async throws {
        let pair = await BlobPair.make()
        let clientRPC = JSONRPCConnection(channel: await pair.a.open(Handshake.controlChannel))
        let hold = Gate()
        await clientRPC.onRawRequest { _ in
            await hold.wait()
            return RawResponse(result: .success(Data("{}".utf8)))
        }
        await clientRPC.start()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        let serverRPC = JSONRPCConnection(channel: await pair.b.open(Handshake.controlChannel))
        connection.bind(rpc: serverRPC, drain: {})
        await serverRPC.start()
        let session = UUID()
        let call = Task { () -> Int? in
            do {
                let _: HostRPC.Empty = try await connection.request(.acpFsWrite, HostRPC.AcpFsWriteParams(sessionID: session, path: "/proj/a", content: ""),
                                                                    timeout: .seconds(30), root: "/proj")
                return nil
            } catch let error as JSONRPCError { return error.code } catch { return 0 }
        }
        #expect(await eventually { connection.outstandingRequests == 1 })
        connection.cancelClientRequests(root: "/elsewhere")  // another project: nothing happens
        try await Task.sleep(for: .milliseconds(150))
        #expect(connection.outstandingRequests == 1)
        let started = ContinuousClock.now
        connection.cancelClientRequests(root: "/proj")
        #expect(await call.value == HostRPC.ErrorCode.clientUnavailable.rawValue)
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(await eventually { connection.outstandingRequests == 0 })
        await hold.open()
    }

    /// A Mac as the daemon sees it: a connection whose client side answers every request with `handler`.
    private static func mac(token: UInt64, _ handler: @escaping @Sendable (RawRequest) async -> RawResponse) async -> (HostConnection, JSONRPCConnection) {
        let pair = await BlobPair.make()
        let clientRPC = JSONRPCConnection(channel: await pair.a.open(Handshake.controlChannel))
        await clientRPC.onRawRequest(handler)
        await clientRPC.start()
        let connection = HostConnection(token: token, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        let serverRPC = JSONRPCConnection(channel: await pair.b.open(Handshake.controlChannel))
        connection.bind(rpc: serverRPC, drain: {})
        await serverRPC.start()
        return (connection, clientRPC)
    }

    /// An attach that loses the race to a drop (the stream leaves the registry between the registered check and the subscribe) must not
    /// subscribe to the emptied ring and wait for an end that never comes: it is `unknownStream`, as any attach after the drop is.
    @Test func anAttachThatLosesTheRaceToADropIsUnknownStream() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .agent, root: "/p", ringCap: 1 << 20)
        stream.publish(StreamItem.dataKind, Data("x".utf8))
        registry.beforeSubscribe = { registry.drop(stream.id) }
        await #expect(throws: HostRPCError.unknownStream) {
            _ = try await registry.attachDeferred(stream.id, epoch: stream.epoch, after: 0, connection: connection)
        }
        #expect(!stream.hasSubscriber)
        registry.beforeSubscribe = nil
        // After the drop the same attach is refused the plain way.
        await #expect(throws: HostRPCError.unknownStream) {
            _ = try await registry.attachDeferred(stream.id, epoch: stream.epoch, after: 0, connection: connection)
        }
    }

    /// A subscriber that is installed just before the stream is discarded is detached by the discard itself (one lock hold), not left on an
    /// emptied ring: the attach either sees the stream's end or is refused.
    @Test func aSubscriberInstalledBeforeTheDiscardIsDetachedByIt() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        connection.identity = .init(clientID: UUID(), clientName: "Alpha")
        let stream = registry.create(kind: .agent, root: "/p", ringCap: 1 << 20)
        stream.publish(StreamItem.dataKind, Data("x".utf8))
        let (_, collector) = try await attachClient(registry, stream, after: 0, via: connection, pair: pair)
        #expect(stream.hasSubscriber)
        stream.end(status: 0, detail: "")
        stream.discardReplay()  // the drop's second step, with nothing between it and the subscribe
        #expect(!stream.hasSubscriber, "the subscriber stayed on a ring that was emptied under it")
        collector.stop()
    }

    /// D8 follow-up: a request cancelled because the root was taken over is sent again to the Mac that owns the root now (not served from
    /// the disk or answered "disconnected" while a Mac is attached).
    @Test func aRequestCancelledByTakeoverGoesToTheNewOwner() async throws {
        let hold = Gate()
        let (first, firstRPC) = await Self.mac(token: 1) { _ in
            await hold.wait()
            return RawResponse(result: .success(Data("{}".utf8)))
        }
        let asked = Locked(0)
        let (second, secondRPC) = await Self.mac(token: 2) { _ in
            asked.withLock { $0 += 1 }
            return RawResponse(result: .success((try? JSONEncoder().encode(HostRPC.AcpFsReadResult(content: "from the new owner"))) ?? Data()))
        }
        let owner = Locked<HostConnection>(first)
        let call = Task { () -> String? in
            let outcome: ForwardRequest.Outcome<HostRPC.AcpFsReadResult>? = try? await ForwardRequest.send(
                .acpFsRead, HostRPC.AcpFsReadParams(sessionID: UUID(), path: "a", line: nil, limit: nil),
                owner: { owner.withLock { $0 } }, root: "/proj", timeout: .seconds(30), busyBudget: .seconds(30))
            if case .value(let reply)? = outcome { return reply.content }
            return nil
        }
        #expect(await eventually { first.outstandingRequests == 1 })
        owner.withLock { $0 = second }  // the takeover: Projects names the new owner first,
        first.cancelClientRequests(root: "/proj")  // then cancels what was asked of the old one
        #expect(await call.value == "from the new owner")
        #expect(asked.withLock { $0 } == 1)
        await hold.open()
        await firstRPC.close(); await secondRPC.close()
    }

    /// The same for `agent.leadingContext` (it carries the root, so a takeover cancels it, and it is sent to the new owner).
    @Test func theLeadingContextRequestGoesToTheNewOwnerAfterATakeover() async throws {
        let hold = Gate()
        let (first, firstRPC) = await Self.mac(token: 1) { _ in
            await hold.wait()
            return RawResponse(result: .success(Data("{}".utf8)))
        }
        let (second, secondRPC) = await Self.mac(token: 2) { _ in
            RawResponse(result: .success((try? JSONEncoder().encode(HostRPC.AgentLeadingContextResult(text: "notice from the new owner"))) ?? Data()))
        }
        let owner = Locked<HostConnection>(first)
        let call = Task { await AgentService.leadingContext(sessionID: UUID(), root: "/proj", owner: { owner.withLock { $0 } }) }
        #expect(await eventually { first.outstandingRequests == 1 })
        owner.withLock { $0 = second }
        first.cancelClientRequests(root: "/proj")
        #expect(await call.value == "notice from the new owner")
        await hold.open()
        await firstRPC.close(); await secondRPC.close()
    }

    @Test func ackAndCloseFromTheLosingClientAreTakenOver() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let projects = Projects(storeRoot: "/nowhere", drainDeadline: .milliseconds(400))
        registry.bind(to: projects)
        let router = RPCRouter()
        StreamService(registry: registry, projects: projects).register(on: router)
        let idA = HostConnection.Identity(clientID: UUID(), clientName: "Alpha")
        let idB = HostConnection.Identity(clientID: UUID(), clientName: "Beta")
        let a = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        a.identity = idA
        _ = try await projects.attach(root: "/proj", takeOver: true, identity: idA)
        let stream = registry.create(kind: .pty, root: "/proj/x", ringCap: 1 << 20)
        defer { stream.end(status: 0, detail: "") }
        let (_, collector) = try await attachClient(registry, stream, after: 0, via: a, pair: pair)
        func code(_ method: String, _ params: String) async -> Int? {
            let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":\#(params)}"#.utf8)
            let response = await router.dispatch(a, RawRequest(id: .number(1), method: method, body: body))
            if case .failure(let error) = response.result { return error.code }
            return nil
        }
        let ack = #"{"streamID":"\#(stream.id.uuidString)","through":0}"#, close = #"{"streamID":"\#(stream.id.uuidString)"}"#
        #expect(await code("stream.ack", ack) == nil)
        _ = try await projects.attach(root: "/proj", takeOver: true, identity: idB)
        #expect(await code("stream.ack", ack) == HostRPCError.takenOver.code)
        #expect(await code("stream.close", close) == HostRPCError.takenOver.code)
        collector.stop()
    }

    @Test func createResolvesTheRootSoTakeoverAndListMatch() async throws {
        let pair = await BlobPair.make()
        let registry = StreamRegistry()
        let projects = Projects(storeRoot: "/nowhere", drainDeadline: .milliseconds(400))
        registry.bind(to: projects)
        let base = TempDir("symroot")
        // The real path: the temp directory itself sits behind a symlink on macOS (/var -> /private/var).
        let real = URL(fileURLWithPath: Projects.resolve(base.url.path)).appendingPathComponent("real")
        let link = URL(fileURLWithPath: Projects.resolve(base.url.path)).appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let idA = HostConnection.Identity(clientID: UUID(), clientName: "Alpha")
        let idB = HostConnection.Identity(clientID: UUID(), clientName: "Beta")
        let a = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        a.identity = idA
        _ = try await projects.attach(root: real.path, takeOver: true, identity: idA)
        // The creator names the root by its symlink; the registry stores the real one.
        let stream = registry.create(kind: .pty, root: link.path, ringCap: 1 << 20)
        defer { stream.end(status: 0, detail: "") }
        #expect(stream.root == real.path, "\(stream.root) vs \(real.path)")
        #expect(registry.list(root: real.path).map(\.id) == [stream.id])
        let (_, collector) = try await attachClient(registry, stream, after: nil, via: a, pair: pair)
        #expect(stream.hasSubscriber)
        _ = try await projects.attach(root: real.path, takeOver: true, identity: idB)
        #expect(!stream.hasSubscriber)
        collector.stop()
    }

    @Test func streamFramesRoundTrip() {
        let frame = StreamFrame.encode(seq: 0x0102_0304_0506_0708, kind: StreamItem.endKind, payload: Data("{}".utf8))
        #expect(Array(frame.prefix(9)) == [1, 2, 3, 4, 5, 6, 7, 8, 1])
        #expect(StreamFrame.decode(frame) == StreamItem(seq: 0x0102_0304_0506_0708, kind: 1, payload: Data("{}".utf8)))
        #expect(StreamFrame.decode(Data([1, 2, 3])) == nil)
        #expect(StreamFrame.decode(StreamFrame.encode(seq: 5, kind: 0, payload: Data()))?.payload == Data())
    }
}

/// A one-shot latch.
private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

private func attachClient(_ registry: StreamRegistry, _ stream: HostStream, after: UInt64?, via connection: HostConnection, pair: BlobPair) async throws
    -> (HostRPC.StreamAttachResult, Collector) {
    let result = try await registry.attach(stream.id, epoch: stream.epoch, after: after, connection: connection)
    return (result, Collector(await pair.a.open(result.channel)))
}
