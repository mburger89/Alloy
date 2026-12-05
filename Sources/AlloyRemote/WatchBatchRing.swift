import Foundation

extension HostRPC {
    /// The bytes of one watch's replay ring on the daemon (`WatchService`), and so the most a resume can replay at once.
    public static let watchRingCap = 1 << 20
}

extension HostRPC.WatchBatch {
    private static var ringEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }

    /// The payload the daemon's replay ring stores for this batch. The daemon appends exactly this, so `ringCost` is what the
    /// ring charges for it.
    public func ringPayload() throws -> Data { try Self.ringEncoder.encode(self) }

    /// What the daemon's replay ring charges for this batch: its payload plus `ReplayRing.entryOverhead`. A full ring's replay
    /// costs at most `HostRPC.watchRingCap` by this measure, which is how the app bounds batches it holds before a watch is known.
    public var ringCost: Int {
        let payload = (try? ringPayload().count) ?? paths.reduce(64) { $0 + $1.utf8.count + 3 }
        return payload + ReplayRing.entryOverhead
    }
}
