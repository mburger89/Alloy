import Foundation

public enum ReplayResume: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var seq: UInt64
        public var payload: Data
        public init(seq: UInt64, payload: Data) {
            self.seq = seq
            self.payload = payload
        }
    }

    /// Every retained entry after the requested seq, in order (empty when the peer is already caught up).
    case items([Entry])
    /// The peer asked for something already evicted; `oldest` is the first seq still retained (or `lastSeq + 1` when the
    /// ring is empty). The peer must re-sync from a snapshot instead.
    case gapTooLarge(oldest: UInt64)
}

/// A bounded replay buffer for one long-lived stream. The daemon appends each event or output chunk, a reconnecting peer asks
/// for everything after its last acknowledged seq, and acknowledgements free memory early. `byteCount` (payload bytes plus
/// `entryOverhead` per entry, so empty payloads still count) never exceeds `byteCap`: the cap is a hard bound. `append`
/// traps on a payload that cannot fit; callers chunk to `Frame.maxPayload` (1 MiB), far below both caps.
public struct ReplayRing: Sendable {
    public static let agentCap = 32 << 20
    public static let terminalCap = 8 << 20
    /// Fixed bookkeeping cost charged per entry, so zero-byte payloads are evicted too and the entry count is bounded.
    public static let entryOverhead = 64

    private var entries: [ReplayResume.Entry] = []
    /// Index of the oldest live entry in `entries`; the prefix before it is evicted and compacted lazily.
    private var head = 0
    private var bytes = 0
    private let byteCap: Int
    public private(set) var lastSeq: UInt64 = 0

    public init(byteCap: Int) { self.byteCap = byteCap }

    /// Bytes currently retained: payloads plus `entryOverhead` per entry.
    public var byteCount: Int { bytes }

    /// The first seq still retained, or `lastSeq + 1` when the ring is empty.
    public var oldestSeq: UInt64 { head < entries.count ? entries[head].seq : lastSeq + 1 }

    @discardableResult
    public mutating func append(_ payload: Data) -> UInt64 {
        let cost = payload.count + Self.entryOverhead
        precondition(cost <= byteCap, "ReplayRing payload (\(payload.count) B + overhead) exceeds byteCap \(byteCap); chunk it")
        lastSeq += 1
        entries.append(.init(seq: lastSeq, payload: Data(payload))) // copy so a slice can't pin a larger buffer
        bytes += cost
        while bytes > byteCap { dropOldest() }
        compactIfNeeded()
        return lastSeq
    }

    /// Frees every entry with seq <= `seq`.
    public mutating func acknowledge(through seq: UInt64) {
        while head < entries.count, entries[head].seq <= seq { dropOldest() }
        compactIfNeeded()
    }

    public func resume(after seq: UInt64) -> ReplayResume {
        if seq == lastSeq { return .items([]) }
        let oldest = oldestSeq
        // A peer ahead of the ring saw events this ring never held (the stream restarted): it must re-sync, not be told it is caught up.
        if seq > lastSeq { return .gapTooLarge(oldest: oldest) }
        if seq + 1 < oldest { return .gapTooLarge(oldest: oldest) }
        return .items(entries[head...].filter { $0.seq > seq })
    }

    private mutating func dropOldest() {
        bytes -= entries[head].payload.count + Self.entryOverhead
        entries[head].payload = Data() // release the buffer now; the slot is compacted later
        head += 1
    }

    private mutating func compactIfNeeded() {
        if head == entries.count {
            entries.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 64, head * 2 >= entries.count {
            entries.removeFirst(head)
            head = 0
        }
    }
}
