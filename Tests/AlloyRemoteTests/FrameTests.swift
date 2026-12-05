@testable import AlloyRemote
import Foundation
import Testing

@Suite struct FrameTests {
    @Test func frameRoundTrip() throws {
        let frame = Frame(channel: 0x0102_0304, kind: .binary, payload: Data([9, 8, 7]))
        let bytes = frame.encoded()
        #expect(Array(bytes.prefix(9)) == [1, 2, 3, 4, 1, 0, 0, 0, 3])
        var decoder = FrameDecoder()
        #expect(try decoder.append(bytes) == [frame])
    }

    @Test func decoderHandlesSplitAndCoalescedChunks() throws {
        let a = Frame(channel: 1, kind: .json, payload: Data("hello".utf8))
        let b = Frame(channel: 2, kind: .binary, payload: Data(repeating: 7, count: 1000))
        let c = Frame(channel: 0, kind: .control, payload: Data())
        let all = a.encoded() + b.encoded() + c.encoded()
        var decoder = FrameDecoder()
        var out: [Frame] = []
        for byte in all { out += try decoder.append(Data([byte])) }
        #expect(out == [a, b, c])
        var coalesced = FrameDecoder()
        #expect(try coalesced.append(all) == [a, b, c])
    }

    @Test func oversizedFrameThrows() {
        var header = Data()
        Frame.appendBE(1, to: &header)
        header.append(FrameKind.binary.rawValue)
        Frame.appendBE(2 << 20, to: &header)
        var decoder = FrameDecoder()
        #expect(throws: FrameError.oversized(2 << 20)) { try decoder.append(header) }
    }

    @Test func badKindThrows() {
        var header = Data()
        Frame.appendBE(1, to: &header)
        header.append(9)
        Frame.appendBE(0, to: &header)
        var decoder = FrameDecoder()
        #expect(throws: FrameError.badKind(9)) { try decoder.append(header) }
    }
}
