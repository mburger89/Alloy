@testable import AlloyCore
@testable import AlloyKit
import AlloyPlugins
@testable import AlloyRemote
import AlloyTerminal
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITerminal
import MetalUITesting
import OSLog
import Testing

/// A fake `ssh` (`AlloyRemoteTests/Support/fake-ssh`) that runs the remote command on this Mac with `HOME` in a temp folder,
/// to an `alloy-host` daemon with its own temp home and launchd off: the C1/C3 tests' `SSHFixture`, for windows. The
/// settings reach the ssh children through `environment` (the test process's own environment never changes). `shutdown`
/// stops the daemon this fixture started and nothing else.
final class FakeSSHHost: @unchecked Sendable {
    let daemonHome = TempDir("u2-ahost")
    private let agents = TempDir("u2-ahost-agents")
    /// The server user's home as the daemon sees it (`$HOME` of its shells).
    let fakeHome = TempDir("u2-fakessh-home")
    private let scripts = TempDir("u2-fakessh-bin")
    private let lock = NSLock()
    private var overrides: [String: String?] = [:]

    var environment: [String: String?] { lock.withLock { overrides } }

    /// `agents`: the daemon runs as a launchd job would (the daemon says so from `XPC_SERVICE_NAME`), so its hello offers "agents".
    init(agents agentsOn: Bool = false) throws {
        signal(SIGPIPE, SIG_IGN)
        let fm = FileManager.default
        try fm.createDirectory(at: fakeHome.file(".alloy"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: fakeHome.file(".alloy/host"), withDestinationURL: daemonHome.url)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("AlloyRemoteTests/Support/fake-ssh")
        let script = scripts.file("fake-ssh")
        try fm.copyItem(at: source, to: script)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        set("ALLOY_SSH", script.path)
        set("FAKE_SSH_HOME", fakeHome.url.path)
        set("FAKE_SSH_PIDFILE", scripts.file("ssh.pid").path)
        set("ALLOY_HOST_HOME", daemonHome.url.path)
        set("ALLOY_HOST_LAUNCHD", "0")
        set("ALLOY_LAUNCH_AGENTS_DIR", agents.url.path)
        set("ALLOY_HOST_APP_VERSION", nil)
        set("ALLOY_LAUNCHCTL", nil)
        if agentsOn { set("XPC_SERVICE_NAME", "dev.alloy.host") }
    }

    /// A test that threw before its own shutdown still stops the daemon (and its shells and fake agents) it started.
    deinit { shutdown() }

    func set(_ key: String, _ value: String?) { lock.withLock { overrides[key] = .some(value) } }

    /// The `alloy-host` built beside the tests, or `ALLOY_TEST_HOST_BINARY` (a perf run measuring a release build).
    static var binary: URL {
        if let path = ProcessInfo.processInfo.environment["ALLOY_TEST_HOST_BINARY"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let beside = Bundle.allBundles.first { $0.bundleURL.pathExtension == "xctest" }
            .map { $0.bundleURL.deletingLastPathComponent().appendingPathComponent("alloy-host") }
        if let beside, FileManager.default.isExecutableFile(atPath: beside.path) { return beside }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/alloy-host")
    }

    /// The fake ssh started last (the bridge of the link opened last).
    var lastSSHPID: pid_t? {
        (try? String(contentsOf: scripts.file("ssh.pid"), encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    var daemonPID: pid_t? {
        (try? String(contentsOf: HostPaths.pidFile(home: daemonHome.url), encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Installs if needed and opens a link as another Mac would.
    func open(_ target: SSHTarget, name: String) async throws -> SSHLink {
        let env = environment
        let remote = try await HostInstaller.ensureInstalled(target, localBinary: Self.binary, environment: env, commandTimeout: .seconds(30))
        return try await SSHLink.open(target, remoteBinary: remote, clientID: UUID(), clientName: name, environment: env)
    }

    /// Stops this fixture's daemon (`alloy-host stop`), then kills its recorded pid if it is still alive.
    func shutdown() {
        let pid = daemonPID
        let p = Process()
        p.executableURL = Self.binary
        p.arguments = ["stop"]
        var env = ProcessInfo.processInfo.environment
        for (key, value) in environment { env[key] = value ?? nil }
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        if (try? p.run()) != nil, exited.wait(timeout: .now() + 10) == .timedOut { p.terminate() }
        if let pid {
            for _ in 0..<60 where kill(pid, 0) == 0 { usleep(50_000) }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
    }
}

/// A clock the test advances by hand (the connection's backoff waits on it).
final class StepClock: AutosaveClock, @unchecked Sendable {
    private struct Sleeper { let id: Int; let deadline: Double; let continuation: CheckedContinuation<Void, Error> }
    private let lock = NSLock()
    private var time = 1000.0
    private var sleepers: [Sleeper] = []
    private var nextID = 0

    var now: Double { lock.withLock { time } }
    var sleeping: Int { lock.withLock { sleepers.count } }

    func sleep(until deadline: Double) async throws {
        let id = lock.withLock { () -> Int in nextID += 1; return nextID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let ready = lock.withLock { () -> Bool in
                    if deadline <= time { return true }
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            let gone = lock.withLock { () -> Sleeper? in
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return sleepers.remove(at: index)
            }
            gone?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by seconds: Double) {
        let due = lock.withLock { () -> [Sleeper] in
            time += seconds
            let due = sleepers.filter { $0.deadline <= time }
            sleepers.removeAll { $0.deadline <= time }
            return due
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

/// Network events that never come.
struct QuietNetwork: NetworkEvents {
    func events() -> AsyncStream<Void> { AsyncStream { _ in } }
}

/// A spawner that is not host-routed, as `LivePtySpawner` is not, but that records requests instead of spawning anything.
final class UnroutedSpawner: PtySpawner, @unchecked Sendable {
    let inner = ScriptedPtySpawner()
    func spawn(_ request: PtySpawnRequest) throws(PseudoTerminalError) -> any PtyHandle { try inner.spawn(request) }
}

@MainActor
final class RemoteWindowRig {
    let ssh: FakeSSHHost
    let clock = StepClock()
    let support = TempDir("u2-support")
    /// The project on the "server" (this Mac, through the fake ssh).
    let project = TempDir("u2-project", resolveSymlinks: true)
    /// Unique per rig: `HostInstaller` shares an install among callers of one alias.
    let alias = "fake-\(UUID().uuidString.prefix(8))"
    private(set) var connection: RemoteConnection
    private(set) var remote: RemoteWindow
    let launcher = LauncherModel()
    private(set) var center: CommandCenter
    let spawner = UnroutedSpawner()
    /// Agent sessions run on scripted transports (no process), so a test can show the composer.
    let transports = ScriptedTransports()
    private var openWorkspace: Workspace?
    private var openWindow: TestWindow?
    /// The open window's workspace and window; reading them before `open` (or after `close`) is a test bug.
    var workspace: Workspace {
        guard let openWorkspace else { preconditionFailure("no workspace: the rig's window is not open") }
        return openWorkspace
    }
    var window: TestWindow {
        guard let openWindow else { preconditionFailure("no window: the rig's window is not open") }
        return openWindow
    }
    /// Agent windows (`init(agents: true)`): sessions start in the daemon, through the real remote transports.
    let agents: Bool
    /// The server's scratch for the fake agents' files (their dump, log and gates); a temp folder.
    let agentScratch = TempDir("u2-agent-scratch", resolveSymlinks: true)
    /// Agent definitions of the windows' workspaces, and the secret store they were given.
    var agentDefinitions: [AgentDefinition] = []
    var secrets: any AgentSecretStore = InMemorySecretStore()
    private(set) var claude: URL?

    var root: URL { URL.hostPath(project.url.path, isDirectory: true) }

    init(agents: Bool = false) throws {
        self.agents = agents
        ssh = try FakeSSHHost(agents: agents)
        let alias = self.alias
        (connection, remote) = try Self.makeWindow(ssh: ssh, alias: alias, clock: clock, path: project.url.path)
        center = CommandCenter(launcher: launcher)
        try "let a = 1\n".write(to: project.file("a.swift"), atomically: true, encoding: .utf8)
        if agents {
            // The fake `claude`, on "the server" (this Mac); the daemon runs it, steered by what the daemon's environment says.
            let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("AlloyRemoteTests/Support/fake-claude")
            let copy = agentScratch.file("claude")
            try FileManager.default.copyItem(at: source, to: copy)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
            claude = copy
        }
    }

    /// What the fake `claude` does (see its header), set before the daemon starts (the first `open`).
    func fakeClaude(_ env: [String: String]) {
        for (key, value) in env { ssh.set(key, value) }
    }

    private static func makeWindow(ssh: FakeSSHHost, alias: String, clock: StepClock, path: String,
                                   name: String = "This Mac") throws -> (RemoteConnection, RemoteWindow) {
        let connection = RemoteConnection(target: try SSHTarget(alias), localBinary: FakeSSHHost.binary, clientID: UUID(), clientName: name,
                                          clock: clock, network: QuietNetwork(), environment: { ssh.environment },
                                          commandTimeout: .seconds(30), probeTimeout: .milliseconds(500))
        return (connection, RemoteWindow(target: RemoteTarget(alias: alias, path: path), connection: connection))
    }

    /// Closes the window as quitting does (the workspace's stop hooks, then the connection) and leaves the server running, with
    /// whatever it was running (the daemon and its shells).
    func closeWindow() async {
        if let workspace = openWorkspace { await workspace.stopAll() }
        await remote.close()
        openWindow = nil
    }

    /// A new window on the same server, project and app support, as launching Alloy again would open it.
    func reopen(make: ((RemoteHost) -> Workspace)? = nil, liveTerminal: Bool = true, storeFirst: Bool = false,
                importGate: (@MainActor () async -> Void)? = nil, configure: ((RemoteWindow) -> Void)? = nil) async throws {
        (connection, remote) = try Self.makeWindow(ssh: ssh, alias: alias, clock: clock, path: project.url.path)
        remote.importGate = importGate
        configure?(remote)
        center = CommandCenter(launcher: launcher)
        try await open(make: make, liveTerminal: liveTerminal, storeFirst: storeFirst)
    }

    /// The workspace `main.swift` builds over the connection's host (agents on scripted transports here).
    func makeWorkspace(_ host: RemoteHost) -> Workspace {
        if agents { return makeAgentWorkspace(host, support: support.url) }
        let bag = transports
        return Workspace(projectRoot: root, appSupport: support.url, settings: AlloySettings(), host: host,
                         makeTransport: { _ in bag.make() })
    }

    /// The workspace `main.swift` builds for a remote window with agents: the real remote transports, the fake `claude` and the
    /// rig's agent definitions and secret store.
    func makeAgentWorkspace(_ host: RemoteHost, support: URL) -> Workspace {
        let root = root, claude = claude, definitions = agentDefinitions
        return Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(), host: host,
                         locate: { _ in claude ?? URL(fileURLWithPath: "/nonexistent/claude") },
                         makeTransport: RemoteSessionTransport.claudeFactory(host: host, root: root),
                         makeACPTransport: RemoteSessionTransport.acpFactory(host: host, root: root),
                         agentDefinitions: { definitions }, agentSecrets: secrets, loginPATH: { nil })
    }

    /// Another Mac's window on the same project (it takes the project over): its own app support, connection and workspace, built as
    /// `makeAgentWorkspace` does, opened and restored. Close it with `closeOther`.
    func openOtherMac() async throws -> (window: RemoteWindow, workspace: Workspace, support: TempDir) {
        let other = try Self.makeWindow(ssh: ssh, alias: alias, clock: clock, path: project.url.path, name: "Other Mac")
        let support = TempDir("u2-other-support")
        let outcome = await other.1.open { host in self.makeAgentWorkspace(host, support: support.url) }
        guard case .opened(let ws) = outcome else { Issue.record("the other Mac did not open: \(outcome)"); throw CancellationError() }
        await ws.restore()
        return (other.1, ws, support)
    }

    func closeOther(_ other: (window: RemoteWindow, workspace: Workspace, support: TempDir)) async {
        await other.workspace.stopAll()
        await other.window.close()
    }

    /// Opens the window: connect, workspace, attach, restore, then the window. `make` builds the workspace instead of
    /// `makeWorkspace`. The terminal store is, by default, one with the unrouted `spawner`; `liveTerminal` leaves it to the window
    /// (`TerminalPanelStore.forWindow`, as production does); `storeFirst` also builds it BEFORE `restore()`, in `main.swift`'s order
    /// (adopt, then restore), so the store learns of the restore through `onUIStateRestored`; `windowless` builds neither a store
    /// nor a window (a test makes its own store on the restored workspace).
    func open(make: ((RemoteHost) -> Workspace)? = nil, liveTerminal: Bool = false, storeFirst: Bool = false,
              windowless: Bool = false, terminalSpawner: (any PtySpawner)? = nil) async throws {
        let outcome = await remote.open { host in make?(host) ?? self.makeWorkspace(host) }
        guard case .opened(let ws) = outcome else { Issue.record("not opened: \(outcome)"); throw CancellationError() }
        openWorkspace = ws
        center.remote = remote
        BuiltinCommands.register(into: center, launcher: launcher, settings: { nil }, themes: { nil }, connect: { nil })
        center.bind(ws)
        launcher.adopt(ws)
        let early = storeFirst ? TerminalPanelStore.forWindow(workspace: ws) : nil
        await ws.restore()
        if windowless { return }
        let store = early ?? (liveTerminal ? nil : TerminalPanelStore(workspace: ws, spawner: terminalSpawner ?? spawner))
        let center = center
        openWindow = try TestWindow(size: Size(width: Pixels(1200), height: Pixels(800))) {
            rootView(workspace: ws, themes: nil, center: center, terminal: store)
        }
        window.installAlloyMenu(model: launcher, center: center)
        installWindowShutdown(on: window.window, model: launcher)
        tick()
    }

    func tick(_ n: Int = 3) { for _ in 0..<n { openWindow?.tick() } }

    func until(_ what: String, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 {
            if condition() { tick(); return }
            tick(1)
            try? await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("timed out waiting for \(what)")
    }

    func exists(_ id: String) -> Bool { (try? window.element(identifier: id)) != nil }
    func label(_ id: String) -> String? {
        guard let e = try? window.element(identifier: id) else { return nil }
        return e.label ?? e.value
    }
    func click(_ id: String) throws { try window.click(window.element(identifier: id)); tick() }

    /// SIGKILL to this window's link (the fake ssh it started last; the bridge execs in its place).
    func killLink() throws { kill(try #require(ssh.lastSSHPID), SIGKILL) }

    /// Another Mac opens the project (taking it over). Returns its link; close it when done.
    func otherMacTakesOver() async throws -> SSHLink {
        let target = try SSHTarget(alias)
        let link = try await ssh.open(target, name: "Other Mac")
        _ = try await RemoteHost(target: target, link: link).attach(root: root)
        return link
    }

    func close() async {
        await remote.close()
        if let workspace = openWorkspace { await workspace.stopAll() }
        openWindow = nil
        ssh.shutdown()
    }
}

@MainActor
@Suite(.serialized) struct RemoteWindowTests {
    @Test func remoteWindowShowsHostBadgeAndTitle() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        #expect(rig.exists("title-host"))
        #expect(rig.label("title-host")?.contains(rig.alias) == true)
        #expect(rig.window.title == "\(rig.alias): \(rig.project.url.lastPathComponent)")
        #expect(rig.remote.windowTitle == "\(rig.alias): \(rig.project.url.lastPathComponent)")
        // Connected: no banner, and the project is online.
        #expect(!rig.exists("remote-banner"))
        #expect(rig.workspace.remoteAvailability == .online)
        await rig.close()
    }

    @Test func bannerFollowsConnectionStates() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        // The link drops: reconnecting, with Retry now, and the window is read-only with the same reason.
        try rig.killLink()
        await rig.until("reconnecting") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        #expect(rig.label("remote-banner-text") == "Reconnecting to \(rig.alias)\u{2026}")
        #expect(rig.label("remote-banner-action") == "Retry now")
        #expect(rig.workspace.remoteAvailability == .offline(reason: Workspace.reconnectingReason(to: rig.alias)))
        // A key the server refuses: can't connect, with ConnectFailure's sentence and Retry.
        rig.ssh.set("FAKE_SSH_FAIL", "auth")
        rig.clock.advance(by: 1)
        await rig.until("failed") { if case .failed = rig.connection.state { true } else { false } }
        #expect(rig.label("remote-banner-text") == "Can't connect: \(ConnectFailure.auth.message(alias: rig.alias))")
        #expect(rig.label("remote-banner-action") == "Retry")
        if case .offline(let reason) = rig.workspace.remoteAvailability { #expect(reason.hasPrefix("Can't connect: ")) } else {
            Issue.record("not offline: \(rig.workspace.remoteAvailability)")
        }
        // Retry once the key works: connected, no banner, online.
        rig.ssh.set("FAKE_SSH_FAIL", nil)
        try rig.click("remote-banner-action")
        await rig.until("online") { rig.workspace.remoteAvailability == .online }
        #expect(!rig.exists("remote-banner"))
        await rig.close()
    }

    @Test func retryNowButtonRetries() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        try rig.killLink()
        await rig.until("backing off") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        // The clock never moves: only the button can start the attempt.
        try rig.click("remote-banner-action")
        await rig.until("reconnected") { rig.connection.state == .connected && rig.workspace.remoteAvailability == .online }
        #expect(!rig.exists("remote-banner"))
        await rig.close()
    }

    @Test func takeoverBannerOffersReopen() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        let other = try await rig.otherMacTakesOver()
        await rig.until("taken over") { rig.workspace.remoteAvailability == .takenOver(by: "Other Mac") }
        #expect(rig.label("remote-banner-text") == "This project is open on Other Mac")
        #expect(rig.label("remote-banner-action") == "Reopen here")
        #expect(rig.workspace.remoteReadOnlyReason == "This project is open on Other Mac")
        try rig.click("remote-banner-action")
        await rig.until("reopened") { rig.workspace.remoteAvailability == .online }
        #expect(!rig.exists("remote-banner"))
        await other.close()
        await rig.close()
    }

    /// Review focus: a takeover while the link was down must never let the reconnect call the window online first.
    /// `RemoteHost.replace` records (and publishes) the refused re-attach before the state turns `.connected`.
    @Test func reconnectAfterATakeoverNeverGoesOnlineFirst() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        let otherLink = OtherLinkBox()
        let alias = rig.alias, root = rig.root, ssh = rig.ssh
        // The other Mac opens the project after this Mac's new link is up and before it re-attaches.
        rig.connection.beforeReplace = { _ in
            guard let target = try? SSHTarget(alias), let link = try? await ssh.open(target, name: "Other Mac") else { return }
            otherLink.link = link
            _ = try? await RemoteHost(target: target, link: link).attach(root: root)
        }
        try rig.killLink()
        await rig.until("reconnecting") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        let before = rig.remote.sent.count
        rig.connection.retryNow()
        await rig.until("taken over") { rig.workspace.remoteAvailability == .takenOver(by: "Other Mac") }
        #expect(rig.connection.state == .connected)
        let after = Array(rig.remote.sent[before...])
        #expect(!after.contains(.online), Comment(rawValue: "sent after the drop: \(after)"))
        #expect(after.last == .takenOver(by: "Other Mac"))
        #expect(rig.connection.host?.owns(root: rig.root) == false)
        await otherLink.link?.close()
        await rig.close()
    }

    @Test func stopServerAsksThenStops() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        let daemon = try #require(rig.ssh.daemonPID)
        #expect(rig.center.registry.command(id: "remote.stopServer")?.descriptor.title == "Stop Server")
        try rig.window.testApp.performMenuBarItem(accessibilityIdentifier: "file-stop-server")
        // It counts the server's sessions, then asks first: nothing has stopped yet.
        await rig.until("asked") { rig.window.presentedAlert != nil }
        #expect(rig.window.presentedAlert != nil)
        #expect(rig.connection.state == .connected)
        try rig.window.respondToAlert(button: "Stop Server")
        await rig.until("stopped") { rig.connection.state == .stopped(serverStopped: true) }
        #expect(rig.label("remote-banner-text") == "The server on \(rig.alias) is stopped")
        #expect(rig.label("remote-banner-action") == "Reconnect")
        for _ in 0..<100 where kill(daemon, 0) == 0 { try? await Task.sleep(for: .milliseconds(50)) }
        #expect(kill(daemon, 0) != 0, "the daemon ended")
        // Reconnect starts a fresh daemon: "Connecting", not "Reconnecting", while it does (its ssh held at a gate).
        let gate = rig.support.file("reconnect-gate")
        rig.ssh.set("FAKE_SSH_GATE", gate.path)
        try rig.click("remote-banner-action")
        // The availability follows the state one main-actor hop later (`follow`), so wait for both.
        let connecting = RemoteAvailability.offline(reason: "Connecting to \(rig.alias)\u{2026}")
        await rig.until("connecting again") {
            if case .reconnecting = rig.connection.state { rig.workspace.remoteAvailability == connecting } else { false }
        }
        #expect(rig.workspace.remoteAvailability == connecting)
        #expect(rig.label("remote-banner-text") == "Connecting to \(rig.alias)\u{2026}")
        #expect(!rig.exists("remote-banner-action"))
        FileManager.default.createFile(atPath: gate.path, contents: Data())
        // And the project comes back.
        await rig.until("online again") { rig.workspace.remoteAvailability == .online }
        #expect(!rig.exists("remote-banner"))
        await rig.close()
    }

    @Test func connectedButNotOwnedSaysReconnectingWithRetryNow() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        let host = try #require(rig.connection.host)
        try rig.killLink()
        await rig.until("reconnecting") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        host.failNextReattaches(1)
        rig.connection.retryNow()
        await rig.until("connected") { rig.connection.state == .connected }
        // Linked, but the root's re-attach failed and waits 1 s to retry: read-only, with the banner and Retry now.
        let linked = ContinuousClock.now
        #expect(!host.owns(root: rig.root))
        #expect(rig.workspace.remoteAvailability == .offline(reason: Workspace.reconnectingReason(to: rig.alias)))
        #expect(rig.label("remote-banner-text") == "Reconnecting to \(rig.alias)\u{2026}")
        #expect(rig.label("remote-banner-action") == "Retry now")
        // Retry now runs the re-attach at once, well before its 1 s delay is out.
        try rig.click("remote-banner-action")
        await rig.until("online") { rig.workspace.remoteAvailability == .online }
        #expect(ContinuousClock.now - linked < .milliseconds(900), "Retry now did not wait for the retry delay")
        #expect(!rig.exists("remote-banner"))
        await rig.close()
    }

    @Test func stopServerThatCannotReachTheHostSaysSo() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        try rig.killLink()
        await rig.until("reconnecting") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        rig.ssh.set("FAKE_SSH_FAIL", "unreachable")
        await rig.remote.stopServer()
        rig.tick()
        #expect(rig.label("remote-banner-text") == "Couldn't reach \(rig.alias); the server wasn't stopped")
        #expect(rig.label("remote-banner-action") == "Retry")
        #expect(rig.label("remote-banner-alternate") == "Reconnect")
        // Reconnect instead: the host is back, the window goes online again.
        rig.ssh.set("FAKE_SSH_FAIL", nil)
        try rig.click("remote-banner-alternate")
        await rig.until("online again") { rig.workspace.remoteAvailability == .online }
        #expect(!rig.exists("remote-banner"))
        await rig.close()
    }

    /// A daemon without "agents" (no GUI session on the server) and a terminal spawner that is not host-routed: both stay off, as in
    /// Phase 1, each saying why.
    @Test func offWhenDaemonLacksFeatures() async throws {
        let rig = try RemoteWindowRig()
        rig.ssh.set("ALLOY_HOST_TEST_HOOKS", "1")
        rig.ssh.set("ALLOY_HOST_TEST_FEATURES", "")
        try await rig.open(liveTerminal: true)
        #expect(rig.workspace.remoteTerminalsOff)
        #expect(rig.connection.host?.supportsAgents == false)
        #expect(rig.workspace.remoteAgentsAvailable == false)
        // New Session: the pill and the menu item are off, the sidebar says why, and nothing starts.
        #expect(!(try rig.window.element(identifier: "title-new-session").isEnabled))
        #expect(rig.center.registry.command(id: "session.new")?.isEnabled() == false)
        #expect(rig.label("sidebar-remote-agents-off") == "Log in at \(rig.alias) once to enable agents.")
        rig.workspace.startNewSession()
        rig.tick()
        #expect(rig.workspace.sessions.isEmpty)
        // The terminal panel shows the same line instead of shells.
        rig.workspace.setMode(.code)
        rig.tick()
        rig.workspace.toggleTerminal()
        rig.tick()
        #expect(rig.label("terminal-remote-off") == "Terminals: \(RemoteGating.laterUpdate)")
        #expect(rig.spawner.inner.requests.isEmpty)
        // Language servers: the file's header line says so.
        await rig.workspace.open("a.swift")
        rig.tick()
        #expect(rig.label("file-panel-lsp-remote-off") == "Language servers: \(RemoteGating.laterUpdate)")
        #expect(rig.workspace.languageServices == nil)
        await rig.close()
    }

    /// U1: a remote window whose terminal store has a spawner that is not host-routed is "terminals off" at the workspace too (plugin tasks
    /// read that flag), though the daemon has ptys.
    @Test func anUnroutedSpawnerIsTerminalsOffAtTheWorkspace() async throws {
        let rig = try RemoteWindowRig(agents: true)
        try await rig.open()  // the rig's store takes the unrouted spawner
        #expect(rig.connection.host?.features.contains("pty") == true)
        #expect(rig.workspace.remoteTerminalsAvailable)
        #expect(rig.workspace.remoteTerminalsOff, "the unrouted spawner would run shells on this Mac")
        await rig.close()
    }

    /// The daemon runs agents and has ptys: New Session, its menu item and the "+" are on, the sidebar's "off" line is gone, and the
    /// terminal panel shows shells; language servers stay off (they are not part of this).
    @Test func newSessionAndTerminalAreOnForRemoteWithFeatures() async throws {
        let rig = try RemoteWindowRig(agents: true)
        try await rig.open(liveTerminal: true)
        #expect(rig.connection.host?.supportsAgents == true)
        #expect(rig.workspace.remoteAgentsAvailable)
        #expect(try rig.window.element(identifier: "title-new-session").isEnabled)
        #expect(rig.center.registry.command(id: "session.new")?.isEnabled() == true)
        #expect(!rig.exists("sidebar-remote-agents-off"))
        rig.workspace.startNewSession()
        await rig.until("a session was made") { !rig.workspace.sessions.isEmpty }
        rig.workspace.setMode(.code)
        rig.tick()
        rig.workspace.toggleTerminal()
        rig.tick()
        #expect(!rig.exists("terminal-remote-off"))
        await rig.workspace.open("a.swift")
        rig.tick()
        #expect(rig.label("file-panel-lsp-remote-off") == "Language servers: \(RemoteGating.laterUpdate)")
        await rig.close()
    }

    @Test func composerKeepsTheDraftWhileOffline() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        let model = ComposerModel(workspace: rig.workspace, sessionID: UUID())
        try rig.killLink()
        await rig.until("offline") { rig.workspace.remoteReadOnlyReason != nil }
        model.draft = "hello"
        model.send(priority: nil)
        #expect(model.draft == "hello")
        await rig.close()
    }

    @Test func remoteFactoriesRefuseToSpawn() async throws {
        let (host, v, _) = TranslatingHost.make()
        let ws = Workspace(projectRoot: v, appSupport: TempFiles.directory("u2-refuse"), settings: AlloySettings(), host: host)
        // The terminal: a spawner whose shells run on this Mac gets no manager, so nothing can spawn.
        let spawner = UnroutedSpawner()
        let store = TerminalPanelStore(workspace: ws, spawner: spawner, environment: ["SHELL": "/bin/sh"])
        #expect(store.refusal == TerminalPanelStore.remoteRefusal)
        #expect(store.manager == nil)
        ws.toggleTerminal()
        ws.runTerminalTask?("task", "echo hi")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(spawner.inner.requests.isEmpty)
        // Language servers: the live install refuses and installs nothing.
        #expect(throws: RemoteFeatureRefused.languageServers) { try LSPCoordinator.installLive(on: ws, loginPATH: { nil }) }
        #expect(ws.languageServices == nil)
        // Plugin processes: a real scripted plugin (the fake), configured; the host refuses its start, with the reason as
        // its state, and no process ran (the fake logs every message it gets).
        let reason = try #require(PluginCoordinator.launchRefusal(for: ws))
        #expect(reason == RemoteFeatureRefused.pluginProcesses.errorDescription)
        let paths = PluginPaths(appSupport: TempFiles.directory("u2-plugins"))
        let folder = try writeFakePlugin(id: "dev.test.remote", in: paths.plugins)
        let manifest = try PluginManifestLoader.load(folder: folder, pathDirs: [fakePluginDirectory]).get()
        let pluginHost = PluginHost(paths: paths, baseEnvironment: ["PATH": "\(fakePluginDirectory):/usr/bin:/bin"],
                                    sandbox: PassthroughSandbox.override)
        await pluginHost.configure([PluginRuntimeConfig(manifest: manifest, folder: folder, grants: [], values: [:])])
        await pluginHost.refuseLaunches(reason)
        #expect(await pluginHost.activate("dev.test.remote", .command) == false)
        #expect(await pluginHost.state(of: "dev.test.remote") == .failedToStart(reason))
        #expect(await pluginHost.runningCount == 0)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("log.jsonl").path), "no process started")
        // Without the refusal the same plugin starts: the test above is not passing for want of a working plugin.
        await pluginHost.refuseLaunches(nil)
        #expect(await pluginHost.activate("dev.test.remote", .command))
        await pluginHost.shutdown()
        // A local project is never refused.
        let local = Workspace(projectRoot: TempFiles.directory("u2-local"), appSupport: TempFiles.directory("u2-local-support"),
                              settings: AlloySettings(), host: LocalHost())
        #expect(PluginCoordinator.launchRefusal(for: local) == nil)
        #expect(TerminalPanelStore(workspace: local, spawner: UnroutedSpawner()).refusal == nil)
    }

    @Test func localWindowUnchanged() async throws {
        let rig = Rig()
        let window = try alloyWindow(rig.workspace)
        let center = testCenter(for: rig.workspace)
        #expect((try? window.element(identifier: "title-host")) == nil)
        #expect((try? window.element(identifier: "remote-banner")) == nil)
        #expect((try? window.element(identifier: "sidebar-remote-agents-off")) == nil)
        #expect(try window.element(identifier: "title-new-session").isEnabled)
        #expect(center.registry.command(id: "session.new")?.isEnabled() == true)
        #expect(center.registry.command(id: "remote.stopServer") == nil)
        #expect(!window.title.contains(":"))
        #expect(rig.workspace.remoteAvailability == .local)
        #expect(rig.workspace.remoteReadOnlyReason == nil)
        // The terminal is not refused, even with the live spawner (nothing spawns: this store owns no hooks).
        #expect(TerminalPanelStore(workspace: rig.workspace, spawner: LivePtySpawner()).refusal == nil)
        #expect(PluginCoordinator.launchRefusal(for: rig.workspace) == nil)
        // The file header carries no remote language-server line.
        try "let a = 1\n".write(to: rig.root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        await rig.workspace.open("a.swift")
        rig.workspace.setMode(.code)
        for _ in 0..<3 { window.tick() }
        #expect((try? window.element(identifier: "file-panel-lsp-remote-off")) == nil)
        _ = window
    }

    @Test func remoteAndLocalSamePathKeepSeparateState() async throws {
        // Today's local key, byte for byte: sha256 of the path alone.
        let fixed = URL(fileURLWithPath: "/Us" + "ers/me/src/app", isDirectory: true), support = URL(fileURLWithPath: "/S", isDirectory: true)
        #expect(ProjectLedger.localStoreDirectory(projectRoot: fixed, host: .local, appSupport: support).path == "/S/Alloy/Projects/33c957d5e411efb2")
        #expect(ProjectLedger.localStoreDirectory(projectRoot: fixed, host: .local, appSupport: support)
                == ProjectLedger.storeURL(projectRoot: fixed, appSupport: support).deletingLastPathComponent())
        #expect(ProjectLedger.localStoreDirectory(projectRoot: fixed, host: .remote(alias: "mini"), appSupport: support).path
                == "/S/Alloy/Projects/c6ade78f67f85790")

        // One folder on this Mac, opened once as a local project and once as a remote one (a host that serves another
        // folder under the same path): ui-state, plugin state and the knowledge pool stay apart.
        let dir = TempDir("u2-same-path", resolveSymlinks: true), appSupport = TempDir("u2-same-support")
        let container = TempDir("u2-remote-real")
        let real = container.file("proj")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let host = TranslatingHost(virtualRoot: dir.url, realRoot: real)
        let remote = Workspace(projectRoot: dir.url, appSupport: appSupport.url, settings: AlloySettings(), host: host)
        let local = Workspace(projectRoot: dir.url, appSupport: appSupport.url, settings: AlloySettings(), host: LocalHost())
        #expect(remote.localStoreDirectory != local.localStoreDirectory)
        #expect(remote.uiStateURL != local.uiStateURL)
        #expect(local.localStoreDirectory == ProjectLedger.storeURL(projectRoot: dir.url, appSupport: appSupport.url).deletingLastPathComponent())
        #expect(local.toPool("/a/b") == "/a/b")
        #expect(remote.toPool("/a/b") == "//alloy-remote/tripwire/a/b")
        #expect(remote.fromPool("//alloy-remote/tripwire/a/b") == "/a/b")
        #expect(remote.fromPool("/a/b") == nil)
        #expect(local.fromPool("//alloy-remote/tripwire/a/b") == nil)

        await remote.restore()
        await local.restore()
        func note(_ text: String) -> Note {
            Note(author: UUID(), subject: .topic("design"), text: text, stamp: nil, date: Date())
        }
        remote.notes.add(note("from the server"))
        remote.persistNotes()
        local.notes.add(note("from this Mac"))
        local.persistNotes()
        remote.pool?.flush()
        local.pool?.flush()
        // Each window rebuilt from the pool sees only its own project's rows.
        remote.reloadKnowledgeAfterSettingsChange()
        local.reloadKnowledgeAfterSettingsChange()
        #expect(remote.notes.all.map(\.text) == ["from the server"])
        #expect(local.notes.all.map(\.text) == ["from this Mac"])
        let roots = Set(local.pool?.knownProjects().map(\.root) ?? [])
        #expect(roots.contains(local.knowledgeScope.ownRoot))
        #expect(roots.contains("//alloy-remote/tripwire" + remote.knowledgeScope.ownRoot))
        await remote.stopAll()
        await local.stopAll()
        _ = (dir, appSupport, container)
    }

    @Test func liveBrowserConnectsListsAndCloses() async throws {
        let ssh = try FakeSSHHost()
        defer { ssh.shutdown() }
        let project = TempDir("u2-browse", resolveSymlinks: true)
        try FileManager.default.createDirectory(at: project.file("src"), withIntermediateDirectories: true)
        let browser = LiveRemoteBrowser { target in try await ssh.open(target, name: "This Mac") }
        let alias = "fake-\(UUID().uuidString.prefix(8))"
        let home = try await browser.connect(alias: alias)
        #expect(!home.isEmpty)
        #expect(browser.isConnected)
        let entries = try await browser.list(project.url.path)
        #expect(entries.filter(\.isDirectory).map(\.name) == ["src"])
        await browser.close()
        #expect(!browser.isConnected)
        await #expect(throws: ConnectFailure.self) { _ = try await browser.list(project.url.path) }
        // A refused key maps to the window's sentence.
        ssh.set("FAKE_SSH_FAIL", "hostkey")
        do { _ = try await browser.connect(alias: alias); Issue.record("connected") } catch let failure as ConnectFailure {
            #expect(failure == .hostKey(fingerprint: ""))
            #expect(failure.message(alias: alias) == "Alloy doesn't know this server's key yet. Open Terminal to check and accept it.")
        }
    }

    @Test func sshErrorsMapToConnectFailures() {
        #expect(ConnectFailure(.authFailed("x")) == .auth)
        #expect(ConnectFailure(.hostKey("SHA256:abc")) == .hostKey(fingerprint: "SHA256:abc"))
        #expect(ConnectFailure(.unreachable("down")) == .unreachable("down"))
        #expect(ConnectFailure(.timedOut("slow")) == .unreachable("slow"))
        #expect(ConnectFailure(.notInstalled) == .notInstalled)
        #expect(ConnectFailure(.unsupported("Linux x86_64")) == .unsupported("Linux x86_64"))
        #expect(ConnectFailure(.versionMismatch("1 vs 2")) == .versionMismatch("1 vs 2"))
        #expect(ConnectFailure(.exited(3, "boom")) == .other(String(describing: SSHError.exited(3, "boom"))))
        #expect(ConnectFailure(.bridgeRefused("no")) == .other(String(describing: SSHError.bridgeRefused("no"))))
    }

    // MARK: Fix round 1

    /// Drives the step clock until `open` ends (each backoff wait between attempts).
    private func runOpen(_ rig: RemoteWindowRig) async -> RemoteWindow.OpenOutcome {
        let task = Task { @MainActor in await rig.remote.open { host in rig.makeWorkspace(host) } }
        let done = OutcomeBox()
        Task { @MainActor in _ = await task.value; done.set() }
        for _ in 0..<400 where !done.isSet {
            if rig.clock.sleeping > 0 { rig.clock.advance(by: 30) }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await task.value
    }

    @Test func firstConnectRetriesThenShowsTheError() async throws {
        let rig = try RemoteWindowRig()
        rig.ssh.set("FAKE_SSH_FAIL", "unreachable")
        var seen: [String] = []
        let task = Task { @MainActor in await rig.remote.open { host in rig.makeWorkspace(host) } }
        let done = OutcomeBox()
        Task { @MainActor in _ = await task.value; done.set() }
        for _ in 0..<400 where !done.isSet {
            if let line = rig.remote.openProgress, seen.last != line { seen.append(line) }
            if rig.clock.sleeping > 0 { rig.clock.advance(by: 30) }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let outcome = await task.value
        guard case .failed(let failure) = outcome else { Issue.record("not failed: \(outcome)"); return }
        guard case .unreachable = failure else { Issue.record("not unreachable: \(failure)"); return }
        #expect(rig.connection.failedAttempts == RemoteWindow.openAttempts)
        #expect(rig.connection.state == .stopped(serverStopped: false))
        #expect(seen.contains { $0.hasPrefix("Can't connect: Alloy couldn't reach \(rig.alias)") && $0.hasSuffix(". Retrying\u{2026}") },
                Comment(rawValue: "\(seen)"))
        #expect(rig.remote.openProgress == nil)
        rig.ssh.shutdown()
    }

    @Test func firstConnectStopsAtOnceOnAnErrorRetryingCannotFix() async throws {
        let rig = try RemoteWindowRig()
        rig.ssh.set("FAKE_SSH_FAIL", "auth")
        let outcome = await runOpen(rig)
        guard case .failed(let failure) = outcome else { Issue.record("not failed: \(outcome)"); return }
        #expect(failure == .auth)
        #expect(rig.connection.failedAttempts == 1)
        rig.ssh.shutdown()
    }

    @Test func theChooserShowsProgressAndCancelEndsTheConnect() async throws {
        let rig = try RemoteWindowRig()
        // The first ssh waits for this file: the connect stays in progress.
        let gate = rig.support.file("gate")
        rig.ssh.set("FAKE_SSH_GATE", gate.path)
        let launcher = LauncherModel()
        launcher.remoteOpening = rig.remote
        let center = CommandCenter(launcher: launcher)
        let window = try TestWindow(size: Size(width: Pixels(900), height: Pixels(600))) { launcherRoot(model: launcher, center: center) }
        let task = Task { @MainActor in await rig.remote.open { host in rig.makeWorkspace(host) } }
        for _ in 0..<40 { window.tick(); try? await Task.sleep(for: .milliseconds(10)) }
        let line = try window.element(identifier: "chooser-remote-progress")
        #expect((line.label ?? line.value) == "Connecting to \(rig.alias)\u{2026}")
        try window.click(window.element(identifier: "chooser-remote-cancel"))
        let outcome = await task.value
        guard case .cancelled = outcome else { Issue.record("not cancelled: \(outcome)"); return }
        #expect(rig.connection.state == .stopped(serverStopped: false))
        FileManager.default.createFile(atPath: gate.path, contents: Data())
        rig.ssh.shutdown()
    }

    @Test func aFailedReattachIsNotOnlineUntilItWorks() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        let host = try #require(rig.connection.host)
        try rig.killLink()
        await rig.until("reconnecting") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        host.failNextReattaches(1)
        let before = rig.remote.sent.count
        rig.connection.retryNow()
        await rig.until("connected") { rig.connection.state == .connected }
        // Connected, but the root's re-attach failed (a timeout, say): not owned, not online.
        #expect(!host.owns(root: rig.root))
        #expect(!rig.remote.sent[before...].contains(.online))
        #expect(rig.workspace.remoteAvailability != .online)
        // The retry loop attaches it (after 1 s): the window hears of it and goes online.
        await rig.until("online after the retry") { rig.workspace.remoteAvailability == .online }
        #expect(host.owns(root: rig.root))
        await rig.close()
    }

    @Test func bannerSaysStoppingWhileTheStopRuns() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        try rig.killLink()
        await rig.until("reconnecting") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        // The stop opens a link of its own; its ssh waits for the gate.
        let gate = rig.support.file("stop-gate")
        rig.ssh.set("FAKE_SSH_GATE", gate.path)
        let stop = Task { @MainActor in await rig.remote.stopServer() }
        await rig.until("stopping") { rig.connection.state == .stopping }
        #expect(rig.label("remote-banner-text") == "Stopping the server on \(rig.alias)\u{2026}")
        #expect(!rig.exists("remote-banner-action"))
        #expect(rig.center.registry.command(id: "remote.stopServer")?.isEnabled() == false)
        FileManager.default.createFile(atPath: gate.path, contents: Data())
        await stop.value
        await rig.until("stopped") { rig.connection.state == .stopped(serverStopped: true) }
        await rig.close()
    }

    @Test func sendIsDisabledWhileOfflineOrTakenOver() async throws {
        let rig = try RemoteWindowRig()
        try await rig.open()
        let session = await rig.workspace.newSession(name: "S")
        rig.workspace.selectedSessionID = session.id
        rig.tick()
        #expect(try rig.window.element(identifier: "send").isEnabled)
        try rig.killLink()
        await rig.until("offline") { rig.workspace.remoteReadOnlyReason != nil }
        #expect(!(try rig.window.element(identifier: "send").isEnabled))
        rig.connection.retryNow()
        await rig.until("online") { rig.workspace.remoteAvailability == .online }
        #expect(try rig.window.element(identifier: "send").isEnabled)
        let other = try await rig.otherMacTakesOver()
        await rig.until("taken over") { rig.workspace.remoteAvailability == .takenOver(by: "Other Mac") }
        #expect(!(try rig.window.element(identifier: "send").isEnabled))
        await other.close()
        await rig.close()
    }

    @Test func stopServerNeedsAnOpenProject() throws {
        let rig = try RemoteWindowRig()
        // No workspace yet (still connecting): Stop Server can't run.
        #expect(!rig.remote.canStopServer)
        rig.ssh.shutdown()
    }

    @Test func remoteWindowLogsItsStates() async throws {
        let start = Date()
        let rig = try RemoteWindowRig()
        try await rig.open()
        try rig.killLink()
        await rig.until("offline") { rig.workspace.remoteReadOnlyReason != nil }
        rig.connection.retryNow()
        await rig.until("online") { rig.workspace.remoteAvailability == .online }
        await rig.remote.stopServer()
        let alias = rig.alias
        let all = try await LogEntries.wait(since: start) { entries in entries.contains { $0.message.contains("server stopped") } }
        let remote = all.filter { $0.category == "remote" }.map(\.message)
        #expect(remote.contains("remote window opened"))
        #expect(remote.contains { $0.hasPrefix("workspace online -> offline on ") })
        #expect(remote.contains { $0.hasPrefix("workspace offline -> online on ") })
        #expect(remote.contains("stop server requested"))
        #expect(remote.contains("server stopped"))
        #expect(!all.contains { $0.message.contains(alias) }, "the alias stays private")
        // Once per change: two online -> offline lines, for the drop and for the stop.
        #expect(remote.filter { $0.hasPrefix("workspace online -> offline") }.count == 2)
        // Stopping -> stopped changes only the offline reason: a debug line, never an "offline -> offline" notice.
        #expect(!remote.contains { $0.contains("offline -> offline") })
        await rig.close()
    }

    @Test func everyPtySpawnerIsAccountedFor() throws {
        // Every `PtySpawner` conformance in Sources/ outside AlloyTestSupport, and whether it may serve a remote project.
        // A new one must be added here, deciding which: a spawner that is not host-routed is refused for a remote project.
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        // A type or extension declaration whose header (up to its `{`, over several lines if need be) names a spawner protocol.
        let pattern = try NSRegularExpression(pattern: #"(?m)^[ \t]*(?:(?:public|internal|private|fileprivate|final|nonisolated|package|@\w+)\s+)*(?:class|struct|actor|enum|extension)\s+([\w.]+)[^{]*?:[^{]*?\b(?:PtySpawner|HostRoutedPtySpawning|LocalPtySpawning)\b[^{]*\{"#)
        func names(_ text: String) -> Set<String> {
            Set(pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                Range(match.range(at: 1), in: text).map { String(text[$0]) }
            })
        }
        // The scanner itself: extensions and multi-line headers are caught; protocols and comments are not.
        let sample = """
        public struct A: PtySpawner {}
        extension B: PtySpawner {}
        extension C:
            Sendable,
            HostRoutedPtySpawning
        {
        }
        final class D: NSObject,
                       PtySpawner, @unchecked Sendable {
        }
        public protocol E: PtySpawner {}
        /// a class F: PtySpawner in a comment
        struct G: Sendable {}
        """
        #expect(names(sample) == ["A", "B", "C", "D"])
        var found: Set<String> = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift", !url.path.contains("/AlloyTestSupport/") else { continue }
            found.formUnion(names(try String(contentsOf: url, encoding: .utf8)))
        }
        let accountedFor: [String: Bool] = ["LivePtySpawner": false, "RemotePtySpawner": true]  // name: host-routed
        #expect(found == Set(accountedFor.keys), Comment(rawValue: "conformances: \(found.sorted())"))
        #expect(!(LivePtySpawner() as any PtySpawner is any HostRoutedPtySpawning))
        #expect(ScriptedPtySpawner() as any PtySpawner is any HostRoutedPtySpawning)
    }

    @Test func coordinatorNeverStartsAPluginForARemoteProject() async throws {
        let (host, v, r) = TranslatingHost.make()
        let p = PluginRig(rig: Rig(remote: (host, v, r)), pathDirs: [fakePluginDirectory, "/usr/bin", "/bin"])
        let folder = try p.fake("dev.test.remote-startup", activation: ["onStartup"])
        p.coordinator.noteStartupComplete()
        #expect(await p.coordinator.activate(plugin: "dev.test.remote-startup", .command) == false)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("log.jsonl").path), "no process started")
        #expect(!p.coordinator.hasHost, "no plugin host (and no login-shell probe) for a remote project")
        #expect(p.row("dev.test.remote-startup")?.status == PluginRowStatus.failedToStart(RemoteFeatureRefused.pluginProcesses.errorDescription ?? ""))
        await p.coordinator.shutdown()
    }

    @Test func aliasValidationMatchesSSHTarget() {
        for alias in ["mini", "user@host", "[::1]", "host:22", "a-b", "a_b.c", "h\u{E9}st", "a/b", "a b", "-x", "", "a'b", "a\u{0}b"] {
            #expect(RemoteTarget.isValidAlias(alias) == ((try? SSHTarget(alias)) != nil), "\(alias.debugDescription)")
        }
    }
}

/// The other Mac's link, set from the connection's hook.
final class OtherLinkBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: SSHLink?
    var link: SSHLink? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Set once, read from the test's polling loop.
@MainActor final class OutcomeBox {
    private(set) var isSet = false
    func set() { isSet = true }
}

/// This process's `dev.alloy` entries in the unified log (`OSLogStore`), as Task L2's tests read them.
enum LogEntries {
    struct Entry: Sendable { var category: String; var message: String }

    static func read(since start: Date) throws -> [Entry] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let predicate = NSPredicate(format: "subsystem == %@", AlloyLog.subsystem)
        return try store.getEntries(at: store.position(date: start), matching: predicate).compactMap { $0 as? OSLogEntryLog }
            .filter { $0.date >= start }  // `position(date:)` is approximate
            .map { Entry(category: $0.category, message: $0.composedMessage) }
    }

    /// Polls until `condition` holds (the store lags by a second or two), at most 15 s.
    static func wait(since start: Date, _ condition: @Sendable ([Entry]) -> Bool) async throws -> [Entry] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while true {
            let all = try read(since: start)
            if condition(all) || ContinuousClock.now >= deadline { return all }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
