import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

@MainActor
@Suite struct ChatStyleTests {
    @Test func everyKindHasDistinctIconAndTint() {
        let kinds: [BlockKind] = [.thinking, .read, .shell, .edit, .web, .error, .question]
        let tints = kinds.map { BlockStyle.style($0).tint }
        #expect(Set(tints).count == kinds.count)
        for kind in BlockKind.allCases { #expect(!BlockStyle.style(kind).icon.isEmpty, "\(kind)") }
        #expect(BlockKind.allCases.count == 19)
        // Icons are distinct except where kinds deliberately share a family (none do).
        #expect(Set(BlockKind.allCases.map { BlockStyle.style($0).icon }).count == BlockKind.allCases.count)
    }

    @Test func thinkingCollapsesAfterText() async throws {
        let rig = Rig()
        let session = await rig.workspace.newSession(name: "A")
        let t = rig.transports[0]
        await t.emit(.delta(.blockStart(index: 0, kind: "thinking")))
        await t.emit(.delta(.thinking(index: 0, "weighing the options", estimatedTokens: nil)))
        try await settle { session.transcript.blocks.count == 1 }
        let window = try alloyWindow(rig.workspace)
        guard case .thinking(let id, _, _) = session.transcript.blocks[0] else { Issue.record("no thinking"); return }
        try await window.runUntil { (try? window.element(label: "weighing the options")) != nil }
        await t.emit(.delta(.blockStart(index: 1, kind: "text")))
        await t.emit(.delta(.text(index: 1, "the answer")))
        try await window.runUntil { (try? window.element(label: "the answer")) != nil }
        #expect((try? window.element(identifier: "block-header-\(id)")) != nil)
        #expect((try? window.element(label: "weighing the options")) == nil)
    }

    @Test func clickHeaderExpands() async throws {
        let rig = Rig()
        let session = await rig.workspace.newSession(name: "A")
        let t = rig.transports[0]
        await t.emit(.assistantBlock(messageID: "m1", block: .toolUse(id: "r1", name: "Read",
                                                                      input: .object(["file_path": .string("/x/a.swift")]))))
        await t.emit(.toolResult(ToolResultMessage(toolUseID: "r1", isError: false, text: "file body text", result: .none)))
        try await settle { session.transcript.blocks.contains { if case .tool(let b) = $0 { b.resultText == "file body text" } else { false } } }
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "block-header-r1")) != nil }
        #expect((try? window.element(label: "file body text")) == nil)
        try window.click(window.element(identifier: "block-header-r1"))
        try await window.runUntil { (try? window.element(label: "file body text")) != nil }
        // Collapsing again hides it, and the state survives a re-render.
        try window.click(window.element(identifier: "block-header-r1"))
        try await window.runUntil { (try? window.element(label: "file body text")) == nil }
    }

    @Test func backgroundShellCardSaysSo() {
        var tool = ToolBlock(toolUseID: "s", name: "Bash", kind: .shell, summary: "", status: .succeeded,
                             input: .object(["command": .string("sleep 30; date"), "run_in_background": .bool(true)]),
                             startedAt: Date(timeIntervalSince1970: 0), endedAt: Date(timeIntervalSince1970: 0.1),
                             result: .object(["stdout": .string(""), "stderr": .string("")]))
        #expect(ToolBodies.trailing(for: tool) == "Started in background")
        tool.input = .object(["command": .string("sleep 30; date")])
        #expect(ToolBodies.trailing(for: tool) == "0.1 s")
    }

    @Test func acpRowShortenedPathCarriesTheFullPath() {
        let tool = ToolBlock(toolUseID: "a", name: "Edit", kind: .edit, summary: "\u{2026}/b/c.txt", status: .succeeded,
                             input: .object(["acpKind": .string("edit"), "acpSummary": .string("\u{2026}/b/c.txt"), "path": .string("/home/me/a/b/c.txt")]))
        #expect(ToolBodies.fullPath(tool) == "/home/me/a/b/c.txt")
    }

    @Test func longNoticesWrapInFullInsteadOfTruncating() async throws {
        let rig = Rig()
        let session = await rig.workspace.newSession(name: "A")
        let long = "Claude exited (status 1): " + String(repeating: "something went wrong here, ", count: 12) + "END"
        await rig.transports[0].emit(.notice(kind: .exited, text: long))
        try await settle { session.transcript.blocks.contains { if case .notice = $0 { true } else { false } } }
        let window = try alloyWindow(rig.workspace)
        let id = try #require(session.transcript.blocks.compactMap { b -> String? in if case .notice(let i, .exited, _) = b { i.uuidString } else { nil } }.first)
        try await window.runUntil { (try? window.element(identifier: "block-header-\(id)")) != nil }
        let header = try window.element(identifier: "block-header-\(id)")
        #expect(header.frame.size.height > Pixels(40), "a long notice wraps: \(header.frame)")
    }

    @Test func taskNotificationRowIsOneMutedLineWithoutACommandOutputCard() async throws {
        let rig = Rig()
        let session = await rig.workspace.newSession(name: "A")
        let text = "<task-notification><status>completed</status><summary>Background command &quot;a_b *c*&quot; completed (exit code 0)</summary></task-notification>"
        await rig.transports[0].emit(.userEcho(text: text, imageCount: 0, uuid: nil, isReplay: false))
        try await settle { session.transcript.blocks.contains { if case .notice = $0 { true } else { false } } }
        let window = try alloyWindow(rig.workspace)
        let id = try #require(session.transcript.blocks.compactMap { b -> String? in if case .notice(let i, .backgroundTask, _) = b { i.uuidString } else { nil } }.first)
        try await window.runUntil { (try? window.element(identifier: "block-header-\(id)")) != nil }
        let header = try window.element(identifier: "block-header-\(id)")
        #expect(header.frame.size.height < Pixels(30), "\(header.frame)")
        #expect((try? window.element(label: "Command output")) == nil)
    }

    @Test func longPathOutsideTheProjectStaysOneLineWithTheFullPathInATooltip() async throws {
        let rig = Rig()
        let session = await rig.workspace.newSession(name: "A")
        let path = "/home/me/very/long/directory/chain/that/would/wrap/across/many/lines/in/a/narrow/transcript/settings.json"
        await rig.transports[0].emit(.assistantBlock(messageID: "m1", block: .toolUse(id: "r1", name: "Read", input: .object(["file_path": .string(path)]))))
        try await settle { session.transcript.blocks.contains { if case .tool = $0 { true } else { false } } }
        guard case .tool(let tool) = session.transcript.blocks[0] else { Issue.record("no tool"); return }
        #expect(tool.summary == "\u{2026}/transcript/settings.json")
        #expect(ToolBodies.fullPath(tool) == path)
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "block-header-r1")) != nil }
        let header = try window.element(identifier: "block-header-r1")
        #expect(header.frame.size.height < Pixels(30), "\(header.frame)")
        let before = window.allGlyphs.count
        window.hover(at: Point(x: header.frame.origin.x + 40, y: header.frame.origin.y + header.frame.size.height / 2))
        window.advance(by: 1.5)
        window.tick(); await Task.yield()
        #expect(window.allGlyphs.count >= before + 10, "the full path tooltip is drawn")
    }

    @Test func transcriptFollowsBottom() async throws {
        let rig = Rig()
        let session = await rig.workspace.newSession(name: "A")
        for i in 0..<200 { await rig.transports[0].emit(.localCommandOutput(text: "notice \(i)")) }
        try await settle { session.transcript.blocks.count == 200 }
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(label: "notice 199")) != nil }
        let last = try window.element(label: "notice 199")
        #expect(last.frame.origin.y >= 0)
        #expect(last.frame.origin.y + last.frame.size.height <= Pixels(800), "\(last.frame)")
    }
}

@MainActor
private func settle(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<20_000 {
        if condition() { return }
        await Task.yield()
    }
    Issue.record("timed out")
    throw CancellationError()
}
