@testable import AlloyRemote
import Foundation
import Testing

@Suite struct ReplayRingTests {
    private let o = ReplayRing.entryOverhead
    private func bytes(_ n: Int, _ v: UInt8 = 0) -> Data { Data(repeating: v, count: n) }

    @Test func resumeReturnsGapExactly() {
        var ring = ReplayRing(byteCap: 10 * (10 + ReplayRing.entryOverhead))
        for i in 1 ... 5 { #expect(ring.append(bytes(10, UInt8(i))) == UInt64(i)) }
        #expect(ring.lastSeq == 5)
        #expect(ring.resume(after: 3) == .items([.init(seq: 4, payload: bytes(10, 4)), .init(seq: 5, payload: bytes(10, 5))]))
        #expect(ring.resume(after: 5) == .items([]))
        #expect(ring.resume(after: 0).itemsCount == 5)
    }

    @Test func evictsOldestPastByteCap() {
        var ring = ReplayRing(byteCap: 3 * (10 + ReplayRing.entryOverhead))
        for i in 1 ... 5 { _ = ring.append(bytes(10, UInt8(i))) }
        #expect(ring.byteCount == 3 * (10 + o))
        #expect(ring.resume(after: 2) == .items([
            .init(seq: 3, payload: bytes(10, 3)), .init(seq: 4, payload: bytes(10, 4)), .init(seq: 5, payload: bytes(10, 5)),
        ]))
    }

    @Test func resumeBeforeOldestIsGapTooLarge() {
        var ring = ReplayRing(byteCap: 3 * (10 + ReplayRing.entryOverhead))
        for i in 1 ... 5 { _ = ring.append(bytes(10, UInt8(i))) }
        #expect(ring.resume(after: 1) == .gapTooLarge(oldest: 3))
        #expect(ring.resume(after: 0) == .gapTooLarge(oldest: 3))
        // Exactly one before the oldest is still contiguous.
        #expect(ring.resume(after: 2).itemsCount == 3)
    }

    @Test func resumeAheadOfLastSeqIsAGap() {
        var ring = ReplayRing(byteCap: 10 * (10 + ReplayRing.entryOverhead))
        for _ in 1 ... 3 { _ = ring.append(bytes(10)) }
        #expect(ring.resume(after: 4) == .gapTooLarge(oldest: 1))
        #expect(ring.resume(after: 3) == .items([]))
        #expect(ReplayRing(byteCap: 1000).resume(after: 1) == .gapTooLarge(oldest: 1))
        #expect(ReplayRing(byteCap: 1000).resume(after: 0) == .items([]))
    }

    @Test func acknowledgeFreesMemory() {
        var ring = ReplayRing(byteCap: 10 * (10 + ReplayRing.entryOverhead))
        for _ in 1 ... 4 { _ = ring.append(bytes(10)) }
        #expect(ring.byteCount == 4 * (10 + o))
        ring.acknowledge(through: 2)
        #expect(ring.byteCount == 2 * (10 + o))
        ring.acknowledge(through: 1) // stale ack is a no-op
        #expect(ring.byteCount == 2 * (10 + o))
        ring.acknowledge(through: 99)
        #expect(ring.byteCount == 0)
        #expect(ring.lastSeq == 4)
    }

    @Test func seqIsMonotonicAcrossEviction() {
        var ring = ReplayRing(byteCap: 2 * (10 + ReplayRing.entryOverhead))
        var last: UInt64 = 0
        for _ in 1 ... 10 {
            let s = ring.append(bytes(10))
            #expect(s == last + 1)
            last = s
        }
        ring.acknowledge(through: 10)
        #expect(ring.append(bytes(1)) == 11)
    }

    @Test func retainedBytesNeverExceedCap() {
        let cap = 1000
        var ring = ReplayRing(byteCap: cap)
        for i in 0 ..< 5000 {
            _ = ring.append(bytes(i % 200, 1)) // includes zero-byte payloads
            #expect(ring.byteCount <= cap)
        }
        #expect(ring.lastSeq == 5000)
        // Empty payloads alone are evicted too: entry count is bounded by the overhead.
        var empties = ReplayRing(byteCap: 10 * ReplayRing.entryOverhead)
        for _ in 0 ..< 100 { _ = empties.append(Data()) }
        #expect(empties.byteCount == 10 * o)
        #expect(empties.resume(after: 0) == .gapTooLarge(oldest: 91))
    }

    @Test func appendCopiesSlices() {
        var ring = ReplayRing(byteCap: 1000)
        let big = Data(repeating: 9, count: 100)
        _ = ring.append(big[10 ..< 20])
        #expect(ring.resume(after: 0) == .items([.init(seq: 1, payload: bytes(10, 9))]))
    }

    @Test func specCaps() {
        #expect(ReplayRing.agentCap == 32 << 20)
        #expect(ReplayRing.terminalCap == 8 << 20)
    }
}

private extension ReplayResume {
    var itemsCount: Int { if case let .items(i) = self { i.count } else { -1 } }
}
