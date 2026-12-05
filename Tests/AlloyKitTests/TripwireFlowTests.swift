@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The disk tripwire: a full window on a project whose paths exist only through a host (`TranslatingHost`). Any code path
/// that still reaches this Mac's disk for a project path lands on the virtual root, which never exists, and fails.
@MainActor
@Suite(.serialized) struct TripwireFlowTests {
    final class ACPRig: @unchecked Sendable {
        private let lock = NSLock()
        private var _transports: [ScriptedTransport] = []
        private var _configs: [ACPLaunchConfiguration] = []
        var transports: [ScriptedTransport] { lock.withLock { _transports } }
        var configs: [ACPLaunchConfiguration] { lock.withLock { _configs } }
        var factory: ACPTransportFactory {
            { [self] c in let t = ScriptedTransport(); lock.withLock { _transports.append(t); _configs.append(c) }; return t }
        }
    }

    /// Yields until `condition` holds (up to ten seconds), then records a failure naming `what`.
    private func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<5000 where !condition() { try? await Task.sleep(nanoseconds: 2_000_000) }
        #expect(condition(), Comment(rawValue: "never became true: \(what)"))
    }

    private func tick(_ window: TestWindow, _ n: Int = 4) async { for _ in 0..<n { window.tick(); await Task.yield() } }

    private func real(_ r: URL, _ name: String) -> String? { try? String(contentsOf: r.appendingPathComponent(name), encoding: .utf8) }

    /// Covers, on a project whose paths exist only through a host: open, edit and save (File menu), tree expansion, search,
    /// git status and stage, an agent's file read, write and protected-write prompt with the ledger, a terminal, and a
    /// quit and restore. It does NOT cover `ACPTransport` and `ACPTranslator` (the agent turn is driven through
    /// `ACPFileHandling` on a scripted transport, since a host has no agent-spawn surface), nor a tree click (the folder is
    /// expanded through the model), nor LSP.
    @Test func tripwireFlows() async throws {
        let (host, v, r) = TranslatingHost.make()
        // `make` puts the host's folder (the project and its store) in its own temp directory; this test removes it.
        defer { try? FileManager.default.removeItem(at: r.deletingLastPathComponent()) }
        // The project on the host: a committed repository, one tracked file edited and one untracked.
        try git(r, "init", "-q", "-b", "main")
        try writeFile(r, "a.swift", "let a = 1\n")
        try writeFile(r, "Sources/Deep/B.swift", "let needle = 2\n")
        try writeFile(r, "notes.txt", "plain\n")
        try git(r, "add", "-A"); try git(r, "commit", "-qm", "init")
        try writeFile(r, "notes.txt", "plain\nchanged\n")
        // The agent's executable exists on the host only.
        try FileManager.default.createDirectory(at: r.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let exe = r.appendingPathComponent("bin/fake-agent")
        try "#!/bin/sh\n".write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        let agent = AgentDefinition(id: "fake", name: "Fake", command: v.appendingPathComponent("bin/fake-agent").path, args: ["acp"])

        let support = TempDir("alloy-tripwire-support")
        let acp = ACPRig(), transports = ScriptedTransports(), spawner = ScriptedPtySpawner()
        let bag = transports
        func makeWorkspace() -> Workspace {
            Workspace(projectRoot: v, appSupport: support.url, settings: AlloySettings(), host: host,
                      locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                      makeTransport: { _ in bag.make() }, makeACPTransport: acp.factory,
                      agentDefinitions: { [agent] }, home: v.appendingPathComponent("home"))
        }
        let ws = makeWorkspace()
        await ws.restoreUIState()
        ws.setMode(.code)
        // This workspace is not opened through a `RemoteWindow`, which is what tells a remote workspace its daemon has ptys (from the
        // hello's features). Since the terminal refusal reads that flag live, say here what the host offers: a daemon with ptys.
        ws.remoteTerminalsAvailable = true
        let store = TerminalPanelStore(workspace: ws, spawner: spawner, environment: ["SHELL": "/bin/sh"])
        #expect(store.refusal == nil, "a host with ptys must not refuse the terminal")
        let window = try alloyWindow(ws, terminal: store)
        await tick(window)

        // 1. Open a file, edit it and save it (through the File menu's Save).
        await ws.open("a.swift")
        let doc = try #require(ws.document("a.swift"))
        #expect(doc.buffer.snapshot().text == "let a = 1\n")
        _ = doc.buffer.replace(0..<0, with: "// hi\n")
        await tick(window)
        try window.testApp.performMenuBarItem(accessibilityIdentifier: "file-save")
        await waitUntil("saved through the host") { real(r, "a.swift") == "// hi\nlet a = 1\n" }
        await waitUntil("buffer clean after the save") { !doc.isDirty }

        // 2. Expand the tree, search, and open a result.
        ws.expandedFolders.insert("Sources")
        await ws.refreshFileTreeNow()
        await tick(window)
        #expect(ws.fileTree.snapshot.children(of: "Sources").map(\.path) == ["Sources/Deep"])
        let model = ws.search
        model.setQuery(SearchQuery(text: "needle"))
        model.submit()
        await waitUntil("search finished") { model.facts != nil && !model.isRunning }
        #expect(model.groups.map(\.path) == ["Sources/Deep/B.swift"])
        await ws.open(try #require(model.groups.first).path)
        #expect(ws.document("Sources/Deep/B.swift")?.buffer.snapshot().text == "let needle = 2\n")

        // 3. Read git status and stage a file.
        let coordinator = GitCoordinator.install(on: ws)
        await coordinator.service.refreshNow()
        let status = try #require(await coordinator.service.status)
        #expect(status.branch == "main")
        #expect(status.entries["notes.txt"]?.display == .modified)
        #expect((await coordinator.service.stage(["notes.txt"])).ok)
        #expect(try git(r, "diff", "--cached", "--name-only").trimmingCharacters(in: .whitespacesAndNewlines) == "notes.txt")

        // 4. An agent turn reads and writes a file, a protected write waits for the user's answer, and the ledger records both.
        let session = await ws.newSession(name: "Ann", backend: .acp(agentID: "fake"))
        let index = acp.transports.count - 1
        await acp.transports[index].emit(.systemInit(SystemInit(model: "", permissionMode: "", sessionID: "ses_0", tools: [], slashCommands: [])))
        await waitUntil("idle") { session.status == .idle }
        let files = try #require(acp.configs[index].fileService)
        #expect(try await files.readTextFile(path: "Sources/Deep/B.swift", line: nil, limit: nil) == "let needle = 2\n")
        try await files.writeTextFile(path: "agent.txt", content: "from the agent\n")
        #expect(real(r, "agent.txt") == "from the agent\n")
        try writeFile(r, ".env", "SECRET=1\n")
        let protectedWrite = Task { @MainActor in try await files.writeTextFile(path: ".env", content: "SECRET=2\n") }
        await waitUntil("permission card") { session.transcript.blocks.contains { if case .permission(let p) = $0 { p.state == .pending } else { false } } }
        let card = try #require(session.transcript.blocks.compactMap { b -> PermissionBlock? in
            if case .permission(let p) = b, p.state == .pending { return p } else { return nil }
        }.first)
        #expect(real(r, ".env") == "SECRET=1\n")
        await ws.answerPermission(session: session.id, requestID: card.requestID, allow: true)
        try await protectedWrite.value
        #expect(real(r, ".env") == "SECRET=2\n")
        await ws.settle()
        #expect(ws.ledger.files["agent.txt"]?.edits.map(\.author) == [.session(session.id)])
        #expect(ws.ledger.files[".env"] != nil)
        #expect(ws.readIndex.entries(of: session.id).count == 1)
        await tick(window)

        // 4b. What a daemon's agent does through the link: a forwarded read and write (the daemon's `acp.fs.*` requests, by the
        // project's absolute path on the host) and, for a write made while no Mac was attached, a while-away import. All of it
        // lands through the host, so the real files change and the virtual root is never opened.
        let forwardedRead = try await ws.handleForwardedACPRead(session: session.id, path: v.appendingPathComponent("Sources/Deep/B.swift").path,
                                                                line: nil, limit: nil)
        #expect(forwardedRead == "let needle = 2\n")
        try await ws.handleForwardedACPWrite(session: session.id, path: v.appendingPathComponent("forwarded.txt").path, content: "forwarded\n")
        #expect(real(r, "forwarded.txt") == "forwarded\n")
        await ws.settle()
        #expect(ws.ledger.files["forwarded.txt"]?.edits.map(\.author) == [.session(session.id)])
        // The daemon wrote `away.txt` on the host with nobody attached; its log entry arrives when the Mac comes back.
        try writeFile(r, "away.txt", "while away\n")
        ws.importWhileAway([WhileAwayEntry(sessionID: session.id, path: "away.txt", date: Date(), beforeSHA256: nil,
                                           afterSHA256: WhileAwayEntry.hash("while away\n"), after: "while away\n")])
        await ws.settle()
        #expect(ws.ledger.files["away.txt"]?.edits.map(\.author) == [.session(session.id)])
        #expect(ws.ledger.files["away.txt"]?.text.text == "while away\n", "the import put the entry's text into the ledger")

        // 5. Open a terminal (the View menu's toggle); its shell starts at the project's root on the host.
        try window.testApp.performMenuBarItem(accessibilityIdentifier: "view-toggle-terminal")
        await tick(window)
        await waitUntil("terminal spawned") { spawner.requests.count == 1 }
        #expect(spawner.requests.first?.cwd == v.path)
        await store.manager?.shutdown()

        // 6. Quit and restore: a second window on the same host finds the sessions, the ledger and the tabs.
        await ws.flushUIState()
        await ws.stopAll()
        await ws.settle()
        let again = makeWorkspace()
        await again.restore()
        #expect(again.records.contains { $0.id == session.id })
        #expect(again.ledger.files["agent.txt"] != nil)
        #expect(again.document("a.swift") != nil || again.tabs(in: again.defaultPane).contains("a.swift"))

        // No step reported a problem (a bypassed or failed host call would have).
        #expect(ws.errors.isEmpty, Comment(rawValue: "workspace problems: \(ws.errors)"))
        #expect(again.errors.isEmpty, Comment(rawValue: "restored workspace problems: \(again.errors)"))
        _ = support
    }
}
