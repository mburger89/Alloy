@testable import AlloyCore
@testable import AlloyKit
@testable import AlloyRemote
import AlloyPlugins
import AlloyTerminal
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITerminal
import MetalUITesting
import Testing

/// What a remote window turns on and off by what its daemon can do: terminals (the "pty" feature), agents (the "agents" feature),
/// and the tools (language servers and plugin processes), which stay off in every remote window. Also File > Stop Server Sessions,
/// the count in Stop Server's confirmation and a terminal that takes no keys while the link is down. The real daemon through the
/// fake ssh.
@MainActor
@Suite(.serialized) struct RemoteGatingTests {
    /// Waits until the daemon counts at least `n` running sessions.
    private func waitForSessions(_ host: RemoteHost, atLeast n: Int = 1) async -> Bool {
        for _ in 0..<400 {
            if ((try? await host.sessionCount()) ?? 0) >= n { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    @Test func gatesFollowDaemonFeatures() async throws {
        // A daemon with ptys but no agents (no GUI session on the server): terminals on, agents off, tools off.
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        #expect(rig.workspace.remoteTerminalsOff == false)
        #expect(rig.workspace.remoteAgentsOff == true)
        #expect(rig.workspace.remoteToolsOff == true)
        #expect(rig.center.registry.command(id: "session.new")?.isEnabled() == false)
        #expect(!rig.exists("terminal-remote-off"))
        rig.workspace.setMode(.code)
        rig.tick()
        rig.workspace.toggleTerminal()
        rig.tick()
        #expect(!rig.exists("terminal-remote-off"))
        // A daemon that does not list "pty": terminals off.
        rig.workspace.remoteTerminalsAvailable = false
        #expect(rig.workspace.remoteTerminalsOff == true)
        #expect(rig.workspace.remoteAgentsOff == true)
        await rig.close()

        // Agents on as well.
        let both = try RemoteWindowRig(agents: true)
        defer { both.ssh.shutdown() }
        try await both.open(liveTerminal: true)
        #expect(both.workspace.remoteTerminalsOff == false)
        #expect(both.workspace.remoteAgentsOff == false)
        #expect(both.workspace.remoteToolsOff == true)
        #expect(both.center.registry.command(id: "session.new")?.isEnabled() == true)
        await both.close()

        // A local window has nothing off but nothing remote either.
        let local = Workspace(projectRoot: URL(fileURLWithPath: NSTemporaryDirectory()), appSupport: TempFiles.directory("u1-local"),
                              settings: AlloySettings())
        #expect(local.remoteTerminalsOff == false)
        #expect(local.remoteAgentsOff == false)
        #expect(local.remoteToolsOff == false)
    }

    /// U7: a daemon that gains agents after the window opened (the server was stopped and came back as a login job) says so on the
    /// banner, once dismissible; the window itself is wired at open and needs a reopen.
    @Test func aDaemonThatGainsAgentsAfterTheOpenSaysToReopen() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        #expect(rig.remote.banner == nil, "nothing changed yet")
        await rig.remote.stopServer()
        await rig.until("stopped") { rig.connection.state == .stopped(serverStopped: true) }
        rig.ssh.set("XPC_SERVICE_NAME", "dev.alloy.host")
        rig.remote.perform(.reconnect)
        await rig.until("online again") { rig.workspace.remoteAvailability == .online && rig.connection.state == .connected }
        let banner = try #require(rig.remote.banner)
        #expect(banner.text == "The server now supports agents. Reopen this window to use them.")
        #expect(banner.action == .dismiss)
        rig.remote.perform(.dismiss)
        #expect(rig.remote.banner == nil, "dismissed")
        await rig.close()
    }

    @Test func agentsLoginNoticeShowsHostAlias() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)  // the real, host-routed store: terminals are on
        let notice = "Log in at \(rig.alias) once to enable agents."
        #expect(RemoteGating.agentsLoginNotice(host: rig.alias) == notice)
        #expect(rig.label("sidebar-remote-agents-off") == notice)
        // Terminals stay on: the terminal panel does not refuse.
        #expect(rig.workspace.remoteTerminalsOff == false)
        await rig.close()
    }

    @Test func stopServerSessionsConfirmsWithCount() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        rig.workspace.setMode(.code)
        rig.tick()
        rig.workspace.toggleTerminal()
        rig.tick()
        let host = try #require(rig.connection.host)
        #expect(await waitForSessions(host), "a shell runs on the server")
        let n = try await host.sessionCount()
        let command = try #require(rig.center.registry.command(id: "remote.stopSessions"))
        #expect(command.descriptor.title == "Stop Server Sessions\u{2026}")
        try rig.window.testApp.performMenuBarItem(accessibilityIdentifier: "file-stop-server-sessions")
        await rig.until("asked") { rig.window.presentedAlert != nil }
        let alert = try #require(rig.window.presentedAlert)
        #expect(alert.title == "Stop \(n) \(n == 1 ? "session" : "sessions") running on \(rig.alias)?")
        #expect(alert.message == "Their processes end and unsaved terminal work is lost.")
        // Asking changes nothing.
        #expect(try await host.sessionCount() == n)
        // Cancel leaves everything running.
        try rig.window.respondToAlert(button: "Cancel")
        rig.tick()
        // A mis-wired Cancel would stop them a moment later: watch for a while.
        for _ in 0..<20 {
            #expect(try await host.sessionCount() == n, "Cancel stops nothing")
            try await Task.sleep(for: .milliseconds(25))
        }
        // Stop ends them.
        try rig.window.testApp.performMenuBarItem(accessibilityIdentifier: "file-stop-server-sessions")
        await rig.until("asked again") { rig.window.presentedAlert != nil }
        try rig.window.respondToAlert(button: "Stop Sessions")
        var left = n
        for _ in 0..<200 where left > 0 { left = (try? await host.sessionCount()) ?? n; try? await Task.sleep(for: .milliseconds(25)) }
        #expect(left == 0)
        // The server itself keeps running: the link is still up.
        #expect(rig.connection.state == .connected)
        await rig.close()
    }

    @Test func stopServerMentionsRunningSessions() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        let host = try #require(rig.connection.host)
        // Nothing running: the confirmation is the plain one.
        try rig.window.testApp.performMenuBarItem(accessibilityIdentifier: "file-stop-server")
        await rig.until("asked") { rig.window.presentedAlert != nil }
        var alert = try #require(rig.window.presentedAlert)
        #expect(alert.message == "Every Alloy window on \(rig.alias) goes offline. The server starts again the next time you connect.")
        try rig.window.respondToAlert(button: "Cancel")
        rig.tick()
        // With a shell running, it says how many.
        rig.workspace.setMode(.code)
        rig.tick()
        rig.workspace.toggleTerminal()
        rig.tick()
        #expect(await waitForSessions(host), "a shell runs on the server")
        let n = try await host.sessionCount()
        try rig.window.testApp.performMenuBarItem(accessibilityIdentifier: "file-stop-server")
        await rig.until("asked") { rig.window.presentedAlert != nil }
        alert = try #require(rig.window.presentedAlert)
        #expect(alert.message?.hasPrefix("\(n) \(n == 1 ? "session is" : "sessions are") running on \(rig.alias). Their processes end and unsaved terminal work is lost.") == true)
        #expect(alert.message?.contains("Every Alloy window on \(rig.alias) goes offline.") == true)
        try rig.window.respondToAlert(button: "Cancel")
        await rig.close()
    }

    @Test func disconnectedTerminalIgnoresKeys() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        rig.workspace.setMode(.code)
        rig.tick()
        rig.workspace.toggleTerminal()
        rig.tick()
        let store = try #require(rig.workspace.terminalHooksOwner as? TerminalPanelStore)
        let pane = try #require(rig.workspace.terminalLayout.active?.focusedPane)
        let manager = try #require(store.manager)
        await rig.until("session") { manager.session(for: pane) != nil }
        var wrote: [[UInt8]] = []
        store.inputObserver = { wrote.append($0) }
        store.sendInput(pane, Array("a".utf8))
        #expect(wrote == [Array("a".utf8)])
        try rig.killLink()
        await rig.until("offline") { rig.workspace.remoteReadOnlyReason != nil }
        store.sendInput(pane, Array("b".utf8))
        store.sendInput(pane, Array("c".utf8))
        #expect(wrote == [Array("a".utf8)], "keys are dropped while the link is down")
        // The banner is the explanation.
        #expect(rig.exists("remote-banner"))
        await rig.close()
    }

    @Test func lspAndPluginsStayOffRemote() async throws {
        // Even with every feature the daemon has, the tools stay off.
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        #expect(rig.workspace.remoteToolsOff)
        #expect(throws: RemoteFeatureRefused.languageServers) { try LSPCoordinator.installLive(on: rig.workspace, loginPATH: { nil }) }
        #expect(rig.workspace.languageServices == nil)
        #expect(PluginCoordinator.launchRefusal(for: rig.workspace) == RemoteFeatureRefused.pluginProcesses.errorDescription)
        await rig.workspace.open("a.swift")
        rig.tick()
        #expect(rig.label("file-panel-lsp-remote-off") == "Language servers: \(RemoteGating.laterUpdate)")
        await rig.close()
    }

    // MARK: Fix round 1

    /// A daemon whose features a test names (`ALLOY_HOST_TEST_FEATURES`, debug daemons with test hooks only). The caller shuts the rig's daemon down.
    private func rigWithFeatures(_ features: String, agents: Bool = false) throws -> RemoteWindowRig {
        let rig = try RemoteWindowRig(agents: agents)
        rig.ssh.set("ALLOY_HOST_TEST_HOOKS", "1")
        rig.ssh.set("ALLOY_HOST_TEST_FEATURES", features)
        return rig
    }

    @Test func countFailureShowsTheBannerAndRetryAsksAgain() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        struct Down: Error {}
        rig.remote.sessionCountOverride = { _ in throw Down() }
        try rig.window.testApp.performMenuBarItem(accessibilityIdentifier: "file-stop-server-sessions")
        await rig.until("the failure shows") { rig.exists("remote-banner") }
        #expect(rig.label("remote-banner-text") == "Couldn't reach \(rig.alias); couldn't check which sessions are running")
        #expect(rig.label("remote-banner-action") == "Retry")
        #expect(rig.window.presentedAlert == nil)
        // Retry counts again: this time there are two, so it asks.
        rig.remote.sessionCountOverride = { _ in 2 }
        try rig.click("remote-banner-action")
        await rig.until("asked") { rig.window.presentedAlert != nil }
        #expect(rig.window.presentedAlert?.title == "Stop 2 sessions running on \(rig.alias)?")
        #expect(!rig.exists("remote-banner"))
        try rig.window.respondToAlert(button: "Cancel")
        await rig.close()
    }

    @Test func stopFailureShowsTheBannerAndRetryStops() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        struct Down: Error {}
        var stops = 0
        rig.remote.sessionCountOverride = { _ in 3 }
        rig.remote.stopSessionsOverride = { _ in stops += 1; throw Down() }
        try rig.window.testApp.performMenuBarItem(accessibilityIdentifier: "file-stop-server-sessions")
        await rig.until("asked") { rig.window.presentedAlert != nil }
        try rig.window.respondToAlert(button: "Stop Sessions")
        await rig.until("the failure shows") { rig.exists("remote-banner") }
        #expect(stops == 1)
        #expect(rig.label("remote-banner-text") == "Couldn't reach \(rig.alias); the sessions weren't stopped")
        #expect(rig.label("remote-banner-action") == "Retry")
        // Retry stops again, without asking again.
        rig.remote.stopSessionsOverride = { _ in stops += 1; return 3 }
        try rig.click("remote-banner-action")
        await rig.until("stopped") { stops == 2 && !rig.exists("remote-banner") }
        #expect(rig.window.presentedAlert == nil)
        await rig.close()
    }

    @Test func noSessionsShowsAnAlert() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        try rig.window.testApp.performMenuBarItem(accessibilityIdentifier: "file-stop-server-sessions")
        await rig.until("told") { rig.window.presentedAlert != nil }
        let alert = try #require(rig.window.presentedAlert)
        #expect(alert.title == "No sessions are running on \(rig.alias).")
        #expect(alert.buttons.map(\.title) == ["OK"])
        try rig.window.respondToAlert(button: "OK")
        rig.tick()
        #expect(rig.window.presentedAlert == nil)
        await rig.close()
    }

    @Test func agentsNoticeDependsOnWhyTheyAreOff() async throws {
        // No login session on the server (agentsAvailable false): the login notice, on the sidebar line and both tooltips.
        let login = try RemoteWindowRig()
        defer { login.ssh.shutdown() }
        try await login.open()
        let notice = "Log in at \(login.alias) once to enable agents."
        #expect(login.label("sidebar-remote-agents-off") == notice)
        #expect(try login.window.element(identifier: "new-session").hint == notice)
        #expect(try login.window.element(identifier: "title-new-session").hint == notice)
        await login.close()

        // A daemon that has a login session but no "agents" feature (an older daemon): the later-update line.
        let older = try rigWithFeatures("pty", agents: true)
        defer { older.ssh.shutdown() }
        try await older.open()
        #expect(older.connection.host?.hostAgentsAvailable == true)
        #expect(older.workspace.remoteAgentsOff)
        #expect(older.label("sidebar-remote-agents-off") == RemoteGating.laterUpdate)
        #expect(try older.window.element(identifier: "new-session").hint == RemoteGating.laterUpdate)
        #expect(try older.window.element(identifier: "title-new-session").hint == RemoteGating.laterUpdate)
        await older.close()
    }

    @Test func panelAndFlagAgreeOnTerminals() async throws {
        // A daemon without ptys: the flag and the panel both say off, and nothing spawns.
        let rig = try rigWithFeatures("")
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        #expect(rig.workspace.remoteTerminalsOff)
        rig.workspace.setMode(.code)
        rig.tick()
        rig.workspace.toggleTerminal()
        rig.tick()
        #expect(rig.label("terminal-remote-off") == "Terminals: \(RemoteGating.laterUpdate)")
        let store = try #require(rig.workspace.terminalHooksOwner as? TerminalPanelStore)
        #expect(store.refusal != nil && store.manager == nil)
        // The refusal follows the flag live.
        rig.workspace.remoteTerminalsAvailable = true
        #expect(store.refusal == RemoteGating.laterUpdate, "the spawner still lists no pty")
        await rig.close()

        // A window whose spawner is not host-routed is off even though the daemon has ptys: the flag says so as the panel does (U1).
        let unrouted = try RemoteWindowRig()
        defer { unrouted.ssh.shutdown() }
        try await unrouted.open()
        #expect(unrouted.workspace.remoteTerminalsOff)
        #expect(unrouted.label("terminal-remote-off") == nil)
        unrouted.workspace.setMode(.code)
        unrouted.tick()
        unrouted.workspace.toggleTerminal()
        unrouted.tick()
        #expect(unrouted.label("terminal-remote-off") == "Terminals: \(RemoteGating.laterUpdate)")
        await unrouted.close()
    }

    @Test func taskCommandsFollowPty() async throws {
        for (features, expected) in [("pty", true), ("", false)] {
            let rig = try rigWithFeatures(features)
            defer { rig.ssh.shutdown() }
            try await rig.open(liveTerminal: true)
            let workspace = try #require(rig.workspace)
            #expect(workspace.remoteTerminalsOff == !expected)
            let themes = ThemeController(workspace: workspace, host: PluginRig.Host(), watcher: nil)
            themes.stop()
            let coordinator = PluginCoordinator(paths: PluginPaths(appSupport: workspace.appSupport),
                                                registry: CommandRegistry(workspace: { workspace }), themes: themes, pathDirs: { [] },
                                                clock: SystemAutosaveClock(), probe: LiveProcessProbe(), limits: PluginLimits(),
                                                scriptedPluginsSupported: true, secrets: InMemorySecretStore(),
                                                home: NSHomeDirectory(), sandbox: PassthroughSandbox.override)
            coordinator.bind(workspace)
            let items = coordinator.taskItems(plugin: "dev.example.todo", tasks: [PluginTaskSpec(id: "t", title: "Test", command: "echo")],
                                              category: .file)
            #expect(items.count == 1)
            #expect(items.first?.isEnabled() == expected, "features \"\(features)\"")
            let notes = coordinator.commandNotes["dev.example.todo"] ?? []
            #expect(notes.contains { $0.hasPrefix("Task commands need a terminal, and this server has none yet: \(RemoteGating.laterUpdate)") } == !expected)
            await coordinator.shutdown()
            await rig.close()
        }
    }
}
