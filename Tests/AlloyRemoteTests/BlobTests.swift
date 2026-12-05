import AlloyCore
@testable import AlloyRemote
import Foundation
import Testing

/// Two muxes joined back to back (A the client, B the daemon) with the handshake-default windows, their blob channels, and a
/// blob store on each. `onWire` sees the first eight bytes of every binary frame on channel 2 that A sends.
struct BlobPair {
    let a: Mux
    let b: Mux
    let blobA: MuxChannel
    let blobB: MuxChannel
    let storeA: BlobStore
    let storeB: BlobStore
    let violations: AsyncStream<Void>
    let wireIDs: WireIDs

    final class WireIDs: @unchecked Sendable {
        private let lock = NSLock()
        private var decoder = FrameDecoder()
        private var ids: [UInt64] = []
        func record(_ data: Data) {
            let frames = lock.withLock { (try? decoder.append(data)) ?? [] }
            lock.withLock {
                for frame in frames where frame.channel == HostRPC.blobChannel && frame.kind == .binary && frame.payload.count >= 12 {
                    ids.append(frame.payload.prefix(8).reduce(0) { $0 << 8 | UInt64($1) })
                }
            }
        }
        var all: [UInt64] { lock.withLock { ids } }
    }

    static func make(capA: Int = 64 << 20, capB: Int = 64 << 20, ttlB: Duration = BlobStore.defaultTTL, receiveOnA: Bool = true) async -> BlobPair {
        let (bIn, toB) = AsyncStream<Data>.makeStream()
        let (aIn, toA) = AsyncStream<Data>.makeStream()
        let wire = WireIDs()
        let windows = Handshake.Windows()
        let a = Mux(send: { wire.record($0); toB.yield($0) }, incoming: aIn, role: .client, localWindow: windows, peerWindow: windows)
        let b = Mux(send: { toA.yield($0) }, incoming: bIn, role: .daemon, localWindow: windows, peerWindow: windows)
        let (violations, violationSink) = AsyncStream<Void>.makeStream()
        let storeA = BlobStore(cap: capA)
        let storeB = BlobStore(cap: capB, ttl: ttlB, onViolation: { violationSink.yield(); Task { await b.close() } })
        let blobA = await a.open(HostRPC.blobChannel)
        let blobB = await b.open(HostRPC.blobChannel)
        if receiveOnA { await storeA.receive(from: blobA) }
        await storeB.receive(from: blobB)
        return BlobPair(a: a, b: b, blobA: blobA, blobB: blobB, storeA: storeA, storeB: storeB, violations: violations, wireIDs: wire)
    }
}

/// Polls `condition` (a few ms apart) for up to five seconds.
func eventually(_ condition: @escaping @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// Runs `body`, failing the test (instead of hanging) if it takes longer than `seconds`.
func within<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask { try await Task.sleep(for: .seconds(seconds)); throw CancellationError() }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

private func pattern(_ count: Int, seed: UInt8) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
}

@Suite struct BlobTests {
    @Test func blobRoundTripsAcrossChunks() async throws {
        let p = await BlobPair.make()
        let data = pattern(5 << 20, seed: 1)
        let ref = try await p.storeA.send(data, over: p.blobA)
        #expect(ref.size == data.count)
        let got = try await within(10) { try await p.storeB.claim(ref) }
        #expect(got == data)
        #expect(await p.storeB.receivedOutstanding == 0)
        await p.a.close(); await p.b.close()
    }

    @Test func blobsInterleaveByID() async throws {
        let p = await BlobPair.make()
        let x = pattern(1 << 20, seed: 3), y = pattern(1 << 20, seed: 9), z = pattern(10, seed: 5)
        async let rx = p.storeA.send(x, over: p.blobA)
        async let ry = p.storeA.send(y, over: p.blobA)
        async let rz = p.storeA.send(z, over: p.blobA)
        let refs = try await [rx, ry, rz]
        #expect(Set(refs.map(\.id)).count == 3)
        #expect(try await p.storeB.claim(refs[2]) == z)
        #expect(try await p.storeB.claim(refs[1]) == y)
        #expect(try await p.storeB.claim(refs[0]) == x)
        // Pieces of the two big blobs alternate on the wire rather than going one after the other.
        let ids = p.wireIDs.all.filter { $0 == refs[0].id || $0 == refs[1].id }
        let switches = zip(ids, ids.dropFirst()).filter { $0 != $1 }.count
        #expect(switches >= 3, "pieces were not interleaved: \(ids)")
        await p.a.close(); await p.b.close()
    }

    @Test func blobOverCapFailsConnection() async throws {
        // The sender allows 8 MiB outstanding, the receiver only 1 MiB: the receiver sees a peer over its cap.
        let p = await BlobPair.make(capA: 8 << 20, capB: 1 << 20)
        let big = pattern(2 << 20, seed: 7)
        let send = Task { try? await p.storeA.send(big, over: p.blobA) }
        let violations = p.violations
        _ = try await within(10) { var iterator = violations.makeAsyncIterator(); return await iterator.next() }
        await #expect(throws: MuxError.protocolViolation) {
            try await p.storeB.claim(HostRPC.BlobRef(id: 1, size: big.count), timeout: 1)
        }
        _ = await send.value
        await p.a.close(); await p.b.close()
    }

    @Test func sendLargerThanCapIsRefused() async throws {
        let p = await BlobPair.make(capA: 1 << 20)
        await #expect(throws: HostRPCError.blobTooLarge) { _ = try await p.storeA.send(Data(count: (1 << 20) + 1), over: p.blobA) }
        #expect(HostRPCError.blobTooLarge.code == HostRPC.ErrorCode.blobTooLarge.rawValue)
        await p.a.close(); await p.b.close()
    }

    @Test func receiverBackpressuresAtCapAndResumesOnClaim() async throws {
        let p = await BlobPair.make(capB: 1 << 20)
        let blobs = (0..<3).map { pattern(600_000, seed: UInt8($0)) }
        var sent: [HostRPC.BlobRef] = []
        for blob in blobs { sent.append(try await p.storeA.send(blob, over: p.blobA)) }
        let refs = sent   // the sender never waits
        // The receive loop stops at the cap: blobs 0 and 1 are ready (1,200,000 bytes, over the 1 MiB cap) and blob 2, with its
        // piece headers, is the only thing left unread in the mux inbox of channel 2. That is the one resting state, so wait for
        // exactly it (a threshold would also match while blob 1 is still being reassembled, or blob 2 still arriving).
        let pieces = (600_000 + BlobStore.chunkSize - 1) / BlobStore.chunkSize + 1   // data pieces plus the terminating one
        let thirdBlobOnTheWire = 600_000 + pieces * BlobStore.headerSize
        let stalled = await eventually {
            let (ready, inbox) = (await p.storeB.readyOutstanding, await p.b.inboxBytes(HostRPC.blobChannel))
            return ready == 1_200_000 && inbox == thirdBlobOnTheWire
        }
        #expect(stalled)
        // Two complete blobs are ready; the third is still in the mux inbox, and re-reading shows the stall is real.
        #expect(await p.storeB.receivedOutstanding == 1_200_000)
        let held = await p.b.inboxBytes(HostRPC.blobChannel)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await p.b.inboxBytes(HostRPC.blobChannel) == held)
        #expect(await p.storeB.receivedOutstanding == 1_200_000)
        // Claiming frees room: the loop reads on, and the inbox drains.
        #expect(try await within(10) { try await p.storeB.claim(refs[0]) } == blobs[0])
        #expect(await eventually { await p.b.inboxBytes(HostRPC.blobChannel) == 0 })
        #expect(try await within(10) { try await p.storeB.claim(refs[1]) } == blobs[1])
        #expect(try await within(10) { try await p.storeB.claim(refs[2]) } == blobs[2])
        await p.a.close(); await p.b.close()
    }

    @Test func runResultWithStdoutAndStderrOverCapDoesNotDeadlock() async throws {
        // Two outputs of 700,000 bytes with a 1 MiB cap on the receiver: one blob and one claim, so nothing can stall between
        // the two claims. (The receiver's cap is per blob and for ready bytes; a sender with the same cap would refuse 1.4 MB.)
        let p = await BlobPair.make(capA: 4 << 20, capB: 1 << 20)
        let run = HostRun(status: 0, stdout: pattern(500_000, seed: 1), stderr: pattern(500_000, seed: 2), timedOut: false)
        let result = try await within(10) { try await HostRPC.RunResult.make(run, blobs: p.storeA, over: p.blobA) }
        #expect(result.output.size == 1_000_000 && result.stdoutLength == 500_000)
        let back = try await within(10) { try await result.hostRun(blobs: p.storeB) }
        #expect(back.stdout == run.stdout && back.stderr == run.stderr)
        // Output over the cap in total is refused by the sender with a coded error.
        let small = await BlobPair.make(capA: 1 << 20)
        let big = HostRun(status: 0, stdout: pattern(700_000, seed: 1), stderr: pattern(700_000, seed: 2), timedOut: false)
        await #expect(throws: HostRPCError.blobTooLarge) { _ = try await HostRPC.RunResult.make(big, blobs: small.storeA, over: small.blobA) }
        await p.a.close(); await p.b.close(); await small.a.close(); await small.b.close()
    }

    @Test func orphanedBlobExpiresAfterTTL() async throws {
        let p = await BlobPair.make(ttlB: .milliseconds(150))
        let ref = try await p.storeA.send(pattern(50_000, seed: 3), over: p.blobA)
        // No claim and no further traffic: the single timer drops it.
        #expect(await eventually { await p.storeB.receivedOutstanding > 0 })
        #expect(await eventually { await p.storeB.receivedOutstanding == 0 })
        await #expect(throws: HostRPCError.blobMissing) { _ = try await p.storeB.claim(ref, timeout: 0.1) }
        await p.a.close(); await p.b.close()
    }

    @Test func claimCancelledBeforeArrivalAbandons() async throws {
        let p = await BlobPair.make()
        let claim = Task { try await p.storeB.claim(HostRPC.BlobRef(id: 1, size: 5), timeout: 30) }
        claim.cancel()
        await #expect(throws: HostRPCError.blobMissing) { _ = try await claim.value }
        _ = try await p.storeA.send(Data("hello".utf8), over: p.blobA)
        // Blob 1 arrives for an abandoned id: dropped, not kept.
        #expect(await eventually { await p.storeB.receivedOutstanding == 0 })
        await #expect(throws: HostRPCError.blobMissing) { _ = try await p.storeB.claim(HostRPC.BlobRef(id: 1, size: 5), timeout: 0.1) }
        await p.a.close(); await p.b.close()
    }

    @Test func duplicateConcurrentClaim() async throws {
        let p = await BlobPair.make()
        let ref = HostRPC.BlobRef(id: 1, size: 5)
        let first = Task { try await p.storeB.claim(ref, timeout: 5) }
        #expect(await eventually { await p.storeB.waitingClaims == 1 })
        // The first claim is registered, so the second is a duplicate and fails at once.
        await #expect(throws: HostRPCError.blobMissing) { _ = try await p.storeB.claim(ref, timeout: 5) }
        _ = try await p.storeA.send(Data("hello".utf8), over: p.blobA)
        #expect(try await within(10) { try await first.value } == Data("hello".utf8))
        await p.a.close(); await p.b.close()
    }

    @Test func overlappingBlobsBeyondTwiceCapSucceed() async throws {
        let cap = 1 << 20
        let p = await BlobPair.make(capA: cap, capB: cap)
        let blobs = (0..<12).map { pattern(300_000, seed: UInt8($0)) }   // 3.6 MB in total, each under the cap
        let results = try await within(30) {
            try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                for (index, blob) in blobs.enumerated() {
                    group.addTask {
                        let ref = try await p.storeA.send(blob, over: p.blobA)
                        return (index, try await p.storeB.claim(ref))
                    }
                }
                var all: [Int: Data] = [:]
                for try await (index, data) in group { all[index] = data }
                return all
            }
        }
        for (index, blob) in blobs.enumerated() { #expect(results[index] == blob) }
        let peaks = await p.storeB.peaks
        #expect(peaks.partial <= cap)
        #expect(peaks.ready < 2 * cap + Frame.maxPayload)
        #expect(await p.storeB.receivedOutstanding == 0)
        // No violation closed the connection: it still carries blobs.
        let ref = try await p.storeA.send(Data("still open".utf8), over: p.blobA)
        #expect(try await within(10) { try await p.storeB.claim(ref) } == Data("still open".utf8))
        await p.a.close(); await p.b.close()
    }

    @Test func stalledHeaderDoesNotDisableBackpressure() async throws {
        let p = await BlobPair.make(capB: 1 << 20)
        // A peer opens blob 1000 (one complete piece, no terminator) and never finishes it.
        var piece = Data()
        for shift in stride(from: 56, through: 0, by: -8) { piece.append(UInt8(truncatingIfNeeded: UInt64(1000) >> UInt64(shift))) }
        Frame.appendBE(UInt32(100), to: &piece)
        piece.append(Data(count: 100))
        try await p.blobA.sendBinary(piece)
        #expect(await eventually { await p.storeB.receivedOutstanding == 100 })
        let blobs = (0..<3).map { pattern(600_000, seed: UInt8($0)) }
        var sent: [HostRPC.BlobRef] = []
        for blob in blobs { sent.append(try await p.storeA.send(blob, over: p.blobA)) }
        let refs = sent
        // The ready bytes still pause the loop, with the unfinished blob open.
        #expect(await eventually {
            let (ready, inbox) = (await p.storeB.readyOutstanding, await p.b.inboxBytes(HostRPC.blobChannel))
            return ready == 1_200_000 && inbox > 0
        })
        #expect(await p.storeB.receivedOutstanding == 1_200_100)
        #expect(try await within(10) { try await p.storeB.claim(refs[0]) } == blobs[0])
        #expect(try await within(10) { try await p.storeB.claim(refs[2]) } == blobs[2])
        await p.a.close(); await p.b.close()
    }

    @Test func connectionEndingDuringPauseFailsPendingClaims() async throws {
        let p = await BlobPair.make(capB: 1 << 20)
        for seed in 0..<2 { _ = try await p.storeA.send(pattern(600_000, seed: UInt8(seed)), over: p.blobA) }
        #expect(await eventually { await p.storeB.readyOutstanding == 1_200_000 })   // paused now
        let claim = Task { try await p.storeB.claim(HostRPC.BlobRef(id: 99, size: 1), timeout: 30) }
        #expect(await eventually { await p.storeB.waitingClaims == 1 })
        await p.blobA.close()
        await #expect(throws: MuxError.closed) { _ = try await within(5) { try await claim.value } }
        // Blobs that did arrive stay claimable.
        #expect(try await within(5) { try await p.storeB.claim(HostRPC.BlobRef(id: 1, size: 600_000)) } == pattern(600_000, seed: 0))
        await p.a.close(); await p.b.close()
    }

    @Test func sendWaitingAtTheGateIsCancellable() async throws {
        // A mux whose peer never grants credit: a send larger than the 4 KiB window stays in flight.
        let (incoming, _) = AsyncStream<Data>.makeStream()
        let stuck = Mux(send: { _ in }, incoming: incoming, role: .client, localWindow: Handshake.Windows(),
                        peerWindow: Handshake.Windows(blob: 4096))
        let channel = await stuck.open(HostRPC.blobChannel)
        let store = BlobStore(cap: 1 << 20)
        let first = Task { try await store.send(Data(count: 500_000), over: channel) }
        #expect(await eventually { await store.sendingBytes == 500_000 })
        let second = Task { try await store.send(Data(count: 600_000), over: channel) }   // 500k + 600k is over the cap
        #expect(await eventually { await store.waitingSenders == 1 })
        second.cancel()
        await #expect(throws: CancellationError.self) { _ = try await within(5) { try await second.value } }
        #expect(await store.waitingSenders == 0)
        await stuck.close()
        _ = try? await first.value
    }

    @Test func discardResumesWaitingClaim() async throws {
        let p = await BlobPair.make()
        let ref = HostRPC.BlobRef(id: 1, size: 5)
        let claim = Task { try await p.storeB.claim(ref, timeout: 30) }
        #expect(await eventually { await p.storeB.waitingClaims == 1 })
        await p.storeB.discard(ref)
        await #expect(throws: HostRPCError.blobMissing) { _ = try await within(5) { try await claim.value } }
        // A later arrival of the discarded blob is dropped.
        _ = try await p.storeA.send(Data("hello".utf8), over: p.blobA)
        #expect(await eventually { await p.storeB.receivedOutstanding == 0 })
        await p.a.close(); await p.b.close()
    }

    @Test func unclaimedBlobTimesOut() async throws {
        let p = await BlobPair.make()
        await #expect(throws: HostRPCError.blobMissing) {
            try await p.storeB.claim(HostRPC.BlobRef(id: 1, size: 5), timeout: 0.1)
        }
        // Blob 1 arrives after the claim gave up: it is dropped and acknowledged, not kept.
        let ref = try await p.storeA.send(Data("hello".utf8), over: p.blobA)
        #expect(ref.id == 1)
        #expect(await eventually { await p.storeB.receivedOutstanding == 0 })
        await p.a.close(); await p.b.close()
    }

    @Test func claimWithWrongSizeIsMissing() async throws {
        let p = await BlobPair.make()
        let ref = try await p.storeA.send(Data("hello".utf8), over: p.blobA)
        await #expect(throws: HostRPCError.blobMissing) {
            try await p.storeB.claim(HostRPC.BlobRef(id: ref.id, size: 99), timeout: 5)
        }
        await p.a.close(); await p.b.close()
    }

    @Test func emptyBlob() async throws {
        let p = await BlobPair.make()
        let ref = try await p.storeA.send(Data(), over: p.blobA)
        #expect(ref.size == 0)
        #expect(try await within(10) { try await p.storeB.claim(ref) } == Data())
        await p.a.close(); await p.b.close()
    }

    @Test func blobsFlowBothWays() async throws {
        let p = await BlobPair.make()
        let up = pattern(300_000, seed: 4), down = pattern(900_000, seed: 8)
        let upRef = try await p.storeA.send(up, over: p.blobA)
        let downRef = try await p.storeB.send(down, over: p.blobB)
        #expect(upRef.id == downRef.id)   // each side numbers its own blobs
        #expect(try await p.storeB.claim(upRef) == up)
        #expect(try await p.storeA.claim(downRef) == down)
        await p.a.close(); await p.b.close()
    }

    @Test func receiveClosesTheChannelAfterRemoteEOF() async throws {
        let p = await BlobPair.make()
        await p.blobA.close()
        // B's loop sees EOF and closes its side too, so neither mux keeps the id reserved.
        #expect(await eventually {
            let (x, y) = (await p.a.channelCount, await p.b.channelCount)
            return x == 0 && y == 0
        })
        await #expect(throws: (any Error).self) { try await p.storeB.claim(HostRPC.BlobRef(id: 1, size: 1), timeout: 5) }
        await p.a.close(); await p.b.close()
    }
}
