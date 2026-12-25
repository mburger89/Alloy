#if canImport(OSLog)  // macOS only: reads the unified log (OSLogStore, `log show`)
import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyTestSupport
import Foundation
import OSLog
import Testing

/// The remote layer's entries in the unified log (Task L2). The laptop side is read in-process with `OSLogStore`; the daemon
/// is a separate process, so its entries are read with `log show` filtered to its pid.
@Suite(.serialized) struct RemoteLoggingTests {
    /// `dev.alloy` entries of this process since `start`.
    struct Entry: Sendable {
        var category: String
        var composedMessage: String
        var level: OSLogEntryLog.Level
        var date: Date
    }

    static func entries(since start: Date) throws -> [Entry] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let predicate = NSPredicate(format: "subsystem == %@", AlloyLog.subsystem)
        return try store.getEntries(at: store.position(date: start), matching: predicate).compactMap { $0 as? OSLogEntryLog }
            .map { Entry(category: $0.category, composedMessage: $0.composedMessage, level: $0.level, date: $0.date) }
            .filter { $0.date >= start }  // `position(date:)` is only approximate: earlier tests' entries can come with it
    }

    /// Polls until `condition` holds for the entries since `start` (the store lags a call by a second or two).
    static func waitForEntries(since start: Date, _ condition: @Sendable ([Entry]) -> Bool) async throws -> [Entry] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while true {
            let all = try entries(since: start)
            if condition(all) || ContinuousClock.now >= deadline { return all }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    static func has(_ entries: [Entry], category: String, _ text: String, level: OSLogEntryLog.Level? = nil) -> Bool {
        entries.contains { $0.category == category && $0.composedMessage.contains(text) && (level == nil || $0.level == level) }
    }

    @Test @MainActor func connectionStateChangesAreLogged() async throws {
        let start = Date()
        let rig = try ConnectionRig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        #expect(rig.connection.state == .connected)
        rig.ssh.set("FAKE_SSH_FAIL", "unreachable")
        try rig.killLink()
        #expect(await rig.waitSleeping())
        rig.ssh.set("FAKE_SSH_FAIL", nil)
        rig.clock.advance(by: 1)
        #expect(await rig.until { rig.connection.state == .connected })
        let all = try await Self.waitForEntries(since: start) {
            Self.has($0, category: "remote", "connecting -> connected after 1 reconnect attempt")
        }
        #expect(Self.has(all, category: "remote", "connection connecting -> connected"))
        #expect(Self.has(all, category: "remote", "link dropped"))
        #expect(Self.has(all, category: "remote", "connected -> reconnecting, first attempt in 1s", level: .notice))
        #expect(Self.has(all, category: "remote", "reconnecting -> connected after 1 reconnect attempt"))
        #expect(Self.has(all, category: "ssh", "ssh link up", level: .notice))
        // Once per state change: one line for the whole reconnecting stretch, however many attempts it took.
        let reconnects = all.filter { $0.category == "remote" && $0.composedMessage.contains("-> reconnecting") }
        #expect(reconnects.count == 1, Comment(rawValue: reconnects.map(\.composedMessage).joined(separator: " / ")))
        #expect(!all.contains { $0.composedMessage.contains(rig.alias) }, "the alias must never reach the log")
    }

    @Test @MainActor func linkFailureIsLoggedWithoutAlias() async throws {
        let start = Date()
        let rig = try ConnectionRig { $0.set("FAKE_SSH_FAIL", "auth") }
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        guard case .failed(.authFailed) = rig.connection.state else { Issue.record("state \(rig.connection.state)"); return }
        let all = try await Self.waitForEntries(since: start) { Self.has($0, category: "ssh", "host install failed: authFailed") }
        // The install probe is the first ssh call, so it is what fails here.
        #expect(Self.has(all, category: "ssh", "host install failed: authFailed", level: .error))
        #expect(Self.has(all, category: "remote", "-> failed(authFailed)"))
        let composed = all.map(\.composedMessage).joined(separator: "\n")
        #expect(!composed.contains(rig.alias), "the alias must be absent from the composed messages")
        #expect(!composed.contains("fake-host"), "no host name either")
    }

    /// The link itself (the install is done): an ssh that fails with a classified error is one `error` line, without the alias.
    @Test func sshLinkFailureIsClassifiedInTheLog() async throws {
        let start = Date()
        let ssh = try SSHFixture()
        defer { ssh.shutdown() }
        let remote = try await ssh.ensureInstalled()
        ssh.set("FAKE_SSH_FAIL", "auth")
        await #expect(throws: SSHError.self) { _ = try await ssh.connect(remoteBinary: remote) }
        let target = try ssh.target
        await #expect(throws: SSHError.self) {
            _ = try await SSHLink.open(target, remoteBinary: remote, clientID: UUID(), clientName: "Test Mac", environment: ssh.environment)
        }
        let all = try await Self.waitForEntries(since: start) { Self.has($0, category: "ssh", "ssh link failed: authFailed") }
        #expect(Self.has(all, category: "ssh", "ssh link failed: authFailed", level: .error))
        #expect(!all.contains { $0.composedMessage.contains(target.alias) })
    }

    @Test func acceptFailuresLogOncePerErrno() {
        var log = AcceptFailureLog()
        let fresh = log.recovered()
        let first = log.failed(EBADF), again = log.failed(EBADF), thirdTime = log.failed(EBADF), other = log.failed(ENOMEM)
        let recovered = log.recovered(), recoveredTwice = log.recovered()
        let next = log.failed(ENOMEM)
        #expect(!fresh)
        #expect(first == .error && again == .debug && thirdTime == .debug)
        #expect(other == .error)
        #expect(recovered && !recoveredTwice)
        #expect(next == .error, "a new run of failures logs again")
    }

    @Test func repeatedFailuresLogOncePerKind() {
        let key = "test:\(UUID().uuidString)"
        #expect(RemoteLogDedupe.changed(key, to: "unreachable"))
        #expect(!RemoteLogDedupe.changed(key, to: "unreachable"))
        #expect(RemoteLogDedupe.changed(key, to: "authFailed"))
        RemoteLogDedupe.clear(key)
        #expect(RemoteLogDedupe.changed(key, to: "authFailed"))
    }

    @Test func daemonLogsStartAndStop() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        _ = try await bridge.ping(mux)
        let pid = try #require(host.daemonPID())
        await mux.close()
        bridge.closeInput()
        #expect(bridge.waitExit())
        #expect(try host.run(["stop"]) == 0)
        #expect(await host.waitDead(pid))
        var text = ""
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline {
            text = try Self.logShow(pid: pid)
            if text.contains("daemon stopping") { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        #expect(text.contains("daemon started: version"), Comment(rawValue: text))
        #expect(text.contains("connection 1 opened"))
        #expect(text.contains("connection 1 closed: clean"))
        #expect(text.contains("daemon stopping: stop requested, exit code 0"))
        #expect(!text.contains(host.home.url.path), "the home path must not be logged")
    }

    static func logShow(pid: pid_t) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["show", "--predicate", "subsystem == \"dev.alloy\" AND processIdentifier == \(pid)", "--last", "2m",
                       "--style", "compact", "--info", "--debug"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()  // EOF: log is done
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// `RemoteConnectionTests.Rig` under a name of its own, so this suite does not depend on that suite's nesting.
typealias ConnectionRig = RemoteConnectionTests.Rig
#endif
