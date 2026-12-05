import Foundation
import Testing
@testable import AlloyCore

/// W2: Stop, approvals and the order of the permission card.
@Suite struct StopApprovalTests {
    static let proj = URL(fileURLWithPath: "/proj")

    private func request(_ id: String, tool: String, toolUseID: String?, input: JSONValue = .object([:])) -> InboundMessage {
        .controlRequest(ControlRequest(requestID: id, kind: .canUseTool(toolName: tool, input: input, description: nil,
                                                                          toolUseID: toolUseID, suggestions: [])))
    }
    private func toolBlock(_ t: Transcript, _ id: String) -> ToolBlock? {
        for case .tool(let b) in t.blocks where b.toolUseID == id { return b }
        return nil
    }

    // #5
    @Test func permissionCardComesBeforeTheToolItGates() {
        var t = Transcript(projectRoot: Self.proj)
        t.apply(.assistantBlock(messageID: "m1", block: .toolUse(id: "tu1", name: "Write", input: .object(["file_path": .string("/proj/a")]))))
        t.apply(request("r1", tool: "Write", toolUseID: "tu1"))
        #expect(t.blocks.map(\.id) == ["perm-r1", "tu1"])
        t.apply(.assistantBlock(messageID: "m1", block: .text("after")))
        #expect(t.blocks.map(\.id).prefix(2) == ["perm-r1", "tu1"])
        // Lookups still find the right blocks after the insert.
        t.resolvePermission(requestID: "r1", allowed: true)
        guard case .permission(let p)? = t.blocks.first else { Issue.record("no permission first"); return }
        #expect(p.state == .allowed)
    }

    @Test func permissionWithoutItsToolStaysWhereItArrived() {
        var t = Transcript(projectRoot: Self.proj)
        t.apply(request("r1", tool: "Write", toolUseID: "tu1"))
        t.apply(.assistantBlock(messageID: "m1", block: .toolUse(id: "tu1", name: "Write", input: .object([:]))))
        #expect(t.blocks.map(\.id) == ["perm-r1", "tu1"])
    }

    // #4
    @Test func toolWaitsForApprovalUntilAnswered() {
        var t = Transcript(projectRoot: Self.proj)
        t.apply(.assistantBlock(messageID: "m1", block: .toolUse(id: "tu1", name: "Bash", input: .object([:]))))
        #expect(toolBlock(t, "tu1")?.awaitingApproval == false)
        t.apply(request("r1", tool: "Bash", toolUseID: "tu1"))
        #expect(toolBlock(t, "tu1")?.awaitingApproval == true)
        t.resolvePermission(requestID: "r1", allowed: true)
        #expect(toolBlock(t, "tu1")?.awaitingApproval == false)
        #expect(toolBlock(t, "tu1")?.status == .running)

        var d = Transcript(projectRoot: Self.proj)
        d.apply(.assistantBlock(messageID: "m1", block: .toolUse(id: "tu1", name: "Bash", input: .object([:]))))
        d.apply(request("r1", tool: "Bash", toolUseID: "tu1"))
        d.apply(.controlCancel(requestID: "r1"))
        #expect(toolBlock(d, "tu1")?.awaitingApproval == false)
    }

    @Test func toolArrivingAfterItsPendingPermissionWaits() {
        var t = Transcript(projectRoot: Self.proj)
        t.apply(request("r1", tool: "Bash", toolUseID: "tu1"))
        t.apply(.assistantBlock(messageID: "m1", block: .toolUse(id: "tu1", name: "Bash", input: .object([:]))))
        #expect(toolBlock(t, "tu1")?.awaitingApproval == true)
    }

    // #2
    @Test func rejectionAfterStopReadsAsInterruptedNotFailed() {
        var t = Transcript(projectRoot: Self.proj)
        t.apply(.assistantBlock(messageID: "m1", block: .toolUse(id: "tu1", name: "Bash", input: .object([:]))))
        t.noteStopRequested()
        t.apply(.toolResult(ToolResultMessage(toolUseID: "tu1", isError: true, text: "User rejected tool use",
                                              result: .message("User rejected tool use"))))
        #expect(toolBlock(t, "tu1")?.status == .interrupted)
    }

    @Test func rejectionWithoutStopStillFails() {
        var t = Transcript(projectRoot: Self.proj)
        t.apply(.assistantBlock(messageID: "m1", block: .toolUse(id: "tu1", name: "Bash", input: .object([:]))))
        t.apply(.toolResult(ToolResultMessage(toolUseID: "tu1", isError: true, text: "boom", result: .message("boom"))))
        #expect(toolBlock(t, "tu1")?.status == .failed)
    }

    // #1
    @Test func recallQueuedTakesTheBubblesBackOut() {
        var t = Transcript(projectRoot: Self.proj)
        let a = UUID(), b = UUID(), c = UUID()
        t.appendUser(text: "first", id: a)
        t.appendUser(text: "two", id: b, queued: .later)
        t.appendUser(text: "three", id: c, queued: .next)
        let recalled = t.recallQueued()
        #expect(recalled.map(\.id) == [b, c])
        #expect(recalled.map(\.text) == ["two", "three"])
        #expect(t.blocks.map(\.id) == [a.uuidString])
        // Their echoes no longer match anything: a later identical prompt is a fresh bubble.
        t.apply(.userEcho(text: "two", imageCount: 0, uuid: nil, isReplay: false))
        #expect(t.blocks.count == 2)
    }
}
