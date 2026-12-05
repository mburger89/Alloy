@testable import AlloyCore
@testable import AlloyKit
@testable import AlloyRemote
import AlloyTestSupport
import Darwin
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Remote numbers (perf-history suites `remote-phase1` and `remote-plan3`). Heavy (a 3000-file tree), so they run only with
/// `ALLOY_REMOTE_PERF=1`, e.g. `ALLOY_REMOTE_PERF=1 swift test --no-parallel --filter RemotePerfTests`. Each prints
/// `REMOTEPERF <name> <value> <unit>` lines; only the daemon's idle budget (spec: under 15 MB physical footprint, 0% CPU) is asserted.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ALLOY_REMOTE_PERF"] == "1"))
struct RemotePerfTests {
    static func report(_ name: String, _ value: Double, _ unit: String) {
        print("REMOTEPERF \(name) \(String(format: "%.2f", value)) \(unit)")
    }

    static func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }

    static func median(_ xs: [Double]) -> Double { let s = xs.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }

    static let lastFile = "d29/f2999.swift"
    static let needleFiles = 100

    /// 3000 files of 20 lines in 30 folders; one file in 30 also holds "needle".
    static func makeTree(_ dir: URL) throws {
        for f in 0..<30 {
            let folder = dir.appendingPathComponent(String(format: "d%02d", f))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for i in 0..<100 {
                let n = f * 100 + i
                let body = (0..<20).map { "let v\($0) = \(n)\n" }.joined() + (n % 30 == 0 ? "// needle\n" : "")
                try body.write(to: folder.appendingPathComponent(String(format: "f%03d.swift", n)), atomically: false, encoding: .utf8)
            }
        }
    }

    /// A workspace over `host` as the rig makes it, with autosave on a clock nobody advances.
    static func workspace(_ rig: RemoteWindowRig, _ host: RemoteHost) -> Workspace {
        Workspace(projectRoot: rig.root, appSupport: rig.support.url, settings: AlloySettings(), host: host,
                  makeTransport: { _ in rig.transports.make() }, autosaveClock: ManualClock())
    }

    /// Waits (1 ms polls, at most 60 s) until the tree lists `path`.
    static func waitListed(_ ws: Workspace, _ path: String = lastFile) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while !ws.fileTree.snapshot.contains(path), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(ws.fileTree.snapshot.contains(path))
    }

    /// From `open` (what `.openRemote` starts) to the first tree listing that holds the whole tree, as main.swift opens it.
    static func timeOpen(_ remote: RemoteWindow, _ make: (RemoteHost) -> Workspace) async throws -> (connect: Double, listed: Double, ws: Workspace) {
        let t0 = ContinuousClock.now
        let outcome = await remote.open(makeWorkspace: make)
        guard case .opened(let ws) = outcome else { Issue.record("not opened: \(outcome)"); throw CancellationError() }
        let connected = ContinuousClock.now
        ws.startWatching()
        await ws.restore()
        ws.fileTreeViewAppeared()
        await waitListed(ws)
        return (ms(connected - t0), ms(ContinuousClock.now - t0), ws)
    }

    /// Runs the "needle" search and returns its wall time (submit to the finished batch).
    static func timeSearch(_ ws: Workspace) async -> Double {
        ws.search.setQuery(SearchQuery(text: "needle"))
        let t0 = ContinuousClock.now
        ws.search.submit()
        let deadline = t0.advanced(by: .seconds(60))
        while ws.search.isRunning, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        let elapsed = ms(ContinuousClock.now - t0)
        #expect(ws.search.groups.count == needleFiles)
        return elapsed
    }

    @Test func remoteOpenTime() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try Self.makeTree(rig.project.url)
        // Cold: the first connect installs alloy-host and starts the daemon.
        let cold = try await Self.timeOpen(rig.remote) { Self.workspace(rig, $0) }
        await rig.remote.close()
        await cold.ws.stopAll()
        Self.report("open.cold.connect", cold.connect, "ms")
        Self.report("open.cold.firstListing", cold.listed, "ms")
        // Warm: installed, daemon running (a new window, as a second Alloy would open it).
        var connects: [Double] = [], listings: [Double] = []
        let env = rig.ssh
        for _ in 0..<5 {
            let connection = RemoteConnection(target: try SSHTarget(rig.alias), localBinary: FakeSSHHost.binary, clientID: UUID(),
                                              clientName: "This Mac", clock: StepClock(), network: QuietNetwork(),
                                              environment: { env.environment }, commandTimeout: .seconds(30),
                                              probeTimeout: .milliseconds(500))
            let remote = RemoteWindow(target: RemoteTarget(alias: rig.alias, path: rig.project.url.path), connection: connection)
            let warm = try await Self.timeOpen(remote) { Self.workspace(rig, $0) }
            connects.append(warm.connect)
            listings.append(warm.listed)
            await remote.close()
            await warm.ws.stopAll()
        }
        Self.report("open.warm.connect.median", Self.median(connects), "ms")
        Self.report("open.warm.firstListing.median", Self.median(listings), "ms")
        print("REMOTEPERF open.warm.firstListing.runs \(listings.map { String(format: "%.1f", $0) }.joined(separator: ","))")
    }

    @Test func searchRemoteVersusLocal() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try Self.makeTree(rig.project.url)
        let opened = try await Self.timeOpen(rig.remote) { Self.workspace(rig, $0) }
        let remote = opened.ws
        let localSupport = TempDir("f-perf-local-support")
        let local = Workspace(projectRoot: rig.project.url, appSupport: localSupport.url, settings: AlloySettings(), host: LocalHost(),
                              makeTransport: { _ in rig.transports.make() }, autosaveClock: ManualClock())
        await local.restore()
        for (name, ws) in [("local", local), ("remote", remote)] {
            let first = await Self.timeSearch(ws)
            var runs: [Double] = []
            for _ in 0..<5 { runs.append(await Self.timeSearch(ws)) }
            Self.report("search3000.\(name).first", first, "ms")
            Self.report("search3000.\(name).median", Self.median(runs), "ms")
            print("REMOTEPERF search3000.\(name).runs \(runs.map { String(format: "%.1f", $0) }.joined(separator: ","))")
        }
        await local.stopAll()
        await rig.remote.close()
        await remote.stopAll()
    }

    @Test func daemonIdleAfterDetach() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let ws = try #require(rig.workspace)
        await ws.open("a.swift")
        ws.search.setQuery(SearchQuery(text: "let"))
        ws.search.submit()
        await rig.until("search finished") { !ws.search.isRunning }
        let pid = try #require(rig.ssh.daemonPID)
        // The window closes: its session detaches; the daemon stays, idle.
        await rig.remote.close()
        await ws.stopAll()
        let home = rig.ssh.daemonHome.url
        func idle() -> Bool {
            let dirs = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
            return dirs.contains { FileManager.default.fileExists(atPath: home.appendingPathComponent("\($0)/idle").path) }
        }
        for _ in 0..<200 where !idle() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(idle(), "the daemon marked itself idle")
        // The pid is read again: the figures are the daemon that went idle, not a process that has taken its place.
        #expect(rig.ssh.daemonPID == pid, "the daemon was replaced while the window closed")
        try await Task.sleep(for: .seconds(1))
        let u0 = try #require(DaemonRusage(pid))
        try await Task.sleep(for: .seconds(5))
        let u1 = try #require(DaemonRusage(pid))
        Self.report("daemonIdle.rss", Double(u1.resident) / 1024, "KB")
        Self.report("daemonIdle.physFootprint", Double(u1.footprint) / 1024, "KB")
        Self.report("daemonIdle.cpuOver5s", (u1.cpuNanoseconds - u0.cpuNanoseconds) / 1e6, "ms")
        #expect(u1.footprint < 15 * 1024 * 1024, "idle physical footprint (Activity Monitor's figure)")
        #expect(u1.cpuNanoseconds - u0.cpuNanoseconds < 10_000_000, "idle: under 10 ms of CPU in 5 s")
    }

    /// Plan 3: terminal echo round trip and agent event latency over the fake ssh, then the daemon's footprint with one pty and one
    /// agent running and again, after Stop Server Sessions, idle (the spec: under 15 MB of physical footprint, `ri_phys_footprint`; RSS is recorded only). A release build of the daemon is measured
    /// by pointing `ALLOY_TEST_HOST_BINARY` at it.
    @Test func sessionsLatencyAndDaemonFootprint() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let scratch = rig.agentScratch
        rig.fakeClaude(["FAKE_CLAUDE_ASSISTANT": "1", "FAKE_CLAUDE_LOG": scratch.file("log").path])
        try await rig.open(liveTerminal: true)
        let ws = try #require(rig.workspace)
        let daemon = try #require(rig.ssh.daemonPID)
        // Where the daemon's resident size comes from: after the window opened, after the shell, after the agent.
        Self.report("alloy-host.stage.opened.rss_kb", Double(try #require(DaemonRusage(daemon)).resident) / 1024, "KB")
        ws.setMode(.code); rig.tick()
        if !ws.terminalLayout.visible { ws.toggleTerminal() }
        rig.tick()
        let store = try #require(ws.terminalHooksOwner as? TerminalPanelStore)
        let pane = try #require(ws.terminalLayout.active?.focusedPane)
        let manager = try #require(store.manager)
        await rig.until("shell") { manager.session(for: pane) != nil }
        Self.report("alloy-host.stage.shell.rss_kb", Double(try #require(DaemonRusage(daemon)).resident) / 1024, "KB")
        func screen() async -> String {
            guard let session = manager.session(for: pane) else { return "" }
            return await session.withEmulator { e in (e.firstRow..<(e.firstRow + 60)).compactMap { e.rowText($0) }.joined(separator: "\n") }
        }
        // Wait for the prompt to settle, then type one distinct letter at a time and time its echo.
        manager.write(pane, Array("echo READY\n".utf8))
        for _ in 0..<400 {
            if (await screen()).components(separatedBy: "READY").count >= 3 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        var echo: [Double] = []
        for i in 0..<30 {
            let letter = Character(UnicodeScalar(UInt8(97 + i % 26)))
            let before = (await screen()).filter { $0 == letter }.count
            let t0 = ContinuousClock.now
            manager.write(pane, [letter.asciiValue!])
            while (await screen()).filter({ $0 == letter }).count <= before {
                if ContinuousClock.now - t0 > .seconds(5) { Issue.record("no echo for \(letter)"); break }
                try await Task.sleep(for: .microseconds(200))
            }
            echo.append(Self.ms(ContinuousClock.now - t0))
        }
        Self.report("remote.terminal.echo_rtt_ms.median", Self.median(echo), "ms")
        Self.report("remote.terminal.echo_rtt_ms.max", echo.max() ?? 0, "ms")
        manager.write(pane, [0x15])   // ^U: clear the typed line

        // Agent: send a message, time until its echo is in the chat.
        let s = await ws.newSession(name: "Perf")
        await rig.until("first turn") { s.status == .idle }
        Self.report("alloy-host.stage.agent.rss_kb", Double(try #require(DaemonRusage(daemon)).resident) / 1024, "KB")
        func texts() -> [String] { s.transcript.blocks.compactMap { if case .assistantText(_, let t) = $0 { t } else { nil } } }
        var events: [Double] = []
        for i in 0..<10 {
            let t0 = ContinuousClock.now
            await ws.send("ping\(i)", to: s.id)
            while !texts().contains("echo:ping\(i)") {
                if ContinuousClock.now - t0 > .seconds(10) { Issue.record("no echo for ping\(i)"); break }
                rig.tick(1)
                try await Task.sleep(for: .microseconds(500))
            }
            events.append(Self.ms(ContinuousClock.now - t0))
        }
        Self.report("remote.agent.event_latency_ms.median", Self.median(events), "ms")
        Self.report("remote.agent.event_latency_ms.max", events.max() ?? 0, "ms")

        // The daemon with one pty and one agent running.
        let pid = try #require(rig.ssh.daemonPID)
        try await Task.sleep(for: .seconds(2))
        let work = try #require(DaemonRusage(pid))
        Self.report("alloy-host.work.rss_kb", Double(work.resident) / 1024, "KB")
        Self.report("alloy-host.work.footprint_kb", Double(work.footprint) / 1024, "KB")
        #expect(work.footprint < 15 * 1024 * 1024, "work physical footprint (Activity Monitor's figure)")
        Self.report("alloy-host.work.threads", Double(DaemonRusage.threads(pid)), "threads")

        // Stop Server Sessions: everything ends and the daemon goes idle.
        await rig.remote.stopSessions()
        // Idle means no work and no client: the window lets go, as closing it does.
        await rig.closeWindow()
        let home = rig.ssh.daemonHome.url
        func idle() -> Bool {
            let dirs = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
            return dirs.contains { FileManager.default.fileExists(atPath: home.appendingPathComponent("\($0)/idle").path) }
        }
        for _ in 0..<400 where !idle() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(idle(), "the daemon marked itself idle")
        #expect(rig.ssh.daemonPID == pid, "the daemon was replaced while the sessions stopped")
        try await Task.sleep(for: .seconds(5))
        let u0 = try #require(DaemonRusage(pid))
        try await Task.sleep(for: .seconds(5))
        let u1 = try #require(DaemonRusage(pid))
        Self.report("alloy-host.idle.rss_kb", Double(u1.resident) / 1024, "KB")
        Self.report("alloy-host.idle.footprint_kb", Double(u1.footprint) / 1024, "KB")
        Self.report("alloy-host.idle.threads", Double(DaemonRusage.threads(pid)), "threads")
        Self.report("alloy-host.idle.cpuOver5s", (u1.cpuNanoseconds - u0.cpuNanoseconds) / 1e6, "ms")
        #expect(u1.footprint < 15 * 1024 * 1024, "idle physical footprint (Activity Monitor's figure)")
        #expect(u1.cpuNanoseconds - u0.cpuNanoseconds < 10_000_000, "idle: under 10 ms of CPU in 5 s")
        await rig.close()
    }

    @Test func laptopMemoryRemoteVersusLocal() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try Self.makeTree(rig.project.url)
        let opened = ["a.swift", "d00/f000.swift", "d15/f1500.swift"]
        func exercise(_ ws: Workspace, _ window: TestWindow) async {
            ws.setMode(.code)
            for path in opened { await ws.open(path) }
            ws.fileTreeViewAppeared()
            await Self.waitListed(ws)
            _ = await Self.timeSearch(ws)
            for _ in 0..<20 { window.tick(); try? await Task.sleep(for: .milliseconds(10)) }
            try? await Task.sleep(for: .seconds(1))
            window.tick()
        }
        func localWindow(_ root: URL, _ support: URL) async throws -> (Workspace, TestWindow) {
            let ws = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(), host: LocalHost(),
                               makeTransport: { _ in rig.transports.make() }, autosaveClock: ManualClock())
            let center = CommandCenter(launcher: LauncherModel(workspace: ws))
            center.bind(ws)
            await ws.restore()
            ws.startWatching()
            let store = TerminalPanelStore(workspace: ws, spawner: UnroutedSpawner())
            let window = try TestWindow(size: Size(width: Pixels(1200), height: Pixels(800))) {
                rootView(workspace: ws, themes: nil, center: center, terminal: store)
            }
            window.tick()
            return (ws, window)
        }
        // Warm-up: the first window in a process pays for fonts, Metal and highlighters; a throwaway local one pays it here.
        let warmRoot = TempDir("f-perf-warm", resolveSymlinks: true), warmSupport = TempDir("f-perf-warm-support")
        try Self.makeTree(warmRoot.url)
        try "let a = 1\n".write(to: warmRoot.file("a.swift"), atomically: true, encoding: .utf8)
        do {
            let (ws, window) = try await localWindow(warmRoot.url, warmSupport.url)
            await exercise(ws, window)
            await ws.stopAll()
            _ = window
        }
        try await Task.sleep(for: .seconds(1))
        // Local window on the tree.
        let localSupport = TempDir("f-perf-local-support")
        let localBase = Footprint.mib
        do {
            let (ws, window) = try await localWindow(rig.project.url, localSupport.url)
            await exercise(ws, window)
            Self.report("laptopFootprint.localWindowDelta", Footprint.mib - localBase, "MiB")
            await ws.stopAll()
            _ = window
        }
        try await Task.sleep(for: .seconds(1))
        // Remote window on the same tree.
        let remoteBase = Footprint.mib
        try await rig.open(make: { Self.workspace(rig, $0) })
        let ws = try #require(rig.workspace)
        ws.startWatching()
        await exercise(ws, rig.window)
        Self.report("laptopFootprint.remoteWindowDelta", Footprint.mib - remoteBase, "MiB")
        Self.report("laptopFootprint.processTotal", Footprint.mib, "MiB")
        await rig.close()
    }
}

/// A process's resident size, `phys_footprint` and CPU time (`proc_pid_rusage`), read without starting a process.
struct DaemonRusage {
    var resident: UInt64, footprint: UInt64, cpuNanoseconds: Double

    init?(_ pid: pid_t) {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard rc == 0 else { return nil }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        resident = info.ri_resident_size
        footprint = info.ri_phys_footprint
        cpuNanoseconds = Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom)
    }

    /// The number of threads of `pid` (`PROC_PIDTASKINFO`).
    static func threads(_ pid: pid_t) -> Int {
        var info = proc_taskinfo()
        let n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.size))
        return n > 0 ? Int(info.pti_threadnum) : -1
    }
}
