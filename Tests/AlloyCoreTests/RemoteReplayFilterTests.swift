@testable import AlloyCore
import Foundation
import Testing

/// What the live stream of a session on another host may show once its transcript has been reloaded (Review Focus 2).
@Suite struct RemoteReplayFilterTests {
    private func text(_ id: String, _ text: String) -> ProcessEvent { .message(.assistantBlock(messageID: id, block: .text(text))) }
    private func delta(_ s: String) -> ProcessEvent { .message(.delta(.text(index: 0, s))) }
    private let start: ProcessEvent = .message(.delta(.blockStart(index: 0, kind: "text")))
    private func user(_ uuid: String?) -> ProcessEvent { .message(.userEcho(text: "hi", imageCount: 0, uuid: uuid, isReplay: false)) }
    private func filter() -> RemoteReplayFilter { RemoteReplayFilter(assistantIDs: ["msg_a"], userIDs: ["u1"]) }

    @Test func aMessageTheTranscriptHasIsDroppedWithItsStreamedDeltas() {
        var f = filter()
        #expect(f.filter(start) == [] && f.filter(delta("alpha")) == [])
        #expect(f.filter(text("msg_a", "alpha")) == [])
        #expect(f.isActive, "still before anything the transcript lacks")
    }

    @Test func aNewMessageReleasesItsHeldDeltasThenGoesThrough() {
        var f = filter()
        _ = f.filter(start)
        _ = f.filter(delta("beta"))
        let out = f.filter(text("msg_b", "beta"))
        #expect(out == [start, delta("beta"), text("msg_b", "beta")])
        #expect(!f.isActive)
        // From then on everything passes, even an id the transcript has.
        #expect(f.filter(text("msg_a", "alpha")) == [text("msg_a", "alpha")])
        #expect(f.filter(delta("x")) == [delta("x")])
    }

    @Test func aUserEchoOfTheTranscriptIsDroppedAndANewOneEndsTheFilter() {
        var f = filter()
        #expect(f.filter(user("u1")) == [] && f.isActive)
        #expect(f.filter(user("u2")) == [user("u2")] && !f.isActive)
        var g = filter()
        #expect(g.filter(user(nil)) == [user(nil)], "an echo with no uuid cannot be matched, so it is shown")
    }

    @Test func aResultOrTheExitEndsItAndReleasesWhatWasHeld() {
        var f = filter()
        _ = f.filter(delta("only deltas"))
        let result = ProcessEvent.exited(status: 0, stderrTail: "")
        #expect(f.filter(result) == [delta("only deltas"), result])
        #expect(!f.isActive)
    }

    @Test func otherEventsPassAtOnce() {
        var f = filter()
        let cancel = ProcessEvent.message(.controlCancel(requestID: "r1"))
        #expect(f.filter(cancel) == [cancel] && f.isActive)
    }

    @Test func tooManyHeldDeltasEndTheWindow() {
        var f = filter()
        var released: [ProcessEvent] = []
        for i in 0 ... RemoteReplayFilter.heldLimit { released += f.filter(delta("\(i)")) }
        #expect(released.count == RemoteReplayFilter.heldLimit + 1 && !f.isActive)
    }

    private func toolUse(_ id: String, _ tool: String, message: String = "msg_m") -> ProcessEvent {
        .message(.assistantBlock(messageID: message, block: .toolUse(id: id, name: tool, input: .object([:]))))
    }

    private let toolStart = ProcessEvent.message(.delta(.blockStart(index: 1, kind: "tool_use")))
    private func heldM() -> RemoteReplayFilter { RemoteReplayFilter(assistantBlocks: ["msg_m": ["text:Before the tool"]], userIDs: []) }

    /// C2: the transcript read caught message M after its text block but before its tool_use block. The stream delivers both (it attached
    /// before M began): the text is the transcript's, the tool use is new and shows, with the deltas streamed before it.
    @Test func aMessageTheTranscriptHasOnlyPartOfShowsItsLaterBlocks() {
        var f = heldM()
        #expect(f.filter(start) == [] && f.filter(delta("Before the tool")) == [])
        #expect(f.filter(text("msg_m", "Before the tool")) == [], "an identical text block is the transcript's")
        #expect(f.isActive)
        #expect(f.filter(toolStart) == [])
        let use = toolUse("t1", "Write")
        #expect(f.filter(use) == [toolStart, use])
        #expect(!f.isActive)
    }

    /// C2: the stream attached after M's text block finished, so it starts at the tool_use: that block is not the transcript's (it holds
    /// only the text) and must be delivered, with its held deltas. A position count would have dropped it as "the first block".
    @Test func aStreamThatStartsAtALaterBlockDeliversIt() {
        var f = heldM()
        #expect(f.filter(toolStart) == [])
        let use = toolUse("t1", "Write")
        #expect(f.filter(use) == [toolStart, use])
    }

    /// C2: a tool_use the transcript holds is dropped by its id, whatever its place; a text block with other content is new.
    @Test func blocksAreJudgedByIdentityNotPlace() {
        var f = RemoteReplayFilter(assistantBlocks: ["msg_m": ["tool:t1"]], userIDs: [])
        #expect(f.filter(toolUse("t1", "Write")) == [] && f.isActive)
        let other = text("msg_m", "different words")
        #expect(f.filter(other) == [other] && !f.isActive)
    }
}
