import AlloyCore
import AlloyLSP
import AlloyTerminal
import AlloyTestSupport
import Foundation
import MetalUITerminal
import MetalUITerminalUI
import Testing
@testable import AlloyKit

/// A scripted host process layer: `locate` answers from a table and records what it was asked.
private final class ScriptedProcesses: HostProcesses, @unchecked Sendable {
    let isLocal = false
    let home = URL(fileURLWithPath: "/remote/home")
    private let lock = NSLock()
    private var asked: [String] = []
    var requests: [String] { lock.withLock { asked } }
    let table: [String: String]
    init(_ table: [String: String]) { self.table = table }
    func loginPATH() async -> String? { nil }
    func locate(_ name: String, override: String?, extraDirectories: [URL]) async -> URL? {
        lock.withLock { asked.append(name) }
        return table[name].map { URL(fileURLWithPath: $0) }
    }
    func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
             terminateAfter: Double, killAfter: Double) async -> HostRun { HostRun(status: 1) }
    func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool,
             terminateAfter: Double, killAfter: Double) async -> HostRun { HostRun(status: 1) }
}

/// A remote-looking host whose process layer is scripted.
private struct ScriptedHost: ProjectHost {
    let base: TranslatingHost
    let processes: any HostProcesses
    var id: HostID { base.id }
    var fs: any HostFileSystem { base.fs }
    func changes(root: URL) -> any FileChangeSource { base.changes(root: root) }
    func projectStore(root: URL, appSupport: URL) -> URL { base.projectStore(root: root, appSupport: appSupport) }
    func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                maxResults: Int) -> AsyncStream<SearchBatch> {
        base.search(root: root, query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated, maxResults: maxResults)
    }
}

@MainActor struct HostTerminalLSPTests {
    private func settle(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<2000 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return condition()
    }

    @Test func terminalCwdCheckedThroughHost() async throws {
        let (host, virtualRoot, realRoot) = TranslatingHost.make()
        try FileManager.default.createDirectory(at: realRoot.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let spawner = ScriptedPtySpawner()
        let notices = NoticeLog()
        let manager = TerminalManager(
            spawner: spawner, fs: host.fs, settings: { TerminalSettings() }, projectRoot: virtualRoot.path,
            environment: ["SHELL": "/bin/sh"], home: "/remote/home",
            delegate: .init(notice: { _, text in notices.add(text) }))
        let good = UUID(), bad = UUID()
        manager.spawnIfNeeded([(good, virtualRoot.appendingPathComponent("sub").path),
                               (bad, virtualRoot.appendingPathComponent("gone").path)])
        // Nothing spawns on the local disk's say-so: the virtual paths exist only through the host.
        #expect(await settle { spawner.requests.count == 2 })
        let cwds = Set(spawner.requests.map(\.cwd))
        #expect(cwds == [virtualRoot.appendingPathComponent("sub").path, virtualRoot.path])
        #expect(notices.all.contains { $0.contains("gone") && $0.contains("not found") })
        await manager.shutdown()
    }

    @Test func terminalLinkResolvesThroughHost() async throws {
        let (host, virtualRoot, realRoot) = TranslatingHost.make()
        try FileManager.default.createDirectory(at: realRoot.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "x\n".write(to: realRoot.appendingPathComponent("Sources/A.swift"), atomically: true, encoding: .utf8)
        let appSupport = TempFiles.directory("alloy-hostlink-support")
        let workspace = Workspace(projectRoot: virtualRoot, appSupport: appSupport, settings: AlloySettings(), host: host)
        let store = TerminalPanelStore(workspace: workspace, spawner: ScriptedPtySpawner(), environment: ["SHELL": "/bin/sh"])
        workspace.toggleTerminal()
        let pane = try #require(workspace.terminalLayout.active?.focusedPane)
        let text = "error: Sources/A.swift:3 boom"
        func query(_ t: String) -> TerminalLinkQuery { TerminalLinkQuery(cell: TerminalPosition(row: 0, col: 10), rowText: t, phase: .hover) }
        // The first hover starts the host lookup; a later one sees its answer.
        var target = store.linkQuery(pane, query(text))
        if target == nil {
            #expect(await settle { target = store.linkQuery(pane, query(text)); return target != nil })
        }
        #expect(target?.payload == "file:Sources/A.swift:3")
        let missing = "error: Sources/Nope.swift:3 boom"
        _ = store.linkQuery(pane, query(missing))
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(store.linkQuery(pane, query(missing)) == nil)
        await store.manager?.shutdown()
    }

    @Test func serverLocatorUsesHostPATH() async {
        let processes = ScriptedProcesses(["rust-analyzer": "/remote/bin/rust-analyzer"])
        let locator = ServerLocator(processes: processes)
        #expect(await locator.resolveAsync("rust-analyzer") == "/remote/bin/rust-analyzer")
        #expect(await locator.resolveAsync("nothing-here") == nil)
        #expect(processes.requests == ["rust-analyzer", "nothing-here"])
        _ = await locator.resolveAsync("rust-analyzer")   // a hit is cached
        #expect(processes.requests.count == 2)
    }

    @Test func hostLocatorSyncResolveNeverTouchesLocalDisk() async {
        // `ls` exists at /bin/ls on this Mac; a host locator must not find it by looking here.
        let processes = ScriptedProcesses(["ls": "/remote/bin/ls"])
        let locator = ServerLocator(processes: processes)
        #expect(locator.resolve("ls") == nil)
        #expect(locator.resolve("/bin/ls") == nil)
        #expect(await locator.resolveAsync("ls") == "/remote/bin/ls")
        #expect(locator.resolve("ls") == "/remote/bin/ls")
    }

    @Test func terminalLinkRejectsSymlinkEscapeThroughHost() async throws {
        let (host, virtualRoot, realRoot) = TranslatingHost.make()
        let outside = TempFiles.directory("alloy-hostlink-outside")
        try "x\n".write(to: outside.appendingPathComponent("secret.swift"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: realRoot.appendingPathComponent("link"), withDestinationURL: outside)
        try "x\n".write(to: realRoot.appendingPathComponent("ok.swift"), atomically: true, encoding: .utf8)
        let workspace = Workspace(projectRoot: virtualRoot, appSupport: TempFiles.directory("alloy-hostlink2"),
                                  settings: AlloySettings(), host: host)
        let store = TerminalPanelStore(workspace: workspace, spawner: ScriptedPtySpawner(), environment: ["SHELL": "/bin/sh"])
        workspace.toggleTerminal()
        let pane = try #require(workspace.terminalLayout.active?.focusedPane)
        func query(_ t: String) -> TerminalLinkQuery { TerminalLinkQuery(cell: TerminalPosition(row: 0, col: 10), rowText: t, phase: .hover) }
        let good = "error: ok.swift:3 boom", bad = "error: link/secret.swift:3 boom"
        var target: TerminalLinkTarget?
        #expect(await settle { target = store.linkQuery(pane, query(good)); return target != nil })
        #expect(target?.payload == "file:ok.swift:3")
        for _ in 0..<5 { _ = store.linkQuery(pane, query(bad)); try await Task.sleep(nanoseconds: 30_000_000) }
        #expect(store.linkQuery(pane, query(bad)) == nil)
        await store.manager?.shutdown()
    }

    @Test func startupInputSurvivesRemoteSpawn() async throws {
        let (host, virtualRoot, _) = TranslatingHost.make()
        let workspace = Workspace(projectRoot: virtualRoot, appSupport: TempFiles.directory("alloy-hostinput"),
                                  settings: AlloySettings(), host: host)
        // Not opened through a `RemoteWindow`, which is what tells a remote workspace its daemon has ptys (the hello's features);
        // the terminal refuses without it. Say here what the host offers: a daemon with ptys.
        workspace.remoteTerminalsAvailable = true
        let spawner = ScriptedPtySpawner()
        let store = TerminalPanelStore(workspace: workspace, spawner: spawner, environment: ["SHELL": "/bin/sh"])
        workspace.runTerminalTask?("task", "echo hi")
        // Titling the new tab already bumps `revision`; only the `spawned` callback can bump it after this point.
        let before = store.revision
        #expect(await settle { spawner.spawned.first?.written.isEmpty == false })
        #expect(spawner.spawned.first?.written == Array("echo hi\n".utf8))
        #expect(store.revision > before)
        await store.manager?.shutdown()
    }

    @Test func installOnRemoteWorkspaceWiresTheHost() async {
        let (host, virtualRoot, _) = TranslatingHost.make()
        let processes = ScriptedProcesses(["pyright-langserver": "/remote/bin/pyright-langserver"])
        let remote = ScriptedHost(base: host, processes: processes)
        let workspace = Workspace(projectRoot: virtualRoot, appSupport: TempFiles.directory("alloy-hostlsp"),
                                  settings: AlloySettings(), host: remote)
        let coordinator = LSPCoordinator.install(on: workspace, launcher: ServerLauncher { _, _, _ in throw CancellationError() })
        #expect(!coordinator.hostFS.isLocal)
        #expect(await coordinator.locator.resolveAsync("pyright-langserver") == "/remote/bin/pyright-langserver")
        let local = Workspace(projectRoot: TempFiles.directory("alloy-hostlsp-local"), appSupport: TempFiles.directory("alloy-hostlsp2"),
                              settings: AlloySettings())
        #expect(LSPCoordinator.install(on: local, launcher: ServerLauncher { _, _, _ in throw CancellationError() }).hostFS.isLocal)
    }

    @Test func configProbeReadsThroughHost() async throws {
        let (host, virtualRoot, realRoot) = TranslatingHost.make()
        try FileManager.default.createDirectory(at: realRoot.appendingPathComponent("web/src"), withIntermediateDirectories: true)
        try "{}".write(to: realRoot.appendingPathComponent("web/eslint.config.js"), atomically: true, encoding: .utf8)
        try #"{"eslintConfig":{}}"#.write(to: realRoot.appendingPathComponent("pkg.json"), atomically: true, encoding: .utf8)
        let probe = ConfigProbe(fs: host.fs)
        #expect(await probe.hasConfigAsync(for: "web/src/a.js", names: ["eslint.config.*"], root: virtualRoot))
        #expect(await probe.hasConfigAsync(for: "other/a.js", names: ["eslint.config.*"], root: virtualRoot) == false)
        #expect(await probe.hasConfigAsync(for: "a.js", names: ["pkg.json#eslintConfig"], root: virtualRoot))
        #expect(await probe.hasConfigAsync(for: "a.js", names: ["pkg.json#other"], root: virtualRoot) == false)
    }

    @Test func referencePreviewsReadThroughHost() async throws {
        let (host, virtualRoot, realRoot) = TranslatingHost.make()
        try "one\n  two  \nthree\n".write(to: realRoot.appendingPathComponent("t.txt"), atomically: true, encoding: .utf8)
        let lines = await ReferenceParsing.readLines(fs: host.fs, root: virtualRoot, path: "t.txt", lines: [1, 2])
        #expect(lines == [1: "  two  ", 2: "three"])
        #expect(await ReferenceParsing.readLines(fs: host.fs, root: virtualRoot, path: "nope", lines: [0]).isEmpty)
    }
}

private final class NoticeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    func add(_ t: String) { lock.withLock { texts.append(t) } }
    var all: [String] { lock.withLock { texts } }
}
