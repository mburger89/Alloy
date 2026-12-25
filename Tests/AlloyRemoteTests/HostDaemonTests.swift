import AlloyCore
@testable import AlloyRemote
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing

/// What `host.hello` reports as `os` and `arch` for the machine the tests run on.
let expectedHostOS: String = {
    #if os(Linux)
    "Linux"
    #else
    "macOS"
    #endif
}()
let expectedHostArch: String = {
    var info = utsname()
    uname(&info)
    let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    return machine
}()

/// `close`/`read` of the C library, for call sites inside types that have members of those names.
func libcClose(_ fd: Int32) { _ = close(fd) }
func libcRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int { read(fd, buffer, count) }

func hostBinary() -> URL {
    let beside = TestProducts.directory
        .map { $0.appendingPathComponent("alloy-host") }
    if let beside, FileManager.default.isExecutableFile(atPath: beside.path) { return beside }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/alloy-host")
}

/// One isolated `ALLOY_HOST_HOME`. `shutdown()` (call it in `defer`) stops the daemon with `alloy-host stop`, then kills the
/// recorded PID if it is still alive, then reaps every bridge this fixture started. It never touches any other process.
final class HostFixture: @unchecked Sendable {
    let home = TempDir("ahost")
    /// Overrides on top of the isolated environment (the launchd tests set `ALLOY_HOST_LAUNCHD`, `ALLOY_LAUNCHCTL`).
    var extraEnv: [String: String] = [:]
    private let agentsDir = TempDir("ahost-agents")
    private var bridges: [Bridge] = []
    private var knownPIDs: Set<pid_t> = []

    init() { signal(SIGPIPE, SIG_IGN) }

    var agentsDirectory: URL { agentsDir.url }

    var env: [String: String] {
        var e = ProcessInfo.processInfo.environment
        e["ALLOY_HOST_HOME"] = home.url.path
        e.removeValue(forKey: "ALLOY_HOST_APP_VERSION")  // the daemon's version is the content hash of its binary
        // Never the real launchd or ~/Library/LaunchAgents: launchd off, and a temp agents directory in case a test turns it on.
        e["ALLOY_HOST_LAUNCHD"] = "0"
        e.removeValue(forKey: "ALLOY_LAUNCHCTL")
        e["ALLOY_LAUNCH_AGENTS_DIR"] = agentsDir.url.path
        return e.merging(extraEnv) { _, new in new }
    }

    var versionDir: URL {
        HostPaths.versionDir(home: home.url, version: (try? HostPaths.contentVersion(ofBinaryAt: hostBinary())) ?? "unknown")
    }
    var socketURL: URL { get throws { try HostPaths.socket(home: home.url) } }

    func daemonPID() -> pid_t? {
        guard let text = try? String(contentsOf: HostPaths.pidFile(home: home.url), encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        knownPIDs.insert(pid)
        return pid
    }

    static func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    func waitDead(_ pid: pid_t) async -> Bool {
        for _ in 0..<100 {
            if !Self.alive(pid) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// Runs `alloy-host <args>` to completion.
    func run(_ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = hostBinary()
        p.arguments = args
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        try p.run()
        // A hung `stop` must not hang the fixture before its kill fallback: give each run 10 s, then kill our own child.
        if exited.wait(timeout: .now() + 10) == .timedOut {
            p.terminate()
            _ = exited.wait(timeout: .now() + 2)
            return -1
        }
        return p.terminationStatus
    }

    func startBridge() throws -> Bridge {
        let bridge = try Bridge(fixture: self)
        bridges.append(bridge)
        return bridge
    }

    func shutdown() {
        let pid = daemonPID()
        _ = try? run(["stop"])
        if let pid {
            for _ in 0..<60 where Self.alive(pid) { usleep(50_000) }
            if Self.alive(pid) { kill(pid, SIGKILL) }
        }
        for b in bridges {
            if b.process.isRunning { b.process.terminate() }
            if !b.waitExit(seconds: 5), b.process.isRunning { kill(b.process.processIdentifier, SIGKILL) }
        }
    }
}

/// A running `alloy-host bridge`, driven like the laptop's Alloy would drive it: handshake line, then frames.
final class Bridge: @unchecked Sendable {
    let process = Process()
    let stdin = Pipe()
    let stdout = Pipe()
    let reader: FDReader
    private let exited = DispatchSemaphore(value: 0)

    /// Waits for the exit notification (not `waitUntilExit`, which can miss it off the main thread).
    func waitExit(seconds: Int = 10) -> Bool {
        if exited.wait(timeout: .now() + .seconds(seconds)) == .timedOut { return false }
        exited.signal()
        return true
    }

    init(fixture: HostFixture) throws {
        process.terminationHandler = { [exited] _ in exited.signal() }
        process.executableURL = hostBinary()
        process.arguments = ["bridge"]
        process.environment = fixture.env
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        reader = FDReader(fd: stdout.fileHandleForReading.fileDescriptor)
    }

    func send(handshake: Handshake) throws {
        try fdWriteAll(stdin.fileHandleForWriting.fileDescriptor, handshake.line())
    }

    func reply() -> HandshakeReply? { reader.readLine().flatMap(HandshakeReply.decode) }

    /// Handshakes, then returns a mux over the bridge's pipes.
    func connect() async throws -> Mux {
        let hello = Handshake(appVersion: HostPaths.version, role: .client)
        try send(handshake: hello)
        let reply = try #require(reply())
        let daemon = try #require(reply.handshake)
        #expect(daemon.role == .daemon)
        let fd = stdin.fileHandleForWriting.fileDescriptor
        return Mux(send: { try fdWriteAll(fd, $0) }, incoming: reader.stream(), role: .client,
                   localWindow: hello.window, peerWindow: daemon.window)
    }

    func ping(_ mux: Mux) async throws -> JSONValue {
        let rpc = JSONRPCConnection(channel: await mux.open(Handshake.controlChannel))
        await rpc.start()
        defer { Task { await rpc.close() } }
        return try await rpc.request("ping", nil)
    }

    func closeInput() { try? stdin.fileHandleForWriting.close() }
}

@Suite(.serialized) struct HostDaemonTests {
    @Test func bridgeStartsDaemonAndPings() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        #expect(try await bridge.ping(mux) == .string("pong"))
        let pid = try #require(host.daemonPID())
        #expect(HostFixture.alive(pid))
        await mux.close()
    }

    @Test func secondBridgeReusesDaemon() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let first = try host.startBridge()
        let m1 = try await first.connect()
        _ = try await first.ping(m1)
        let pid = try #require(host.daemonPID())
        let second = try host.startBridge()
        let m2 = try await second.connect()
        #expect(try await second.ping(m2) == .string("pong"))
        #expect(host.daemonPID() == pid)
        await m1.close()
        await m2.close()
    }

    @Test func bridgeExitDoesNotStopDaemon() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        _ = try await bridge.ping(mux)
        let pid = try #require(host.daemonPID())
        bridge.closeInput()
        #expect(bridge.waitExit())
        #expect(bridge.process.terminationStatus == 0)
        try await Task.sleep(for: .milliseconds(300))
        #expect(HostFixture.alive(pid))
        // And it still serves a new bridge.
        let again = try host.startBridge()
        let m2 = try await again.connect()
        #expect(try await again.ping(m2) == .string("pong"))
        await mux.close()
        await m2.close()
    }

    @Test func stopEndsDaemon() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        _ = try await bridge.ping(mux)
        let pid = try #require(host.daemonPID())
        #expect(try host.run(["stop"]) == 0)
        #expect(await host.waitDead(pid))
        #expect(!FileManager.default.fileExists(atPath: try host.socketURL.path))
        await mux.close()
    }

    @Test func socketDirIsOwnerOnly() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        func mode(_ url: URL) throws -> Int {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            return (attrs[.posixPermissions] as? Int ?? -1) & 0o777
        }
        #expect(try mode(host.versionDir) == 0o700)
        #expect(try mode(host.socketURL) & 0o077 == 0)
        #expect(try mode(HostPaths.pidFile(home: host.home.url)) == 0o600)
        await mux.close()
    }

    @Test func clientResettingBeforeAcceptLeavesDaemonUp() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        _ = try await bridge.ping(mux)
        let pid = try #require(host.daemonPID())
        for _ in 0..<50 {
            let fd = try #require(try UnixSocket.connect(host.socketURL))
            var linger = linger(l_onoff: 1, l_linger: 0)  // close sends a reset instead of a FIN
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<linger>.size))
            close(fd)
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(HostFixture.alive(pid))
        let again = try host.startBridge()
        let m2 = try await again.connect()
        #expect(try await again.ping(m2) == .string("pong"))
        #expect(host.daemonPID() == pid)
        await mux.close()
        await m2.close()
    }

    /// A client whose mux the daemon must drop without ever seeing EOF from it: the daemon has to release the connection by
    /// itself (descriptor, reader thread, idle state).
    private func misbehavingClientIsReleased(_ garbage: Data) async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let marker = host.versionDir.appendingPathComponent("idle")
        // A normal connection first, so the baseline includes everything a served client leaves behind.
        let first = try host.startBridge()
        let m1 = try await first.connect()
        _ = try await first.ping(m1)
        let pid = try #require(host.daemonPID())
        await m1.close()
        first.closeInput()
        #expect(first.waitExit())
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(for: .milliseconds(50)) }
        let baseline = Self.openFDCount(pid)
        #expect(baseline > 0)

        let bad = try host.startBridge()
        try bad.send(handshake: Handshake(appVersion: HostPaths.version, role: .client))
        #expect(bad.reply()?.handshake != nil)
        try fdWriteAll(bad.stdin.fileHandleForWriting.fileDescriptor, garbage)  // stdin stays open: no EOF reaches the daemon
        #expect(bad.waitExit(), "the daemon should close the connection, which ends the bridge")
        var count = Self.openFDCount(pid)
        for _ in 0..<100 where count != baseline || !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(50))
            count = Self.openFDCount(pid)
        }
        #expect(count == baseline)
        #expect(FileManager.default.fileExists(atPath: marker.path), "idle state should come back")
        #expect(HostFixture.alive(pid))
    }

    @Test func badFrameKindReleasesConnection() async throws {
        try await misbehavingClientIsReleased(Data([0, 0, 0, 1, 9, 0, 0, 0, 0]))
    }

    @Test func tooManyUnopenedChannelsReleasesConnection() async throws {
        var garbage = Data()
        for id in 0..<(Mux.maxUnopenedChannels + 6) {
            garbage.append(Frame(channel: UInt32(100 + id), kind: .json, payload: Data("x".utf8)).encoded())
        }
        try await misbehavingClientIsReleased(garbage)
    }

    @Test func closingControlChannelEndsConnection() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        let control = await mux.open(Handshake.controlChannel)
        await control.close()
        #expect(bridge.waitExit(), "the daemon should end the connection when channel 1 closes")
        await mux.close()
    }

    /// Open descriptors of a process (any pid we are allowed to inspect).
    static func openFDCount(_ pid: pid_t) -> Int {
        #if canImport(Darwin)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        return bytes <= 0 ? -1 : Int(bytes) / MemoryLayout<proc_fdinfo>.size
        #else
        return (try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/fd").count).map { $0 } ?? -1
        #endif
    }

    @Test func handshakeRejectsOtherMajor() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let bridge = try host.startBridge()
        try bridge.send(handshake: Handshake(protocolMajor: 2, appVersion: "x", role: .client))
        let reply = try #require(bridge.reply())
        #expect(reply.handshake == nil)
        #expect(reply.error?.contains("protocol") == true)
        #expect(bridge.waitExit())
        #expect(bridge.process.terminationStatus != 0)
    }

    @Test func idleDaemonUnder15MB() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        _ = try await bridge.ping(mux)
        let pid = try #require(host.daemonPID())
        await mux.close()
        bridge.closeInput()
        #expect(bridge.waitExit())
        // Wait for the daemon to notice the disconnect and enter the idle state (its marker file).
        let marker = host.versionDir.appendingPathComponent("idle")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let (rssKB, cpu0) = try Self.usage(pid)
        try await Task.sleep(for: .seconds(2))
        let (rssKB2, cpu1) = try Self.usage(pid)
        print("alloy-host idle: rss \(rssKB) KB / \(rssKB2) KB, cpu over 2 s: \((cpu1 - cpu0) * 10) ms")
        #if os(Linux)
        // The limit counts the daemon's own data; rss, file and private are only shown.
        let memory = try ProcRollup.read(pid: pid)
        print("alloy-host idle: \(memory.summary)")
        #expect(memory.anonymousKB < 15 * 1024, "idle: \(memory.summary)")
        #else
        #expect(rssKB2 < 15 * 1024)
        #endif
        #expect(cpu1 == cpu0)
    }

    /// Threads of a process (any pid we are allowed to inspect); -1 when it cannot be read.
    static func threadCount(_ pid: pid_t) -> Int {
        #if canImport(Darwin)
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size ? Int(info.pti_threadnum) : -1
        #else
        return (try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/task").count) ?? -1
        #endif
    }

    /// Resident KB and cumulative CPU time (ns) of a process.
    static func usage(_ pid: pid_t) throws -> (Int, UInt64) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-o", "rss=,time=", "-p", "\(pid)"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)  // EOF: ps is done
        let parts = text.split(separator: " ").map(String.init)
        let rss = Int(parts.first ?? "") ?? Int.max
        // `ps` time is [[dd-]hh:]mm:ss.cc; compare as centiseconds.
        let t = (parts.last ?? "").replacingOccurrences(of: ".", with: ":").split(separator: ":").compactMap { UInt64($0) }
        let cs = t.reduce(0) { $0 * 60 + $1 }
        return (rss, cs)
    }
}
