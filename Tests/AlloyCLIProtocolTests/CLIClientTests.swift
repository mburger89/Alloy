import Foundation
import Testing
@testable import AlloyCLIProtocol

/// Delivers canned replies immediately: no real time passes.
final class FakeTransport: CLITransport, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var posted: [(name: String, payload: String)] = []
    /// Called on every post; returns payloads to make available for later waits, by name.
    var onPost: (@Sendable (String, String, FakeTransport) -> Void)?
    private var inbox: [String: [String]] = [:]

    func deliver(_ name: String, _ payload: String) {
        lock.lock(); inbox[name, default: []].append(payload); lock.unlock()
    }
    func post(name: String, payload: String) {
        lock.lock(); posted.append((name, payload)); lock.unlock()
        onPost?(name, payload, self)
    }
    func wait(name: String, timeout: Duration, matching: @Sendable (String) -> Bool) async -> String? {
        lock.withLock { inbox[name]?.first(where: matching) }
    }
}

/// Runs a throwing step inside a transport or launcher callback, which cannot throw: an error fails the test and gives nil.
private func recorded<T>(_ step: () throws -> T, sourceLocation: SourceLocation = #_sourceLocation) -> T? {
    do { return try step() } catch {
        Issue.record(error, sourceLocation: sourceLocation)
        return nil
    }
}

/// Counts pings under a lock (the transport's callback is `@Sendable`).
final class Rounds: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

final class FakeLauncher: CLIAppLauncher, @unchecked Sendable {
    var runningInstancePIDs: [Int32] = []
    var failure: String?
    struct Failure: Error, LocalizedError { let reason: String; var errorDescription: String? { reason } }
    private(set) var launches: [(environment: [String: String], newInstance: Bool)] = []
    var onLaunch: (@Sendable ([String: String]) -> Void)?
    private(set) var activated: [Int32] = []
    func activate(pid: Int32) async { activated.append(pid) }
    func launch(environment: [String: String], newInstance: Bool) async throws {
        launches.append((environment, newInstance))
        if let failure { throw Failure(reason: failure) }
        onLaunch?(environment)
    }
}

@Suite struct CLIClientTests {
    let names = CLIChannel.names(bundleID: CLIChannel.defaultBundleID)
    let request = CLIOpenRequest(id: UUID(), items: [CLIOpenItem(path: "/home/me/p/a.swift", line: 3, column: nil)])

    @Test func namesAreBundleScoped() {
        #expect(names.ping == "com.unicornlabs.Alloy.cli.ping")
        #expect(names.pong == "com.unicornlabs.Alloy.cli.pong")
        #expect(names.open == "com.unicornlabs.Alloy.cli.open")
        #expect(names.opened == "com.unicornlabs.Alloy.cli.opened")
    }

    @Test func requestRoundTrips() throws {
        let json = try request.encode()
        #expect(try CLIOpenRequest.decode(json) == request)
        let outcome = try CLIAck(id: request.id, outcome: .refused("no")).encode()
        #expect(try CLIAck.decode(outcome).outcome == .refused("no"))
    }

    @Test func twoPongsTargetsOldest() async throws {
        let t = FakeTransport(), l = FakeLauncher()
        let req = request, n = names
        t.onPost = { name, payload, t in
            if name == n.ping {
                guard let nonce = recorded({ try CLIPing.decode(payload).nonce }) else { return }
                if let reply = recorded({ try CLIPong(nonce: nonce, pid: 50, launched: 200).encode() }) { t.deliver(n.pong, reply) }
                if let reply = recorded({ try CLIPong(nonce: nonce, pid: 70, launched: 100).encode() }) { t.deliver(n.pong, reply) }
                if let reply = recorded({ try CLIPong(nonce: nonce, pid: 60, launched: 100).encode() }) { t.deliver(n.pong, reply) }
            } else if name == n.open {
                if let reply = recorded({ try CLIAck(id: req.id, outcome: .opened).encode() }) { t.deliver(n.opened, reply) }
            }
        }
        let result = await CLIClient(transport: t, launcher: l).run(request)
        #expect(result == .opened)
        let opens = t.posted.filter { $0.name == names.open }
        #expect(opens.count == 1)
        #expect(l.activated == [60], "after the ack the command asks LaunchServices to activate the target")
        let targeted = try CLITargetedOpen.decode(opens[0].payload)
        #expect(targeted.target == 60)
        #expect(targeted.request == request)
        #expect(l.launches.isEmpty)
    }

    @Test func noPongLaunchesWithEnvironment() async throws {
        let t = FakeTransport(), l = FakeLauncher()
        let req = request, n = names
        l.onLaunch = { _ in if let reply = recorded({ try CLIAck(id: req.id, outcome: .opened).encode() }) { t.deliver(n.opened, reply) } }
        let result = await CLIClient(transport: t, launcher: l).run(request)
        #expect(result == .opened)
        #expect(l.launches.count == 1)
        #expect(l.launches[0].newInstance == false)
        #expect(l.activated.isEmpty, "a launch activates the app itself")
        let json = try #require(l.launches[0].environment[CLIChannel.requestEnvironmentKey])
        #expect(try CLIOpenRequest.decode(json) == request)
    }

    @Test func aColdLaunchCarriesTheCallersDataDirOnlyWhenSet() async throws {
        for (env, expected) in [(["ALLOY_DATA_DIR": "/home/me/d", "HOME": "/home/me"], true), (["HOME": "/home/me"], false)] {
            let t = FakeTransport(), l = FakeLauncher()
            _ = await CLIClient(transport: t, launcher: l, environment: env).run(request)
            let launched = try #require(l.launches.first).environment
            if expected {
                #expect(launched["ALLOY_DATA_DIR"] == "/home/me/d")
                #expect(Set(launched.keys) == [CLIChannel.requestEnvironmentKey, "ALLOY_DATA_DIR"])
            } else {
                #expect(Set(launched.keys) == [CLIChannel.requestEnvironmentKey])
            }
        }
    }

    @Test func launcherErrorIsLaunchFailedNotNoAnswer() async {
        let t = FakeTransport(), l = FakeLauncher()
        l.failure = "bundle is damaged"
        #expect(await CLIClient(transport: t, launcher: l).run(request) == .launchFailed("bundle is damaged"))
    }

    @Test func refusalMapsThrough() async {
        let t = FakeTransport(), l = FakeLauncher()
        let req = request, n = names
        t.onPost = { name, payload, t in
            if name == n.ping {
                guard let nonce = recorded({ try CLIPing.decode(payload).nonce }) else { return }
                if let reply = recorded({ try CLIPong(nonce: nonce, pid: 1, launched: 1).encode() }) { t.deliver(n.pong, reply) }
            } else if name == n.open {
                if let reply = recorded({ try CLIAck(id: req.id, outcome: .refused("Alloy is quitting")).encode() }) { t.deliver(n.opened, reply) }
            }
        }
        #expect(await CLIClient(transport: t, launcher: l).run(request) == .refused("Alloy is quitting"))
        #expect(l.activated == [1], "a refusal from a warm target still brings it forward")
    }

    @Test func noAckIsNoAnswer() async {
        let t = FakeTransport(), l = FakeLauncher()
        let n = names
        t.onPost = { name, payload, t in
            if name == n.ping {
                guard let nonce = recorded({ try CLIPing.decode(payload).nonce }) else { return }
                if let reply = recorded({ try CLIPong(nonce: nonce, pid: 1, launched: 1).encode() }) { t.deliver(n.pong, reply) }
            }
        }
        #expect(await CLIClient(transport: t, launcher: l).run(request) == .noAnswer)
    }

    @Test func noAckAfterALaunchIsStillStartingAndWaitsLonger() async {
        let t = FakeTransport(), l = FakeLauncher()
        #expect(await CLIClient(transport: t, launcher: l).run(request) == .stillStarting)
        #expect(l.launches.count == 1)
    }

    /// A transport that records the timeouts it was asked to wait.
    private final class TimeoutTransport: CLITransport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(String, Duration)] = []
        var timeouts: [(String, Duration)] { lock.withLock { seen } }
        func post(name: String, payload: String) {}
        func wait(name: String, timeout: Duration, matching: @Sendable (String) -> Bool) async -> String? {
            lock.withLock { seen.append((name, timeout)) }
            return nil
        }
    }

    @Test func theAckWaitIsLongerAfterALaunchThanForAWarmOpen() async {
        let names = CLIChannel.names(bundleID: CLIChannel.defaultBundleID)
        let cold = TimeoutTransport()
        _ = await CLIClient(transport: cold, launcher: FakeLauncher(), pongWindow: .milliseconds(1)).run(request)
        #expect(cold.timeouts.last(where: { $0.0 == names.opened })?.1 == .seconds(60))
        #expect(CLIClient(transport: cold, launcher: FakeLauncher()).ackTimeout == .seconds(15))
    }

    @Test func pongForOtherNonceIsIgnored() async {
        let t = FakeTransport(), l = FakeLauncher()
        let n = names
        t.onPost = { name, _, t in
            if name == n.ping {
                if let reply = recorded({ try CLIPong(nonce: "someone-else", pid: 1, launched: 1).encode() }) { t.deliver(n.pong, reply) }
            }
        }
        _ = await CLIClient(transport: t, launcher: l).run(request)
        #expect(!t.posted.contains { $0.name == names.open })
        #expect(l.launches.count == 1)
    }

    @Test func ackForOtherRequestIsIgnored() async {
        let t = FakeTransport(), l = FakeLauncher()
        let n = names
        t.onPost = { name, payload, t in
            if name == n.ping {
                guard let nonce = recorded({ try CLIPing.decode(payload).nonce }) else { return }
                if let reply = recorded({ try CLIPong(nonce: nonce, pid: 1, launched: 1).encode() }) { t.deliver(n.pong, reply) }
            } else if name == n.open {
                if let reply = recorded({ try CLIAck(id: UUID(), outcome: .opened).encode() }) { t.deliver(n.opened, reply) }
            }
        }
        #expect(await CLIClient(transport: t, launcher: l).run(request) == .noAnswer)
    }

    // MARK: Discovery rounds (never a second main over a busy, starting or quitting one)

    /// A client with a short discovery deadline (a round takes no time with the fake transport; the loop sleeps 50 ms between rounds).
    private func client(_ t: FakeTransport, _ l: FakeLauncher) -> CLIClient {
        CLIClient(transport: t, launcher: l, discoveryTimeout: .milliseconds(400))
    }

    /// Wires pongs by round: `script(round, nonce)` returns the pongs to deliver; an open is acked.
    private func wire(_ t: FakeTransport, _ script: @escaping @Sendable (Int, String) -> [CLIPong]) {
        let req = request, n = names, rounds = Rounds()
        t.onPost = { name, payload, t in
            if name == n.ping {
                guard let nonce = recorded({ try CLIPing.decode(payload).nonce }) else { return }
                for pong in script(rounds.next(), nonce) { if let reply = recorded({ try pong.encode() }) { t.deliver(n.pong, reply) } }
            } else if name == n.open {
                if let reply = recorded({ try CLIAck(id: req.id, outcome: .opened).encode() }) { t.deliver(n.opened, reply) }
            }
        }
    }

    @Test func aBusyMainThatPongsInRoundThreeIsTargetedWithNoLaunch() async throws {
        let t = FakeTransport(), l = FakeLauncher()
        l.runningInstancePIDs = [100]
        wire(t) { round, nonce in round >= 3 ? [CLIPong(nonce: nonce, pid: 100, launched: 1)] : [] }
        #expect(await client(t, l).run(request) == .opened)
        #expect(l.launches.isEmpty)
        let opens = t.posted.filter { $0.name == names.open }
        #expect(try CLITargetedOpen.decode(try #require(opens.first).payload).target == 100)
        #expect(t.posted.filter { $0.name == names.ping }.count == 3)
    }

    @Test func aNewWindowPongPlusASilentBusyMainDoesNotLaunch() async throws {
        let t = FakeTransport(), l = FakeLauncher()
        l.runningInstancePIDs = [100, 200]
        wire(t) { round, nonce in
            var pongs = [CLIPong(nonce: nonce, pid: 200, launched: 5, answers: false)]
            if round >= 2 { pongs.append(CLIPong(nonce: nonce, pid: 100, launched: 1)) }
            return pongs
        }
        #expect(await client(t, l).run(request) == .opened)
        #expect(l.launches.isEmpty)
        let opens = t.posted.filter { $0.name == names.open }
        #expect(opens.count == 1)
        #expect(try CLITargetedOpen.decode(opens[0].payload).target == 100)
    }

    @Test func onlyNewWindowAndRemoteProcessesLaunchANewInstance() async throws {
        let t = FakeTransport(), l = FakeLauncher()
        l.runningInstancePIDs = [200, 300]
        let req = request, n = names
        l.onLaunch = { _ in if let reply = recorded({ try CLIAck(id: req.id, outcome: .opened).encode() }) { t.deliver(n.opened, reply) } }
        wire(t) { _, nonce in [CLIPong(nonce: nonce, pid: 200, launched: 5, answers: false),
                               CLIPong(nonce: nonce, pid: 300, launched: 6, answers: false)] }
        #expect(await client(t, l).run(request) == .opened)
        #expect(l.launches.count == 1)
        #expect(l.launches[0].newInstance == true)
    }

    @Test func nothingRunningLaunchesWithoutANewInstance() async {
        let t = FakeTransport(), l = FakeLauncher()
        _ = await client(t, l).run(request)
        #expect(l.launches.count == 1)
        #expect(l.launches[0].newInstance == false)
    }

    @Test func aQuittingInstanceUntilTheDeadlineIsRefused() async {
        let t = FakeTransport(), l = FakeLauncher()
        l.runningInstancePIDs = [100]
        wire(t) { _, nonce in [CLIPong(nonce: nonce, pid: 100, launched: 1, answers: false, quitting: true)] }
        #expect(await client(t, l).run(request) == .refused("Alloy is still quitting; try again in a moment"))
        #expect(l.launches.isEmpty)
    }

    @Test func aSilentInstanceUntilTheDeadlineIsNoAnswerAndLaunchesNothing() async {
        let t = FakeTransport(), l = FakeLauncher()
        l.runningInstancePIDs = [100]
        #expect(await client(t, l).run(request) == .noAnswer)
        #expect(l.launches.isEmpty)
    }

    @Test func aQuittingInstanceThatExitsMidLoopThenLaunches() async {
        let t = FakeTransport(), l = FakeLauncher()
        l.runningInstancePIDs = [100]
        let req = request, n = names, rounds = Rounds()
        l.onLaunch = { _ in if let reply = recorded({ try CLIAck(id: req.id, outcome: .opened).encode() }) { t.deliver(n.opened, reply) } }
        t.onPost = { name, payload, t in
            guard name == n.ping else { return }
            guard let nonce = recorded({ try CLIPing.decode(payload).nonce }) else { return }
            if rounds.next() == 1 {
                if let reply = recorded({ try CLIPong(nonce: nonce, pid: 100, launched: 1, answers: false, quitting: true).encode() }) { t.deliver(n.pong, reply) }
            } else {
                l.runningInstancePIDs = []
            }
        }
        #expect(await client(t, l).run(request) == .opened)
        #expect(l.launches.count == 1)
        #expect(l.launches[0].newInstance == false)
    }
}
