@testable import AlloyHost
@testable import AlloyRemote
import Foundation
import Testing

@Suite struct StreamItemAssemblerTests {
    private func item(_ seq: UInt64, _ kind: UInt8, _ text: String) -> StreamItem {
        StreamItem(seq: seq, kind: kind, payload: Data(text.utf8))
    }
    private func text(_ data: Data?) -> String? { data.map { String(decoding: $0, as: UTF8.self) } }

    @Test func dataItemIsAMessageAndContinuedChunksJoinUpToTheNextDataItem() {
        var a = StreamItemAssembler()
        #expect(text(a.push(item(1, StreamItem.dataKind, "one"))) == "one")
        #expect(a.push(item(2, StreamItem.continuedKind, "ab")) == nil)
        #expect(a.push(item(3, StreamItem.continuedKind, "cd")) == nil)
        #expect(text(a.push(item(4, StreamItem.dataKind, "ef"))) == "abcdef")
        // The end item is not a message.
        #expect(a.push(item(5, StreamItem.endKind, "{}")) == nil)
    }

    @Test func attachingMidMessageDropsTheTornHeadAfterAGap() {
        // A gap (or an attach in the middle of a long message) leaves the tail of a message: its remaining chunks and the data
        // item that completes it. They are dropped, and the first message after them is whole.
        var a = StreamItemAssembler(afterGap: true)
        #expect(a.push(item(7, StreamItem.continuedKind, "tail1")) == nil)
        #expect(a.push(item(8, StreamItem.continuedKind, "tail2")) == nil)
        #expect(a.push(item(9, StreamItem.dataKind, "tail3")) == nil)
        #expect(text(a.push(item(10, StreamItem.dataKind, "whole"))) == "whole")
        #expect(a.push(item(11, StreamItem.continuedKind, "p")) == nil)
        #expect(text(a.push(item(12, StreamItem.dataKind, "q"))) == "pq")
    }

    @Test func gapInTheMiddleOfAMessageDiscardsWhatWasCollected() {
        var a = StreamItemAssembler()
        #expect(a.push(item(1, StreamItem.continuedKind, "head")) == nil)
        a.gap()
        #expect(a.push(item(40, StreamItem.continuedKind, "mid")) == nil)
        #expect(a.push(item(41, StreamItem.dataKind, "end")) == nil)  // completes the torn message: dropped
        #expect(text(a.push(item(42, StreamItem.dataKind, "next"))) == "next")
    }

    @Test func theDaemonsGapNoteMarksAGap() {
        var a = StreamItemAssembler()
        #expect(a.push(item(1, StreamItem.continuedKind, "head")) == nil)
        // The daemon sends this note where it skipped items.
        #expect(a.push(item(9, StreamItem.noteKind, "earlier output trimmed")) == nil)
        #expect(a.push(item(10, StreamItem.dataKind, "tail")) == nil)
        #expect(text(a.push(item(11, StreamItem.dataKind, "ok"))) == "ok")
    }

    @Test func aLiveAttachAfterAGapDeliversTheFirstWholeMessageAtABoundary() {
        var a = StreamItemAssembler()
        #expect(a.push(item(1, StreamItem.continuedKind, "head")) == nil)
        a.resetForLiveAttach(atBoundary: true)
        #expect(a.buffered == 0)
        #expect(text(a.push(item(10, StreamItem.dataKind, "prompt"))) == "prompt")
        // Not at a boundary: the rest of the message in flight is dropped, then messages come whole.
        a.resetForLiveAttach(atBoundary: false)
        #expect(a.push(item(11, StreamItem.dataKind, "tail")) == nil)
        #expect(text(a.push(item(12, StreamItem.dataKind, "ok"))) == "ok")
    }

    @Test func aMessageOverTheLimitIsDroppedNotBuffered() {
        var a = StreamItemAssembler(maxMessageBytes: 10)
        #expect(a.push(item(1, StreamItem.continuedKind, "123456")) == nil)
        #expect(a.push(item(2, StreamItem.continuedKind, "123456")) == nil)  // 12 bytes: over
        #expect(a.buffered == 0)
        #expect(a.push(item(3, StreamItem.dataKind, "tail")) == nil)
        #expect(text(a.push(item(4, StreamItem.dataKind, "ok"))) == "ok")
    }

    @Test func publishMessageSplitsALongPayloadIntoContinuedChunks() {
        let registry = StreamRegistry()
        let stream = registry.create(kind: .agent, root: "/p", ringCap: ReplayRing.agentCap, maxItemBytes: HostStream.maxMessageItem)
        defer { stream.end(status: 0, detail: "") }
        let small = Data(repeating: 1, count: 1000)
        let long = Data((0 ..< (HostStream.maxMessageItem * 2 + 500)).map { UInt8(truncatingIfNeeded: $0) })
        stream.publishMessage(small)
        stream.publishMessage(long)
        guard case .items(let entries) = stream.ring.resume(after: 0) else { Issue.record("no items"); return }
        let items = entries.compactMap { StreamFrame.decode($0.payload) }
        #expect(items.map(\.kind) == [0, 3, 3, 0])
        #expect(items.dropFirst().allSatisfy { $0.payload.count <= HostStream.maxMessageItem })
        var a = StreamItemAssembler()
        #expect(items.compactMap { a.push($0) } == [small, long])
        // A pty-style stream (the default item size) still splits only into data items.
        let pty = registry.create(kind: .pty, root: "/p", ringCap: ReplayRing.terminalCap)
        defer { pty.end(status: 0, detail: "") }
        pty.publish(StreamItem.dataKind, Data(repeating: 2, count: 200_000))
        guard case .items(let ptyEntries) = pty.ring.resume(after: 0) else { Issue.record("no items"); return }
        #expect(ptyEntries.compactMap { StreamFrame.decode($0.payload)?.kind }.allSatisfy { $0 == StreamItem.dataKind })
    }
}
