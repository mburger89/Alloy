import Foundation

/// One item of a daemon-owned stream, as the consumer sees it.
public struct StreamItem: Sendable, Equatable {
    /// Output bytes (a terminal's or an agent's).
    public static let dataKind: UInt8 = 0
    /// The stream's process ended; the payload is JSON `{"status": Int32, "detail": String}` (`StreamItem.End`).
    public static let endKind: UInt8 = 1
    /// UTF-8 text for the user, such as "earlier output trimmed". Carries no sequence number of its own (see `seq`).
    public static let noteKind: UInt8 = 2
    /// The text of the note an agent stream sends where an attach found a gap and went on live (the ring was not replayed). The
    /// items after it start at the live end: whether the first is mid-message is the attach's `atBoundary`, not the note's.
    public static let skippedNoteText = "earlier output skipped"
    /// A chunk of a message that is longer than one item, with more to follow; the last chunk is a `dataKind` item. A reader
    /// concatenates the payloads of the continued items and of the data item that follows them (`StreamItemAssembler`).
    /// Ptys never send it: every pty item is a complete `dataKind` item.
    public static let continuedKind: UInt8 = 3

    /// Position in the stream. A note carries `oldest - 1` of the attach that produced it and never advances the cursor.
    public var seq: UInt64
    public var kind: UInt8
    public var payload: Data
    public init(seq: UInt64, kind: UInt8, payload: Data) { self.seq = seq; self.kind = kind; self.payload = payload }

    public struct End: Codable, Sendable, Equatable {
        public var status: Int32
        public var detail: String
        public init(status: Int32, detail: String) { self.status = status; self.detail = detail }
    }

    /// The end record of an `endKind` item.
    public var end: End? { kind == Self.endKind ? try? JSONDecoder().decode(End.self, from: payload) : nil }
}

/// The binary frame of a stream channel, daemon to client: `seq: UInt64 BE | kind: UInt8 | payload`. Frames the client sends on
/// the same channel are raw stream input and are not framed.
public enum StreamFrame {
    public static let headerSize = 9

    public static func encode(seq: UInt64, kind: UInt8, payload: Data) -> Data {
        var data = Data(capacity: headerSize + payload.count)
        for shift in stride(from: 56, through: 0, by: -8) { data.append(UInt8(truncatingIfNeeded: seq >> UInt64(shift))) }
        data.append(kind)
        data.append(payload)
        return data
    }

    /// Nil for a frame shorter than the header.
    public static func decode(_ frame: Data) -> StreamItem? {
        guard frame.count >= headerSize else { return nil }
        let base = frame.startIndex
        var seq: UInt64 = 0
        for i in 0 ..< 8 { seq = seq << 8 | UInt64(frame[base + i]) }
        return StreamItem(seq: seq, kind: frame[base + 8], payload: Data(frame[(base + 9)...]))
    }
}

/// Puts the messages of an agent stream back together: a message that did not fit one item arrives as `continuedKind` items and
/// a closing `dataKind` item, and a reader concatenates their payloads. (A pty's items are bytes, not messages: it does not use
/// this.)
///
/// After a gap (the ring dropped items this reader had not seen: `StreamAttachResult.gap`, the daemon's "earlier output
/// trimmed" note) or an attach that lands inside a message (`StreamAttachResult.atBoundary == false`: the item at the attach
/// cursor is a continued chunk), the first items are the tail of a message whose head was never seen. Make the assembler with
/// `StreamItemAssembler(afterGap: result.gap || !result.atBoundary)`: an attach on a boundary (the usual live attach) loses
/// nothing. The assembler discards everything up to and including the first `dataKind` item after
/// that, and the next item starts a message. Call `gap()` for a gap you learn of by other means; a note item does it by itself.
///
/// A message above `maxMessageBytes` is dropped (and the assembler resynchronises the same way), so a corrupt or hostile stream
/// cannot make a reader buffer without bound.
public struct StreamItemAssembler: Sendable {
    public static let defaultMaxMessageBytes = 64 << 20

    private var buffer = Data()
    private var discarding: Bool
    public let maxMessageBytes: Int

    /// `afterGap`: the first items are the tail of a message (the attach reported a gap or not `atBoundary`).
    public init(afterGap: Bool = false, maxMessageBytes: Int = StreamItemAssembler.defaultMaxMessageBytes) {
        discarding = afterGap
        self.maxMessageBytes = maxMessageBytes
    }

    /// Bytes of a message collected so far.
    public var buffered: Int { buffer.count }

    /// A live attach after a gap (no replay): drops what is collected and, only when the live items start mid-message (`!atBoundary`),
    /// the rest of that message. At a boundary the next item is a whole message and is delivered.
    public mutating func resetForLiveAttach(atBoundary: Bool) {
        buffer = Data()
        discarding = !atBoundary
    }

    /// Items were skipped: drop what is collected and everything up to the next `dataKind` item.
    public mutating func gap() {
        buffer = Data()
        discarding = true
    }

    /// The whole message this item completes, or nil. Notes and the end item are not messages.
    public mutating func push(_ item: StreamItem) -> Data? {
        switch item.kind {
        case StreamItem.noteKind:
            gap()
            return nil
        case StreamItem.continuedKind:
            guard !discarding else { return nil }
            buffer.append(item.payload)
            if buffer.count > maxMessageBytes { gap() }
            return nil
        case StreamItem.dataKind:
            if discarding {
                discarding = false
                return nil
            }
            guard buffer.count + item.payload.count <= maxMessageBytes else { gap(); discarding = false; return nil }
            defer { buffer = Data() }
            return buffer.isEmpty ? item.payload : buffer + item.payload
        default:
            return nil
        }
    }
}
