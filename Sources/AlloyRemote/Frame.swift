import Foundation

public enum FrameKind: UInt8, Sendable { case json = 0, binary = 1, control = 2 }

public enum FrameError: Error, Equatable { case oversized(UInt32), badKind(UInt8) }

/// One unit of the multiplexed stream. Wire: channel UInt32 BE | kind UInt8 | length UInt32 BE | payload.
public struct Frame: Sendable, Equatable {
    public static let maxPayload = 1 << 20
    public static let headerSize = 9

    public var channel: UInt32
    public var kind: FrameKind
    public var payload: Data

    public init(channel: UInt32, kind: FrameKind, payload: Data) {
        self.channel = channel
        self.kind = kind
        self.payload = payload
    }

    public func encoded() -> Data {
        var out = Data(capacity: Self.headerSize + payload.count)
        Self.appendBE(channel, to: &out)
        out.append(kind.rawValue)
        Self.appendBE(UInt32(payload.count), to: &out)
        out.append(payload)
        return out
    }

    static func appendBE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }
}

/// Reassembles frames from arbitrary chunks. Holds at most one partial frame (the header is validated before the payload is
/// awaited, so a bad length never makes it buffer).
public struct FrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ data: Data) throws -> [Frame] {
        buffer.append(data)
        var frames: [Frame] = []
        var offset = buffer.startIndex
        while buffer.endIndex - offset >= Frame.headerSize {
            let channel = Self.readBE(buffer, at: offset)
            let rawKind = buffer[offset + 4]
            let length = Self.readBE(buffer, at: offset + 5)
            guard let kind = FrameKind(rawValue: rawKind) else { throw FrameError.badKind(rawKind) }
            guard length <= UInt32(Frame.maxPayload) else { throw FrameError.oversized(length) }
            let end = offset + Frame.headerSize + Int(length)
            guard buffer.endIndex >= end else { break }
            frames.append(Frame(channel: channel, kind: kind,
                                payload: Data(buffer[(offset + Frame.headerSize)..<end])))
            offset = end
        }
        if offset > buffer.startIndex { buffer = Data(buffer[offset...]) }
        return frames
    }

    private static func readBE(_ data: Data, at i: Int) -> UInt32 {
        UInt32(data[i]) << 24 | UInt32(data[i + 1]) << 16 | UInt32(data[i + 2]) << 8 | UInt32(data[i + 3])
    }
}
