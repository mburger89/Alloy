@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// A shell edit of a git-tracked file during a turn reaches Changed Files while the call is still running, with the
/// real FSEvents watcher, the system clock and a real git repository (no manual clock, no scripted change source).
@MainActor
@Suite struct ShellEditRealWatcherTests {
    private func rig() throws -> (ws: Workspace, root: URL, transports: ScriptedTransports, cleanup: () -> Void) {
        let base = TempFiles.url("alloy-real")
        let projectDir = base.appendingPathComponent("weather"), support = base.appendingPathComponent("s")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let root = projectDir.resolvingSymlinksInPath()
        let bag = ScriptedTransports()
        let ws = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(),
                           locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                           makeTransport: { _ in bag.make() },
                           changes: { FSEventsSource(root: $0) })
        return (ws, root, bag, { try? FileManager.default.removeItem(at: base) })
    }

    private func runTurn(thinkFor pause: Double, resultDelay: Double, expectMidTurn: Bool) async throws {
        let (ws, root, bag, cleanup) = try rig(); defer { cleanup() }
        try "def f():\n    return 1\n".write(to: root.appendingPathComponent("format.py"), atomically: true, encoding: .utf8)
        _ = try git(root, "init", "-q")
        _ = try git(root, "add", "format.py")
        _ = try git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "i")
        ws.startWatching()
        try await Task.sleep(for: .milliseconds(500))
        let s = await ws.newSession(name: "S")
        let t = bag.all[0]
        await t.emit(.assistantBlock(messageID: "m1", block: .toolUse(id: "b1", name: "Bash", input: .object(["command": .string("sed -i x format.py")]))))
        try await Task.sleep(for: .seconds(pause))
        try "def f():\n    return 2\n".write(to: root.appendingPathComponent("format.py"), atomically: true, encoding: .utf8)
        // Mid-turn: the call has no result yet.
        var seen = false
        for _ in 0..<40 where !seen {
            try await Task.sleep(for: .milliseconds(100))
            seen = ws.changedFiles.contains { $0.path == "format.py" }
        }
        #expect(seen == expectMidTurn, "mid-turn Changed Files: \(ws.changedFiles.map(\.path))")
        try await Task.sleep(for: .seconds(resultDelay))
        await t.emit(.toolResult(ToolResultMessage(toolUseID: "b1", isError: false, text: "ok", result: .none)))
        for _ in 0..<40 where !ws.changedFiles.contains(where: { $0.path == "format.py" }) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(ws.changedFiles.contains { $0.path == "format.py" }, "after the result: \(ws.changedFiles.map(\.path))")
        withExtendedLifetime(s) {}
    }

    @Test(.timeLimit(.minutes(1))) func quickEditIsSeenMidTurn() async throws {
        try await runTurn(thinkFor: 0.3, resultDelay: 0.1, expectMidTurn: true)
    }
}
