import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// W2: how Stop, approvals and MCP tool rows read.
@MainActor
@Suite struct StopApprovalViewTests {
    // #4
    @Test func aToolWaitingForApprovalSaysSo() {
        var tool = ToolBlock(toolUseID: "t", name: "Write", kind: .write, summary: "a.txt")
        #expect(ToolBodies.trailing(for: tool) == "Running")
        tool.awaitingApproval = true
        #expect(ToolBodies.trailing(for: tool) == "Waiting for approval")
        tool.status = .succeeded
        #expect(ToolBodies.trailing(for: tool) == "Done")
        var shell = ToolBlock(toolUseID: "s", name: "Bash", kind: .shell, summary: "")
        shell.awaitingApproval = true
        #expect(ToolBodies.trailing(for: shell) == "Waiting for approval")
    }

    // #2
    @Test func stoppedToolReadsStoppedAndNotInRed() {
        let tool = ToolBlock(toolUseID: "t", name: "Bash", kind: .shell, summary: "", status: .interrupted,
                             resultText: "User rejected tool use", result: .string("User rejected tool use"))
        #expect(ToolBodies.trailing(for: tool) == "Stopped")
        #expect(ToolBodies.chromeKind(tool) != .error)
        #expect(ToolBody.failureInk(tool) == .mutedInk)
        #expect(ToolBodies.failureText(tool) == "Stopped before it ran")
        var failed = tool
        failed.status = .failed
        #expect(ToolBodies.failureText(failed) == "User rejected tool use")
        #expect(ToolBody.failureInk(failed) == .errorInk)
    }

    // #22
    @Test func mcpToolRowsShowOneFriendlyName() {
        let tool = ToolBlock(toolUseID: "t", name: "mcp__alloy__notes_lookup", kind: .mcp, summary: "alloy \u{00B7} notes_lookup")
        #expect(ToolBodies.title(tool) == "alloy \u{00B7} notes_lookup")
        #expect(PermissionCard.title(agentName: "Claude", tool: "mcp__alloy__notes_lookup") == "Claude wants to use alloy \u{00B7} notes_lookup")
        #expect(PermissionCard.title(agentName: "Claude", tool: "Write") == "Claude wants to use Write")
    }

    @Test func mcpApprovalCardDoesNotRepeatItsNameAsSummary() {
        let mcp = PermissionBlock(requestID: "r", toolName: "mcp__alloy__notes_lookup", summary: "alloy \u{00B7} notes_lookup", input: .null)
        #expect(!PermissionCard.showsSummary(agentName: "Claude", block: mcp))
        let write = PermissionBlock(requestID: "r", toolName: "Write", summary: "a.txt", input: .null)
        #expect(PermissionCard.showsSummary(agentName: "Claude", block: write))
    }

    // #3
    @Test func writeAndEditApprovalsPreviewWhatWillBeWritten() {
        let write: JSONValue = .object(["file_path": .string("/p/a.txt"), "content": .string("one\ntwo\n")])
        #expect(PermissionPreview.lines(toolName: "Write", input: write) == ["one", "two"])
        let edit: JSONValue = .object(["file_path": .string("/p/a.txt"), "old_string": .string("a\nb"), "new_string": .string("c")])
        #expect(PermissionPreview.lines(toolName: "Edit", input: edit) == ["- a", "- b", "+ c"])
        let multi: JSONValue = .object(["edits": .array([edit, edit])])
        #expect(PermissionPreview.lines(toolName: "MultiEdit", input: multi)?.count == 6)
        #expect(PermissionPreview.lines(toolName: "Bash", input: .object(["command": .string("ls")])) == nil)
        #expect(PermissionPreview.lines(toolName: "Write", input: .object([:])) == nil)
    }

    private func pending(_ rig: Rig, tool: String, input: JSONValue) async throws -> TestWindow {
        _ = await rig.workspace.newSession(name: "A")
        await rig.transports[0].emit(.assistantBlock(messageID: "m1", block: .toolUse(id: "t1", name: tool, input: input)))
        await rig.transports[0].emit(.controlRequest(ControlRequest(requestID: "r1", kind: .canUseTool(
            toolName: tool, input: input, description: nil, toolUseID: "t1", suggestions: []))))
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "approve-r1")) != nil }
        return window
    }

    @Test func writeApprovalShowsContentAndCollapsesWhenLong() async throws {
        let rig = Rig()
        let long = (1...30).map { "row \($0)" }.joined(separator: "\n")
        let window = try await pending(rig, tool: "Write", input: .object(["file_path": .string("/p/NOTES.md"), "content": .string(long)]))
        try await window.runUntil { (try? window.element(label: "row 1")) != nil }
        #expect((try? window.element(label: "row 30")) == nil)
        try await window.runUntil { (try? window.element(identifier: "perm-preview-toggle-r1")) != nil }
        try window.click(window.element(identifier: "perm-preview-toggle-r1"))
        try await window.runUntil { (try? window.element(label: "row 30")) != nil }
    }

    @Test func approvalCardPrecedesItsToolCardAndToolSaysWaiting() async throws {
        let rig = Rig()
        let window = try await pending(rig, tool: "Bash", input: .object(["command": .string("ls")]))
        let card = try window.element(identifier: "block-perm-r1")
        let tool = try window.element(identifier: "block-t1")
        #expect(card.frame.minY < tool.frame.minY)
        try await window.runUntil { (try? window.element(label: "Waiting for approval")) != nil }
    }

    // #1
    @Test func stopPutsQueuedMessagesBackInTheComposer() async throws {
        let rig = Rig()
        let session = await rig.workspace.newSession(name: "A")
        await rig.transports[0].emit(.assistantBlock(messageID: "m1", block: .text("working")))
        for _ in 0..<20_000 where session.status != .working { await Task.yield() }
        #expect(session.status == .working)
        await rig.workspace.send(OutgoingMessage(text: "later please", images: [], priority: .later), to: session.id)
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "stop")) != nil }
        try window.click(window.element(identifier: "stop"))
        try await window.runUntil { (try? window.element(identifier: "composer").value) == "later please" }
        #expect(session.queued.isEmpty)
        #expect(session.recalledMessages.isEmpty)
    }
}
