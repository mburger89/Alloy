import AlloyTestSupport
import Foundation
import Testing
@testable import AlloyCore

/// `Workspace.remoteToolCall` and `remoteHook`: what the laptop answers when a session on a host sends an MCP message or a
/// hook through the daemon. The tool list is the one `startServer()` uses, and the scopes are the session's own.
@MainActor @Suite final class RemoteToolCallTests {
    private var dirs: [URL] = []
    deinit { dirs.forEach { try? FileManager.default.removeItem(at: $0) } }

    private func tempDir() -> URL {
        let u = TempFiles.url("alloy-rtc")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        dirs.append(u)
        return u
    }

    private func workspace(shareKnowledge: Bool = true) -> Workspace {
        var settings = AlloySettings()
        settings.shareKnowledge = shareKnowledge
        return Workspace(projectRoot: tempDir(), appSupport: tempDir(), settings: settings,
                         locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in ScriptedTransport() })
    }

    private func toolNames(_ reply: JSONValue?) -> [String] {
        reply?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
    }

    private let list: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/list")])

    @Test func remoteToolCallUsesSessionScopes() async throws {
        let ws = workspace()
        let coding = await ws.newSession(name: "Ada")
        let theme = await ws.newSession(name: "Thea", purpose: .theme)
        // A launch on the host records the scopes its session starts with (`remoteToolCall` answers from those).
        ws.freezeRemoteScopes(for: coding)
        ws.freezeRemoteScopes(for: theme)
        let codingTools = toolNames(await ws.remoteToolCall(session: coding.id, message: list))
        let themeTools = toolNames(await ws.remoteToolCall(session: theme.id, message: list))
        #expect(codingTools.contains("notes_lookup") && codingTools.contains("send_message"))
        #expect(!codingTools.contains("theme_slots"))
        #expect(themeTools.contains("theme_slots") && themeTools.contains("notes_lookup"))
        // A coding session cannot call a theme tool, whatever the host forwards.
        let call: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .number(2), "method": .string("tools/call"),
                                       "params": .object(["name": .string("theme_slots"), "arguments": .object([:])])])
        #expect(await ws.remoteToolCall(session: coding.id, message: call)?["error"]?["code"]?.intValue == -32602)
        // Without sharing there is nothing to offer; an unknown session holds no scope either.
        let off = workspace(shareKnowledge: false)
        let quiet = await off.newSession(name: "Quin")
        off.freezeRemoteScopes(for: quiet)
        #expect(toolNames(await off.remoteToolCall(session: quiet.id, message: list)).isEmpty)
        #expect(toolNames(await ws.remoteToolCall(session: UUID(), message: list)).isEmpty)
    }

    @Test func notificationsGetNoReply() async throws {
        let ws = workspace()
        let s = await ws.newSession(name: "Ada")
        ws.freezeRemoteScopes(for: s)
        let note: JSONValue = .object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")])
        #expect(await ws.remoteToolCall(session: s.id, message: note) == nil)
    }

    @Test func initializeAndPingAnswer() async throws {
        let ws = workspace()
        let s = await ws.newSession(name: "Ada")
        ws.freezeRemoteScopes(for: s)
        let ping: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .number(7), "method": .string("ping")])
        #expect(await ws.remoteToolCall(session: s.id, message: ping)?["id"]?.intValue == 7)
    }

    @Test func remoteHookAnswersEmptyForUnreadableAndUnwatchedBodies() async throws {
        let ws = workspace()
        let s = await ws.newSession(name: "Ada")
        #expect(await ws.remoteHook(session: s.id, event: .preToolUse, body: .string("nope")) == .object([:]))
        let read: JSONValue = .object([
            "hook_event_name": .string("PreToolUse"), "tool_name": .string("Read"), "tool_use_id": .string("t1"),
            "tool_input": .object(["file_path": .string("/x")]), "session_id": .string("cli"),
        ])
        #expect(await ws.remoteHook(session: s.id, event: .preToolUse, body: read) == .object([:]))
        // The body names another event than the call: nothing is answered.
        #expect(await ws.remoteHook(session: s.id, event: .postToolUse, body: read) == .object([:]))
    }
}
