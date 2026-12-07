@testable import AlloyCore
@testable import AlloyKit
import AlloyPlugins
@testable import AlloyRemote
import AlloyTestSupport
import Darwin
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// One remote window, end to end, over the fake ssh to a local daemon (`RemoteWindowRig`: temp HOME, temp project,
/// `ALLOY_HOST_LAUNCHD=0`), and the tripwire that a remote window starts no process on this Mac.
@MainActor
@Suite(.serialized) struct RemoteEndToEndTests {
    // MARK: End to end

    @Test func remoteEndToEnd() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        let dir = rig.project.url
        try RemoteE2EFixtures.makeRepository(dir)
        // Autosave runs only when the test says, so an open dirty buffer stays dirty until a step saves it.
        let autosave = ManualClock()
        try await rig.open(make: { host in
            Workspace(projectRoot: rig.root, appSupport: rig.support.url, settings: AlloySettings(), host: host,
                      makeTransport: { _ in rig.transports.make() }, autosaveClock: autosave)
        })
        let ws = try #require(rig.workspace)
        // As `openRemoteProject` in main.swift: git runs on the host, the project is watched.
        let repo = GitCoordinator.installLive(on: ws)
        ws.startWatching()
        func disk(_ name: String) -> String { RemoteE2EFixtures.read(dir.appendingPathComponent(name)) }
        func text(_ path: String) -> String? { ws.document(path)?.buffer.snapshot().text }

        // Open, edit, save: the file on the server changes.
        await ws.open("a.swift")
        let a = try #require(ws.document("a.swift"))
        _ = a.buffer.replace(0..<0, with: "// edited over the link\n")
        try await ws.save("a.swift")
        #expect(disk("a.swift") == "// edited over the link\nlet a = 1\n")
        #expect(!a.isDirty)

        // Browse: the tree lists the server's folders and files.
        ws.fileTreeViewAppeared()
        await rig.until("tree listed") { ws.fileTree.snapshot.contains("src/b.swift") }
        #expect(ws.fileTree.snapshot.contains("a.swift"))
        #expect(ws.fileTree.snapshot.contains("e.swift"))

        // Search, with an open dirty buffer as an overlay: its unsaved line is found, and a closed file's line on disk too.
        await ws.open("src/b.swift")
        let b = try #require(ws.document("src/b.swift"))
        _ = b.buffer.replace(0..<0, with: "let needle = 0\n")
        ws.search.setQuery(SearchQuery(text: "needle"))
        ws.search.submit()
        await rig.until("search finished") { !ws.search.isRunning }
        #expect(ws.search.groups.map(\.path).sorted() == ["e.swift", "src/b.swift"])
        #expect(!disk("src/b.swift").contains("needle"), "the overlay hit came from the buffer, not the disk")
        try await ws.save("src/b.swift")
        #expect(disk("src/b.swift") == "let needle = 0\nlet b = 1\n")

        // Stage and commit: git runs on the server and the commit is there.
        let staged = await repo.service.stage(["a.swift"])
        #expect(staged.ok, Comment(rawValue: staged.stderr))
        let committed = await repo.service.commit(message: "edit a over the link")
        #expect(committed.ok, Comment(rawValue: committed.stderr))
        #expect(try git(dir, "log", "-1", "--format=%s").trimmingCharacters(in: .whitespacesAndNewlines) == "edit a over the link")
        #expect(try git(dir, "show", "--name-only", "--format=", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines) == "a.swift")

        // Two unsaved edits, then the link dies: read-only, the banner, the edits kept, nothing saved.
        await ws.open("c.swift")
        await ws.open("d.swift")
        let c = try #require(ws.document("c.swift")), d = try #require(ws.document("d.swift"))
        _ = c.buffer.replace(0..<0, with: "typed\n")
        _ = d.buffer.replace(0..<5, with: "ALPHA")
        try rig.killLink()
        let reason = Workspace.reconnectingReason(to: rig.alias)
        await rig.until("offline") { ws.remoteAvailability == .offline(reason: reason) && rig.clock.sleeping > 0 }
        #expect(rig.label("remote-banner-text") == "Reconnecting to \(rig.alias)\u{2026}")
        #expect(rig.label("remote-banner-action") == "Retry now")
        #expect(c.state == .readOnly(reason: reason) && c.buffer.isReadOnly)
        #expect(a.state == .readOnly(reason: reason))
        await #expect(throws: RemoteReadOnly(reason: reason)) { try await ws.save("c.swift") }
        #expect(c.isDirty && d.isDirty)
        #expect(text("c.swift") == "typed\none\ntwo\nthree\nfour\nfive\n")

        // Another program changes both files on the server while the link is down: one change apart from the typing, one on it.
        try "one\ntwo\nthree\nfour\nFIVE\n".write(to: dir.appendingPathComponent("c.swift"), atomically: true, encoding: .utf8)
        try "omega\nbeta\n".write(to: dir.appendingPathComponent("d.swift"), atomically: true, encoding: .utf8)

        // Reconnect: editable again, and the outside-edit conflict flow merges instead of overwriting.
        rig.connection.retryNow()
        await rig.until("online") { ws.remoteAvailability == .online }
        #expect(!rig.exists("remote-banner"))
        // `.online` starts the re-sync, which hands the editors back only after it has stat-ed every open file on the server
        // (a task of its own), so editable is a later event than online: wait for it, then check it.
        await rig.until("editors back") { c.state == .editable && !c.buffer.isReadOnly }
        #expect(c.state == .editable && !c.buffer.isReadOnly)
        let merged = "typed\none\ntwo\nthree\nfour\nFIVE\n"
        await rig.until("merged and saved") {
            autosave.advance(by: 1.1)
            return disk("c.swift") == merged && !c.isDirty && !d.isDirty
        }
        #expect(text("c.swift") == merged)
        #expect(text("d.swift") == "ALPHA\nbeta\n")
        #expect(ws.notices.contains { $0.path == "d.swift" && $0.text.contains("overlaps") })
        #expect(!ws.notices.contains { $0.path == "c.swift" })
        // The re-sync that `.online` started keeps going after the merge is on the server (the rest of its steps, and autosave
        // staying paused until the last one): let it finish before the next step edits a file, or its end would save that edit.
        await RemoteE2EFixtures.drain(ws, autosave)

        // A second client attaches: this one is taken over, says so, and never writes again.
        _ = a.buffer.replace(0..<0, with: "// not saved\n")
        let other = try await rig.otherMacTakesOver()
        let mine = "This project is open on Other Mac"
        await rig.until("taken over") { ws.remoteAvailability == .takenOver(by: "Other Mac") }
        #expect(rig.label("remote-banner-text") == mine)
        #expect(rig.label("remote-banner-action") == "Reopen here")
        #expect(a.state == .readOnly(reason: mine))
        // What the server holds from the moment the takeover is known; the timers that fire next (autosave of the edit
        // above included) must not change it.
        let hostHome = try #require(rig.connection.host?.processes.home)
        let watched = RemoteE2EFixtures.serverRoots(dir, rig: rig, home: hostHome)
        let before = RemoteE2EFixtures.files(under: watched)
        let head = try git(dir, "rev-parse", "HEAD")
        await RemoteE2EFixtures.drain(ws, autosave)
        await #expect(throws: RemoteReadOnly.self) { try await ws.save("a.swift") }
        await ws.saveAll()
        autosave.advance(by: 5)
        await ws.autosave.idle()
        ws.persistLedger(); ws.persistSessions(); ws.persistClaims(); ws.persistTold()
        let stage = await repo.service.stage(["a.swift"])
        #expect(!stage.ok && stage.stderr == mine)
        let commit = await repo.service.commit(message: "never")
        #expect(!commit.ok && commit.stderr == mine)
        try await Task.sleep(for: .milliseconds(300))
        await RemoteE2EFixtures.drain(ws, autosave)
        #expect(RemoteE2EFixtures.files(under: watched) == before, "the taken-over client wrote nothing on the server")
        #expect(try git(dir, "rev-parse", "HEAD") == head)
        #expect(text("a.swift") == "// not saved\n// edited over the link\nlet a = 1\n")
        #expect(a.isDirty)
        await other.close()
        await rig.close()
    }

    // MARK: Tripwire

    /// Through every path a user reaches in a remote window (open, terminal panel, a .swift file with completion and hover,
    /// the plugin startup hook with an enabled scripted plugin, New Session, git stage and commit), no process starts on this
    /// Mac except the ssh named by `ALLOY_SSH` and what runs below it (the fake ssh runs the server here).
    @Test func remoteWindowSpawnsNothingLocally() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let dir = rig.project.url
        try RemoteE2EFixtures.makeRepository(dir)
        // `ALLOY_SSH` through a wrapper that writes its own pid before it execs the fake ssh (exec keeps the pid): the
        // ssh children are known by pid without trusting any seam of Alloy's.
        let sshPIDs = rig.support.file("ssh-pids")
        let wrapper = rig.support.file("ssh")
        let fakeSSH = try #require(rig.ssh.environment["ALLOY_SSH"] ?? nil)
        try "#!/bin/sh\necho $$ >> '\(sshPIDs.path)'\nexec '\(fakeSSH)' \"$@\"\n".write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        rig.ssh.set("ALLOY_SSH", wrapper.path)
        // A cached login-shell answer from an earlier test would hide a probe; a fresh process (a new Alloy) has none.
        ClaudeLocator.resetLoginShellCache()
        let ssh = rig.ssh
        let watch = ChildProcessWatch(serverRoots: { ssh.daemonPID.map { [$0] } ?? [] })
        defer { watch.stop() }
        var strays: [ChildProcessWatch.Seen] = []
        defer { ChildProcessWatch.killAlive(strays) }

        // Open, with the workspace and the terminal store production builds (real agent transport, LivePtySpawner).
        watch.sample("open")
        // Agents and terminals are on: sessions and shells run on the server, so none of them starts anything here.
        try await rig.open(liveTerminal: true)
        let ws = try #require(rig.workspace)
        let repo = GitCoordinator.installLive(on: ws)
        ws.startWatching()
        watch.sample("opened")

        // Plugins as main.swift wires them: the coordinator's PATH comes from the login shell; an enabled scripted plugin
        // with an onStartup hook; the startup scan, then the startup hook.
        let probes = ProbeCount()
        let coordinator = PluginCoordinator(paths: PluginPaths(appSupport: ws.appSupport), registry: rig.center.registry, themes: nil,
                                            pathDirs: {
                                                probes.bump()
                                                return (ClaudeLocator.loginShell().path ?? ProcessInfo.processInfo.environment["PATH"] ?? "")
                                                    .split(separator: ":").map(String.init)
                                            }, scriptedPluginsSupported: true, secrets: InMemorySecretStore())
        rig.center.plugins = coordinator
        let pluginID = "dev.test.tripwire"
        let paths = PluginPaths(appSupport: ws.appSupport)
        let folder = try writeFakePlugin(id: pluginID, in: paths.plugins, activation: ["onStartup"])
        var settings = ws.settings
        settings.plugins[pluginID] = PluginSetting(source: .folder(path: folder.path))
        settings.plugins[pluginID]?.version = "1.0.0"
        try ws.updateSettings(settings)
        coordinator.bind(ws)
        coordinator.adopt(catalog: PluginCatalog.scan(paths.plugins, pathDirs: [fakePluginDirectory]))
        try coordinator.enable(pluginID)
        await coordinator.activate()
        coordinator.noteStartupComplete()
        _ = await coordinator.activate(plugin: pluginID, .command)
        try await Task.sleep(for: .milliseconds(300))
        watch.sample("plugins")

        // The terminal panel, a new terminal and a task line.
        ws.setMode(.code)
        rig.tick()
        ws.toggleTerminal()
        rig.tick(5)
        _ = rig.center.registry.run(id: "terminal.new")
        ws.runTerminalTask?("task", "echo hi")
        rig.tick(5)
        #expect(!rig.exists("terminal-remote-off"), "the terminal panel runs shells (on the server)")
        // The shell is the daemon's: `pty.list` names it.
        let host = try #require(rig.connection.host)
        var ptys: [HostRPC.PtyInfo] = []
        for _ in 0 ..< 100 where ptys.isEmpty {
            ptys = (try? await host.ptyList(root: rig.root)) ?? []
            if ptys.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(!ptys.isEmpty, "the remote terminal is a pty in the daemon")
        watch.sample("terminal")

        // A .swift file: typing, completion (⌃Space), hover, and the language commands.
        await ws.open("a.swift")
        rig.tick(5)
        let code = try #require(try rig.window.elements(where: { $0.identifier?.hasPrefix("code-view") == true }).first)
        try rig.window.click(code)
        rig.window.typeText("a.")
        rig.window.typeKey(.space, modifierFlags: [.control])
        try rig.window.hover(code)
        rig.tick(5)
        for id in ["go.definition", "go.references", "go.symbol"] {
            _ = rig.center.registry.run(id: id)
            rig.tick()
            rig.window.typeKey(.escape)
        }
        try await Task.sleep(for: .milliseconds(300))
        watch.sample("language")

        // New Session, every way a user asks for one.
        _ = rig.center.registry.run(id: "session.new")
        ws.startNewSession()
        if let pill = try? rig.window.element(identifier: "title-new-session") { try? rig.window.click(pill) }
        rig.tick(5)
        try await Task.sleep(for: .milliseconds(300))
        // Sessions are made and started: their agent (the fake claude) is a child of the daemon.
        // The window's own first session (made at open) stays dormant until a prompt; the ones asked for here are started.
        let first = try #require(ws.sessions.first)
        #expect(first.status == .dormant)
        await rig.until("sessions started") {
            ws.sessions.count > 1 && ws.sessions.filter { $0.id != first.id }.allSatisfy { $0.status == .idle }
        }
        watch.sample("new session")

        // Search and git: both run on the server.
        ws.search.setQuery(SearchQuery(text: "needle"))
        ws.search.submit()
        await rig.until("search finished") { !ws.search.isRunning }
        try await ws.save("a.swift")
        let staged = await repo.service.stage(["a.swift"])
        #expect(staged.ok, Comment(rawValue: staged.stderr))
        watch.sample("staged")
        let committed = await repo.service.commit(message: "tripwire")
        #expect(committed.ok, Comment(rawValue: committed.stderr))
        await repo.service.refreshNow()
        try await Task.sleep(for: .milliseconds(200))
        watch.sample("committed")
        // A quiet second, so anything debounced (a language-server start, a plugin rescan, autosave) lands in the window.
        try await Task.sleep(for: .seconds(1))
        rig.tick(5)
        watch.sample("quiet")

        watch.stop()
        let sshList = ChildProcessWatch.pids(in: sshPIDs)
        strays = watch.strays(allowedRoots: sshList)
        let seen = watch.observed
        #expect(strays.isEmpty, Comment(rawValue: "processes started on this Mac:\n" + strays.map(\.description).joined(separator: "\n")))
        // The watch worked: it saw this session's ssh children, and git running on the server for the stage and commit.
        #expect(seen.contains { $0.parent == getpid() && sshList.contains($0.pid) }, "no ssh child seen")
        #expect(seen.contains { $0.isGit }, Comment(rawValue: "no git seen on the server; seen:\n" + seen.map(\.description).joined(separator: "\n")))
        #expect(watch.sampleCount > 100, "the poller ran (\(watch.sampleCount) samples)")
        print("tripwire: \(watch.sampleCount) samples, \(seen.count) processes seen, \(sshList.count) ssh, \(seen.filter(\.isGit).count) git")
        // Alloy's own refusals agree, and the commit is on the server.
        #expect(!coordinator.hasHost)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("log.jsonl").path), "no plugin process ran")
        #expect(probes.isEmpty, "the login-shell PATH lookup ran \(probes.count) time(s)")
        #expect(try git(dir, "log", "-1", "--format=%s").trimmingCharacters(in: .whitespacesAndNewlines) == "tripwire")
        await coordinator.shutdown()
        await rig.close()
    }

    /// The tripwire's positive control: the same watch over a local window sees its git (a known local spawn) and flags it.
    @Test func localWindowSpawnIsSeenByTheWatch() async throws {
        let rig = Rig()
        try RemoteE2EFixtures.makeRepository(rig.root)
        let window = try alloyWindow(rig.workspace)
        let coordinator = GitCoordinator.install(on: rig.workspace)
        await coordinator.service.refreshNow()
        let watch = ChildProcessWatch(serverRoots: { [] })
        defer { watch.stop() }
        var strays: [ChildProcessWatch.Seen] = []
        defer { ChildProcessWatch.killAlive(strays) }
        // A local window's git status, once.
        watch.sample("git status")
        await coordinator.service.refreshNow()
        // A child that lives well under a millisecond, reaped at once, spawned once with no retry: the fork wake catches it.
        watch.sample("true")
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
        defer { argv.forEach { free($0) } }
        #expect(posix_spawn(&pid, "/usr/bin/true", nil, nil, argv, nil) == 0)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
        try await Task.sleep(for: .milliseconds(50))
        watch.stop()
        strays = watch.strays(allowedRoots: [])
        let seen = "seen:\n" + strays.map(\.description).joined(separator: "\n")
        #expect(strays.contains { $0.isGit && $0.argv.contains("status") }, Comment(rawValue: seen))
        #expect(strays.contains { $0.pid == pid }, Comment(rawValue: "/usr/bin/true (pid \(pid)) not seen; " + seen))
        #expect(!strays.contains { $0.unattributedFork }, Comment(rawValue: seen))
        #expect(watch.forkCount >= 2, "fork wakes: \(watch.forkCount)")
        print("positive control: \(watch.sampleCount) samples, \(watch.forkCount) fork wakes, caught \(strays.count) strays")
        _ = window
        await rig.workspace.stopAll()
    }
}

/// The plugin catalog of a process that hosts a remote project is scanned without the login-shell PATH lookup; a local
/// project's scan is as before.
@MainActor
@Suite(.serialized) struct RemotePluginScanTests {
    static let pluginID = "dev.test.node-themes"
    static let themeID = "plugin/dev.test.node-themes/midnight"

    /// A plugin run by an interpreter looked up on PATH (one that is on no PATH here), shipping a theme.
    static func writeInterpreterPlugin(in plugins: URL) throws -> URL {
        let folder = plugins.appendingPathComponent(pluginID)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("themes"), withIntermediateDirectories: true)
        try #"{"id":"\#(pluginID)","name":"Node Themes","version":"1.0.0","main":{"command":"alloy-no-such-interpreter","args":["main.js"]},"contributes":{"themes":[{"path":"themes/midnight.json"}]}}"#
            .write(to: folder.appendingPathComponent("alloy-plugin.json"), atomically: true, encoding: .utf8)
        try PluginRig.midnight.write(to: folder.appendingPathComponent("themes/midnight.json"), atomically: true, encoding: .utf8)
        try "".write(to: folder.appendingPathComponent("main.js"), atomically: true, encoding: .utf8)
        return folder
    }

    /// A coordinator as `.live` makes it, whose PATH lookup is counted (and finds nothing).
    /// A coordinator as `.live` makes it, whose PATH lookup is counted and answers `dirs`.
    static func coordinator(_ workspace: Workspace, registry: CommandRegistry, themes: ThemeController?, probes: ProbeCount,
                            dirs: [String] = []) -> PluginCoordinator {
        PluginCoordinator(paths: PluginPaths(appSupport: workspace.appSupport), registry: registry, themes: themes,
                          pathDirs: { probes.bump(); return dirs }, scriptedPluginsSupported: true, secrets: InMemorySecretStore(),
                          sandbox: PassthroughSandbox.override)
    }

    /// `enable` refuses a manifest that failed to load (its interpreter is on no PATH), and not for any other reason.
    static func expectBadManifest(_ c: PluginCoordinator, sourceLocation: SourceLocation = #_sourceLocation) {
        let error = #expect(throws: PluginError.self, sourceLocation: sourceLocation) { try c.enable(pluginID) }
        guard case .badManifest(let why)? = error else {
            Issue.record("not badManifest: \(String(describing: error))", sourceLocation: sourceLocation)
            return
        }
        #expect(why.contains("alloy-no-such-interpreter"), sourceLocation: sourceLocation)
    }

    /// Waits (at most 5 s) until `c` adopted a catalog after `before` adoptions.
    static func waitForAdoption(_ c: PluginCoordinator, after before: Int) async throws {
        for _ in 0..<500 where c.catalogAdoptions <= before { try await Task.sleep(for: .milliseconds(10)) }
        #expect(c.catalogAdoptions > before, "a catalog was adopted")
    }

    @Test func remoteWindowAppliesAnInterpreterPluginsThemeWithoutAPathLookup() async throws {
        let (host, v, r) = TranslatingHost.make()
        let rig = Rig(remote: (host, v, r))
        let themes = ThemeController(workspace: rig.workspace, host: PluginRig.Host(), watcher: nil)
        themes.stop()
        let probes = ProbeCount()
        let c = Self.coordinator(rig.workspace, registry: CommandRegistry(workspace: { rig.workspace }), themes: themes, probes: probes)
        _ = try Self.writeInterpreterPlugin(in: PluginPaths(appSupport: rig.workspace.appSupport).plugins)
        c.bind(rig.workspace)
        await c.activate()
        try c.enable(Self.pluginID)
        c.noteStartupComplete()
        #expect(probes.isEmpty, "no login-shell PATH lookup for a remote project")
        #expect(themes.library.all.contains { $0.id == Self.themeID }, "the plugin's theme applies")
        // Its process part is what is refused, with U2's reason.
        #expect(c.status.rows.first { $0.id == Self.pluginID }?.status
                == .failedToStart(RemoteFeatureRefused.pluginProcesses.errorDescription ?? ""))
        #expect(!c.hasHost)
        await c.shutdown()
    }

    @Test func remoteWindowProcessSkipsTheLookupBeforeItsProjectIsBound() async throws {
        // main.swift activates the plugins at start-up, before the connect binds the remote workspace.
        let remote = try RemoteWindowRig()
        defer { remote.ssh.shutdown() }
        remote.center.remote = remote.remote
        let local = Rig()
        let probes = ProbeCount()
        let c = Self.coordinator(local.workspace, registry: remote.center.registry, themes: nil, probes: probes)
        remote.center.plugins = c
        _ = try Self.writeInterpreterPlugin(in: PluginPaths(appSupport: local.workspace.appSupport).plugins)
        await c.activate()
        #expect(probes.isEmpty)
        #expect(c.scannedWithoutInterpreters)
        // A local project bound later in that process scans again, with interpreters looked up as a local window does.
        let adoptions = c.catalogAdoptions
        c.bind(local.workspace)
        try await Self.waitForAdoption(c, after: adoptions)
        #expect(probes.count == 1)
        #expect(!c.scannedWithoutInterpreters)
        Self.expectBadManifest(c)
        await c.shutdown()
    }

    /// A process that started as a remote window (its connect failed, say) and then opens a local recent: that project's
    /// `onStartup` plugins start once the resolved catalog lands.
    @Test func localProjectAfterARemoteStartRunsItsStartupPlugins() async throws {
        let remote = try RemoteWindowRig()
        defer { remote.ssh.shutdown() }
        remote.center.remote = remote.remote
        let local = Rig()
        let probes = ProbeCount()
        let c = Self.coordinator(local.workspace, registry: remote.center.registry, themes: nil, probes: probes,
                                 dirs: [fakePluginDirectory, "/usr/bin", "/bin"])
        remote.center.plugins = c
        let id = "dev.test.startup-after-remote"
        let folder = try writeFakePlugin(id: id, in: PluginPaths(appSupport: local.workspace.appSupport).plugins, activation: ["onStartup"])
        var settings = local.workspace.settings
        settings.plugins[id] = PluginSetting(source: .folder(path: folder.path))
        settings.plugins[id]?.version = "1.0.0"
        settings.plugins[id]?.enabled = true
        try local.workspace.updateSettings(settings)
        // The remote start: an unresolved scan, and the start-up note (as a remote window that opened would send it).
        await c.activate()
        c.noteStartupComplete()
        #expect(probes.isEmpty && c.scannedWithoutInterpreters && !c.hasHost)
        // `openPicked`: bind the local project, restore, note start-up; the rescan lands after.
        let adoptions = c.catalogAdoptions
        c.bind(local.workspace)
        await local.workspace.restore()
        c.noteStartupComplete()
        try await Self.waitForAdoption(c, after: adoptions)
        let log = folder.appendingPathComponent("log.jsonl")
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: log.path) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(FileManager.default.fileExists(atPath: log.path), "the onStartup plugin started")
        // As a local window: one lookup for the scan, one for the plugin host's environment.
        #expect(probes.count == 2)
        #expect(c.hasHost)
        await c.shutdown()
    }

    @Test func localWindowKeepsTheLookupAndItsTiming() async throws {
        let rig = Rig()
        let probes = ProbeCount()
        let c = Self.coordinator(rig.workspace, registry: CommandRegistry(workspace: { rig.workspace }), themes: nil, probes: probes)
        _ = try Self.writeInterpreterPlugin(in: PluginPaths(appSupport: rig.workspace.appSupport).plugins)
        c.bind(rig.workspace)
        #expect(probes.isEmpty, "binding asks nothing")
        await c.activate()
        // Once, inside the start-up scan, and the interpreter is checked as before: not on PATH, so the manifest fails.
        #expect(probes.count == 1)
        #expect(!c.scannedWithoutInterpreters)
        Self.expectBadManifest(c)
        #expect(probes.count == 1)
        await c.shutdown()
    }
}

/// How often a closure ran, from any thread.
final class ProbeCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }
    var isEmpty: Bool { lock.withLock { n < 1 } }
    func bump() { lock.withLock { n += 1 } }
}

/// Fixtures of the end-to-end tests.
enum RemoteE2EFixtures {
    /// A git repository with a committed tree: a.swift (from the rig), src/b.swift, c.swift, d.swift and e.swift.
    static func makeRepository(_ dir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("src"), withIntermediateDirectories: true)
        let files = ["a.swift": "let a = 1\n", "src/b.swift": "let b = 1\n", "c.swift": "one\ntwo\nthree\nfour\nfive\n",
                     "d.swift": "alpha\nbeta\n", "e.swift": "let needle = 1\n"]
        for (name, body) in files { try body.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        try git(dir, "init", "-q", "-b", "main")
        // The server's git commits as someone, with no signing, from the repository's own config.
        try git(dir, "config", "user.name", "t")
        try git(dir, "config", "user.email", "t@t")
        try git(dir, "config", "commit.gpgsign", "false")
        try git(dir, "add", "-A")
        try git(dir, "commit", "-qm", "init")
    }

    /// Fires every timer on `clock` until the workspace has no background work left (the watcher's debounces and the
    /// autosave wait on that clock, so `settle` alone would wait for ever), then settles.
    @MainActor static func drain(_ ws: Workspace, _ clock: ManualClock) async {
        for _ in 0..<200 where ws.backgroundCount > 0 {
            clock.advance(by: 1)
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(ws.backgroundCount == 0, "background work left after draining")
        await ws.settle()
    }

    static func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "<missing>" }

    /// What "nothing was written on the server" watches: the project, the user's home, and the daemon's own store (the project store
    /// lives under `hello.storeRoot`, which is not under the user's home).
    @MainActor static func serverRoots(_ project: URL, rig: RemoteWindowRig, home: URL) -> [URL] {
        var roots = [project, home]
        if let store = rig.connection.host?.currentHello.storeRoot { roots.append(URL(fileURLWithPath: store, isDirectory: true)) }
        return roots
    }

    /// Every regular file under `roots` (symbolic links not followed), with its bytes and modification time.
    static func files(under roots: [URL]) -> [String: String] {
        var out: [String: String] = [:]
        for root in roots {
            guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey])
            else { continue }
            while let url = e.nextObject() as? URL {
                guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]), v.isRegularFile == true
                else { continue }
                let bytes = (try? Data(contentsOf: url)) ?? Data()
                out[url.path] = "\(v.contentModificationDate?.timeIntervalSince1970 ?? 0) \(bytes.count) \(bytes.hashValue)"
            }
        }
        return out
    }
}
