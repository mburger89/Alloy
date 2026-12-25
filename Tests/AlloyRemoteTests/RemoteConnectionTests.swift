import AlloyCore
@testable import AlloyRemote
import AlloyTestSupport
import Foundation
import Testing

/// A clock the test advances by hand: `sleep(until:)` suspends until `advance` reaches the deadline. It records the delay each
/// sleep asked for, so a test reads the backoff sequence without waiting for it.
final class ManualClock: AutosaveClock, @unchecked Sendable {
    private struct Sleeper { let id: Int; let deadline: Double; let continuation: CheckedContinuation<Void, Error> }
    private let lock = NSLock()
    private var time = 1000.0
    private var sleepers: [Sleeper] = []
    private var nextID = 0
    private var delays: [Double] = []

    var now: Double { lock.withLock { time } }
    /// The delay each `sleep(until:)` asked for, in order.
    var requested: [Double] { lock.withLock { delays } }
    var sleeping: Int { lock.withLock { sleepers.count } }

    func sleep(until deadline: Double) async throws {
        let id = lock.withLock { () -> Int in nextID += 1; return nextID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let ready = lock.withLock { () -> Bool in
                    delays.append(deadline - time)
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

final class FakeNetwork: NetworkEvents, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// Subscriptions that are still listening.
    var active: Int { lock.withLock { continuations.count } }
    func events() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        lock.withLock { continuations[id] = continuation }
        continuation.onTermination = { [weak self] _ in _ = self?.lock.withLock { self?.continuations.removeValue(forKey: id) } }
        return stream
    }
    func send() { for c in lock.withLock({ Array(continuations.values) }) { c.yield() } }
}

@MainActor
@Suite(.serialized) struct RemoteConnectionTests {
    @MainActor final class Rig {
        let ssh: SSHFixture
        let clock = ManualClock()
        let network = FakeNetwork()
        private var storedConnection: RemoteConnection?
        var connection: RemoteConnection {
            guard let storedConnection else { preconditionFailure("the connection was discarded") }
            return storedConnection
        }
        /// Unique per rig: `HostInstaller` shares one install among callers of the same alias, and an abandoned one (a test that
        /// stopped a connection mid-install) must not be joined by the next test.
        let alias = "fake-\(UUID().uuidString.prefix(8))"

        init(_ configure: (SSHFixture) -> Void = { _ in }) throws {
            ssh = try SSHFixture()
            configure(ssh)
            let fixture = ssh
            storedConnection = RemoteConnection(
                target: try SSHTarget(alias), localBinary: ssh.binary, clientID: UUID(), clientName: "Test Mac", clock: clock, network: network,
                environment: { fixture.environment }, commandTimeout: .seconds(30), probeTimeout: .milliseconds(500))
        }

        /// Drops the only reference to the connection.
        func discardConnection() { storedConnection = nil }

        var bridgeCount: Int { ssh.sshCommands.filter { $0.hasSuffix("bridge") }.count }

        var linkPID: pid_t? { ssh.pidFileValue }

        /// SIGKILL to the ssh child this rig's fixture started (the fake's pid; the remote command execs in place).
        func killLink() throws { kill(try #require(linkPID), SIGKILL) }

        func until(_ condition: @MainActor () -> Bool) async -> Bool {
            for _ in 0..<400 {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return false
        }

        func waitSleeping() async -> Bool { await until { clock.sleeping > 0 } }
        func waitIdle() async -> Bool { await until { connection.attemptsInFlight == 0 } }
    }

    @Test func connectsAndReportsConnected() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        #expect(rig.connection.state == .connecting)
        #expect(rig.connection.host == nil)
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        #expect(rig.connection.state == .connected)
        let host = try #require(rig.connection.host)
        #expect(host.id == .remote(alias: rig.alias))
        #expect(rig.clock.requested.isEmpty, "a connected link runs no timers")
        #expect(rig.network.active == 1)
        await rig.connection.stop()
        #expect(rig.connection.state == .stopped(serverStopped: false))
        #expect(await rig.until { rig.network.active == 0 })
    }

    @Test func dropTriggersBackoffSequence() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        let host = try #require(rig.connection.host)
        rig.ssh.set("FAKE_SSH_FAIL", "unreachable")
        try rig.killLink()
        for (index, delay) in [1.0, 2, 4, 8, 16, 30, 30, 30].enumerated() {
            #expect(await rig.waitSleeping())
            #expect(rig.clock.requested.count == index + 1)
            #expect(rig.connection.state == .reconnecting(attempt: index + 1))
            #expect(rig.clock.requested.last == delay)
            rig.clock.advance(by: delay)
            // The attempt fails, and the next wait starts.
            if index < 7 { #expect(await rig.until { rig.clock.requested.count == index + 2 }) }
        }
        rig.ssh.set("FAKE_SSH_FAIL", nil)
        #expect(await rig.until { rig.connection.state == .connected })
        #expect(rig.connection.host === host, "the same host across reconnects")
        #expect(rig.clock.requested == [1, 2, 4, 8, 16, 30, 30, 30])
    }

    @Test func backoffContinuesAfterShortLivedLink() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        try rig.killLink()
        #expect(await rig.waitSleeping())
        rig.clock.advance(by: 1)
        #expect(await rig.until { rig.connection.state == .connected })
        // Up for 1 s only: the next drop waits 2 s, not 1.
        try rig.killLink()
        #expect(await rig.until { rig.clock.requested.count == 2 })
        #expect(rig.clock.requested == [1, 2])
        rig.clock.advance(by: 2)
        #expect(await rig.until { rig.connection.state == .connected })
        // Up for more than 30 s: the backoff starts over.
        rig.clock.advance(by: 31)
        try rig.killLink()
        #expect(await rig.until { rig.clock.requested.count == 3 })
        #expect(rig.clock.requested == [1, 2, 1])
    }

    @Test func wakeEventRetriesImmediately() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        rig.ssh.set("FAKE_SSH_FAIL", "unreachable")
        try rig.killLink()
        #expect(await rig.waitSleeping())
        rig.ssh.set("FAKE_SSH_FAIL", nil)
        // A burst of events makes one attempt, and the clock never moves.
        rig.network.send(); rig.network.send(); rig.network.send()
        #expect(await rig.until { rig.connection.state == .connected })
        #expect(rig.clock.requested == [1])
        #expect(rig.bridgeCount == 2)
    }

    @Test func eventWhileConnectedPingsAndKeepsTheLink() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        rig.network.send()
        #expect(await rig.until { rig.connection.probesFinished == 1 })
        #expect(rig.connection.state == .connected)
        #expect(rig.bridgeCount == 1 && rig.clock.requested.isEmpty)
    }

    @Test func eventWhileConnectedClosesAHungLinkAndReconnectsAtOnce() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        let pid = try #require(rig.linkPID)
        kill(pid, SIGSTOP)  // the link is silent now, as after a sleep; ssh has not noticed
        defer { kill(pid, SIGCONT); kill(pid, SIGKILL) }
        rig.network.send()
        // The probe gets no answer, closes the link, and the reconnect starts without waiting out a backoff.
        #expect(await rig.until { rig.bridgeCount == 2 && rig.connection.state == .connected })
        #expect(rig.clock.requested.isEmpty)
    }

    @Test func retryNowResetsBackoff() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        rig.ssh.set("FAKE_SSH_FAIL", "unreachable")
        try rig.killLink()
        #expect(await rig.waitSleeping())
        rig.clock.advance(by: 1)  // attempt 1 fails; next wait is 2 s
        #expect(await rig.until { rig.clock.requested.count == 2 })
        rig.connection.retryNow()  // attempt now; it fails; the wait starts over at 1 s
        #expect(await rig.until { rig.clock.requested.count == 3 })
        #expect(rig.clock.requested == [1, 2, 1])
    }

    @Test func staleTriggerDoesNotSkipTheNextBackoff() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        let gate = rig.ssh.fakeHome.file("gate")
        defer { FileManager.default.createFile(atPath: gate.path, contents: nil) }  // never leave a child waiting
        try rig.killLink()
        #expect(await rig.waitSleeping())
        rig.ssh.set("FAKE_SSH_GATE", gate.path)  // the next bridge waits for the file before it answers
        rig.clock.advance(by: 1)
        #expect(await rig.until { rig.connection.attemptsInFlight == 1 })
        rig.network.send()  // arrives while the attempt runs
        FileManager.default.createFile(atPath: gate.path, contents: nil)
        #expect(await rig.until { rig.connection.state == .connected })
        rig.ssh.set("FAKE_SSH_GATE", nil)
        let bridges = rig.bridgeCount
        rig.ssh.set("FAKE_SSH_FAIL", "unreachable")
        try rig.killLink()
        #expect(await rig.until { rig.clock.requested.count == 2 })
        #expect(rig.bridgeCount == bridges, "the old trigger must not start an attempt")
    }

    @Test func newLinkThatEndsBeforeReplaceFailsTheAttempt() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        let host = try #require(rig.connection.host)
        let ends = Ends()
        let ssh = rig.ssh
        rig.connection.beforeReplace = { link in
            guard ends.take() else { return }
            if let pid = ssh.pidFileValue { kill(pid, SIGKILL) }
            while !link.isEnded { try? await Task.sleep(for: .milliseconds(5)) }
        }
        try rig.killLink()
        #expect(await rig.waitSleeping())
        rig.clock.advance(by: 1)  // attempt 1: its link dies before the host takes it
        #expect(await rig.until { rig.clock.requested.count == 2 })
        #expect(rig.clock.requested == [1, 2])
        #expect(rig.connection.state == .reconnecting(attempt: 2))
        rig.clock.advance(by: 2)  // attempt 2 works
        #expect(await rig.until { rig.connection.state == .connected })
        #expect(rig.connection.host === host)
    }

    @Test func authFailureDoesNotRetry() async throws {
        let rig = try Rig { $0.set("FAKE_SSH_FAIL", "auth") }
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        guard case .failed(.authFailed) = rig.connection.state else { Issue.record("state \(rig.connection.state)"); return }
        // A failure that cannot heal does not listen for the network.
        #expect(await rig.until { rig.network.active == 0 })
        rig.network.send()
        #expect(rig.clock.requested.isEmpty && rig.clock.sleeping == 0)
        // The user fixed their key: retryNow connects.
        rig.ssh.set("FAKE_SSH_FAIL", nil)
        rig.connection.retryNow()
        #expect(await rig.until { rig.connection.state == .connected })
    }

    @Test func aServerWithNoProgramForItFailsOnceAndDoesNotRetry() async throws {
        let ssh = try SSHFixture()
        defer { ssh.shutdown() }
        ssh.set("FAKE_SSH_UNAME", "Linux x86_64")
        let clock = ManualClock(), network = FakeNetwork()
        let connection = RemoteConnection(
            target: try SSHTarget("fake-\(UUID().uuidString.prefix(8))"), binaries: { $0 == .macOSArm64 ? ssh.binary : nil }, clientID: UUID(),
            clientName: "Test Mac", clock: clock, network: network, environment: { ssh.environment }, commandTimeout: .seconds(30),
            probeTimeout: .milliseconds(500))
        await connection.start()
        defer { Task { await connection.stop() } }
        guard case .failed(.noServerProgram("Linux x86_64")) = connection.state else { Issue.record("state \(connection.state)"); return }
        #expect(clock.requested.isEmpty && clock.sleeping == 0, "no retry timer runs")
        #expect(ssh.sshCommands.count == 1, "only the probe reaches the server: \(ssh.sshCommands)")
    }

    @Test func hostKeyFailureDoesNotRetry() async throws {
        let rig = try Rig { $0.set("FAKE_SSH_FAIL", "hostkeychanged") }
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        guard case .failed(.hostKey) = rig.connection.state else { Issue.record("state \(rig.connection.state)"); return }
        #expect(rig.clock.requested.isEmpty)
    }

    @Test func unreachableAtFirstConnectRetries() async throws {
        let rig = try Rig { $0.set("FAKE_SSH_FAIL", "unreachable") }
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        #expect(rig.connection.host == nil)
        #expect(await rig.waitSleeping())
        #expect(rig.connection.state == .reconnecting(attempt: 1))
        rig.ssh.set("FAKE_SSH_FAIL", nil)
        rig.clock.advance(by: 1)
        #expect(await rig.until { rig.connection.state == .connected })
        #expect(rig.connection.host != nil)
    }

    @Test func retryNowAfterFirstConnectFailureShowsConnecting() async throws {
        let rig = try Rig { $0.set("FAKE_SSH_FAIL", "auth") }
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        rig.ssh.set("FAKE_SSH_FAIL", "unreachable")
        rig.connection.retryNow()
        #expect(rig.connection.state == .connecting)
        // The attempt fails (unreachable): from then on it is a reconnect.
        #expect(await rig.waitSleeping())
        #expect(rig.connection.state == .reconnecting(attempt: 2))
    }

    @Test func retryNowDuringFirstConnectDoesNothing() async throws {
        let rig = try Rig { $0.set("FAKE_SSH_SLEEP", "2") }
        defer { rig.ssh.shutdown() }
        let starting = Task { await rig.connection.start() }
        defer { starting.cancel() }
        #expect(await rig.until { rig.ssh.sshCommands.count == 1 })
        rig.connection.retryNow()
        #expect(rig.connection.state == .connecting)
        #expect(rig.ssh.sshCommands.count == 1)
        await rig.connection.stop()
        await starting.value
        #expect(await rig.waitIdle())
    }

    @Test func errorsThatNeverRetry() {
        for error in [SSHError.authFailed(""), .hostKey(""), .unsupported(""), .badAlias, .versionMismatch(""), .noServerProgram("Linux x86_64")] {
            #expect(!RemoteConnection.retries(error))
        }
        for error in [SSHError.timedOut(""), .unreachable(""), .exited(1, ""), .bridgeRefused(""), .notInstalled] {
            #expect(RemoteConnection.retries(error))
        }
    }

    @Test func resumeAfterGapRescans() async throws {
        let rig = try Rig { $0.set("ALLOY_HOST_WATCH_RING_CAP", "16384") }
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        let host = try #require(rig.connection.host)
        let tree = TempDir("rc-gap")
        let root = tree.url
        _ = try await host.attach(root: root)
        let batches = Batches()
        let consumer = Task { for await batch in host.changes(root: root).changes() { batches.add(batch) } }
        defer { consumer.cancel() }
        // The watch starts in the background after the consumer subscribes: touch files until one is seen.
        var warm = 0
        #expect(await rig.until {
            warm += 1
            FileManager.default.createFile(atPath: root.path + "/warm\(warm).txt", contents: nil)
            return batches.contains { $0.contains { $0.contains("/warm") } }
        })

        // Down: the reconnect waits on the manual clock while the server's ring overflows.
        rig.ssh.set("FAKE_SSH_FAIL", "unreachable")
        try rig.killLink()
        #expect(await rig.waitSleeping())
        let name = String(repeating: "g", count: 200)
        for i in 0..<160 { FileManager.default.createFile(atPath: root.path + "/\(name)\(i)", contents: nil) }
        try await Task.sleep(for: .seconds(1.5))  // the daemon's FSEvents latency
        rig.ssh.set("FAKE_SSH_FAIL", nil)
        batches.clear()
        rig.clock.advance(by: 1)
        #expect(await rig.until { rig.connection.state == .connected })
        #expect(await rig.until { batches.contains { $0 == [root.path + "/"] } }, "a rescan of the root after the gap")
    }

    @Test func stopDetachesButDaemonStaysUp() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        let pid = try #require(rig.ssh.host.daemonPID())
        await rig.connection.stop()
        #expect(rig.connection.state == .stopped(serverStopped: false))
        #expect(await rig.until { rig.network.active == 0 })
        #expect(HostFixture.alive(pid), "stop() never stops the daemon")
        rig.network.send()
        rig.connection.retryNow()
        #expect(rig.connection.state == .stopped(serverStopped: false), "stop() is final")
        #expect(rig.bridgeCount == 1 && rig.clock.requested.isEmpty)
    }

    @Test func stopBeforeStartIsFinal() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.stop()
        await rig.connection.start()  // returns at once
        #expect(rig.connection.state == .stopped(serverStopped: false))
        rig.connection.retryNow()
        #expect(rig.connection.state == .stopped(serverStopped: false))
        #expect(rig.ssh.sshCommands.isEmpty && rig.network.active == 0)
    }

    @Test func stopDuringFirstConnectCancelsIt() async throws {
        let rig = try Rig { $0.set("FAKE_SSH_SLEEP", "2") }
        defer { rig.ssh.shutdown() }
        let starting = Task { await rig.connection.start() }
        #expect(await rig.until { rig.ssh.sshCommands.count == 1 })
        await rig.connection.stop()
        await starting.value  // start() returns without waiting for ssh
        #expect(rig.connection.state == .stopped(serverStopped: false))
        // The abandoned attempt ends, and changes nothing.
        #expect(await rig.waitIdle())
        #expect(rig.connection.state == .stopped(serverStopped: false) && rig.connection.host == nil)
        #expect(rig.clock.requested.isEmpty && rig.ssh.sshCommands.count == 1)
    }

    @Test func stopDuringReconnectAttemptCancelsIt() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        rig.ssh.set("FAKE_SSH_SLEEP", "2")
        rig.ssh.set("FAKE_SSH_SLEEP_MATCH", "bridge")
        try rig.killLink()
        #expect(await rig.waitSleeping())
        rig.clock.advance(by: 1)
        #expect(await rig.until { rig.connection.attemptsInFlight == 1 })
        await rig.connection.stop()
        #expect(await rig.waitIdle())
        #expect(rig.connection.state == .stopped(serverStopped: false))
        #expect(rig.clock.sleeping == 0 && rig.clock.requested == [1])
    }

    @Test func stopServerEndsDaemon() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        let pid = try #require(rig.ssh.host.daemonPID())
        try await rig.connection.stopServer()
        #expect(await rig.ssh.host.waitDead(pid))
        #expect(rig.connection.state == .stopped(serverStopped: true))
        #expect(await rig.until { rig.network.active == 0 })
        rig.network.send()
        #expect(rig.bridgeCount == 1 && rig.clock.requested.isEmpty, "no reconnect after stopServer()")
    }

    @Test func stopServerDuringBackoffEndsCleanly() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        let pid = try #require(rig.ssh.host.daemonPID())
        try rig.killLink()
        #expect(await rig.waitSleeping())
        try await rig.connection.stopServer()  // opens one link just to say stop
        #expect(await rig.ssh.host.waitDead(pid))
        #expect(rig.connection.state == .stopped(serverStopped: true))
        let bridges = rig.bridgeCount
        // The reconnect timer is gone, and nothing reconnects.
        #expect(await rig.until { rig.clock.sleeping == 0 })
        rig.clock.advance(by: 60)
        rig.network.send()
        #expect(await rig.waitIdle())
        #expect(rig.bridgeCount == bridges)
        #expect(rig.connection.state == .stopped(serverStopped: true))
    }

    @Test func stopServerDuringFirstConnectThrowsWhenHostUnreachable() async throws {
        let rig = try Rig { $0.set("FAKE_SSH_SLEEP", "2") }
        defer { rig.ssh.shutdown() }
        let starting = Task { await rig.connection.start() }
        defer { starting.cancel() }
        #expect(await rig.until { rig.ssh.sshCommands.count == 1 })
        let stopping = Task { () -> Bool in
            do { try await rig.connection.stopServer(); return false } catch { return true }
        }
        #expect(await rig.until { rig.clock.sleeping == 1 })  // the 15 s budget
        #expect(rig.connection.state == .stopping)
        let commands = rig.ssh.sshCommands.count
        rig.connection.retryNow()  // must not start a loop
        #expect(rig.connection.state == .stopping)
        rig.clock.advance(by: 15)
        #expect(await stopping.value, "it must not claim the server stopped")
        await starting.value
        guard case .failed(.timedOut) = rig.connection.state else { Issue.record("state \(rig.connection.state)"); return }
        #expect(rig.clock.sleeping == 0 && rig.clock.requested == [15], "no reconnect after a failed stopServer()")
        #expect(rig.ssh.sshCommands.count <= commands + 1)  // at most the open it started
        await rig.connection.stop()
        #expect(await rig.waitIdle())
    }

    @Test func stopDuringStopServerOpenWins() async throws {
        let rig = try Rig { $0.set("FAKE_SSH_SLEEP", "2") }
        defer { rig.ssh.shutdown() }
        let starting = Task { await rig.connection.start() }
        defer { starting.cancel() }
        #expect(await rig.until { rig.ssh.sshCommands.count == 1 })
        let stopping = Task { try? await rig.connection.stopServer() }
        #expect(await rig.until { rig.clock.sleeping == 1 })
        await rig.connection.stop()
        await stopping.value  // returns at once, without waiting for the open or the 15 s
        #expect(rig.connection.state == .stopped(serverStopped: false))
        await starting.value
        #expect(await rig.waitIdle())
    }

    @Test func retryNowAfterStopServerStartsOneLoop() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        defer { Task { await rig.connection.stop() } }
        #expect(rig.connection.state == .connected)
        let pid = try #require(rig.ssh.host.daemonPID())
        try await rig.connection.stopServer()
        #expect(await rig.ssh.host.waitDead(pid))
        let bridges = rig.bridgeCount
        rig.connection.retryNow()
        rig.connection.retryNow()
        #expect(await rig.until { rig.connection.state == .connected })
        #expect(rig.bridgeCount == bridges + 1, "one attempt, one new daemon")
        #expect(rig.clock.requested.isEmpty)
    }

    @Test func droppingAReconnectingConnectionFreesIt() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        rig.ssh.set("FAKE_SSH_FAIL", "unreachable")
        try rig.killLink()
        #expect(await rig.waitSleeping())
        weak var weakConnection = rig.connection
        rig.discardConnection()
        #expect(await rig.until { weakConnection == nil }, "the reconnect loop must not keep the connection alive")
        #expect(await rig.until { rig.clock.sleeping == 0 })
        let bridges = rig.bridgeCount
        rig.clock.advance(by: 60)
        rig.network.send()
        #expect(await rig.until { rig.network.active == 0 })
        #expect(rig.bridgeCount == bridges, "no attempts after the connection is gone")
    }

    @Test func droppingTheConnectionClosesItsLink() async throws {
        let rig = try Rig()
        defer { rig.ssh.shutdown() }
        await rig.connection.start()
        let pid = try #require(rig.linkPID)
        weak var weakConnection = rig.connection
        rig.discardConnection()
        #expect(await rig.until { weakConnection == nil })
        #expect(await rig.until { kill(pid, 0) != 0 }, "the ssh child ends with the connection")
    }
}

/// True once, for the first caller.
final class Ends: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func take() -> Bool { lock.withLock { defer { used = true }; return !used } }
}

/// Watch batches seen so far.
final class Batches: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [[String]] = []
    func add(_ batch: [String]) { lock.withLock { all.append(batch) } }
    func clear() { lock.withLock { all = [] } }
    func contains(_ test: ([String]) -> Bool) -> Bool { lock.withLock { all.contains(where: test) } }
}
