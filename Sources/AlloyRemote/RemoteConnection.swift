import AlloyCore
import AlloyRPC
import Foundation
import Observation

/// Where a `RemoteConnection` is.
public enum ConnectionState: Equatable, Sendable {
    case connecting
    case connected
    /// The link is down and attempt `attempt` (1-based) is waiting out its backoff or running.
    case reconnecting(attempt: Int)
    /// An error that retrying cannot fix (`authFailed`, `hostKey`, `unsupported`, `badAlias`, `versionMismatch`, `noServerProgram`). No timer runs;
    /// `retryNow()` starts over (the user fixed their key, say).
    case failed(SSHError)
    /// `stopServer()` is running. It ends in `.stopped(serverStopped: true)`, or in `.failed` when the host could not be reached
    /// (the server was not stopped). `retryNow()` does nothing meanwhile.
    case stopping
    /// Ended on purpose. `stop()` (the window closed) leaves `serverStopped: false`, final: `retryNow()` does nothing.
    /// `stopServer()` leaves `serverStopped: true`; `retryNow()` can connect again (a fresh daemon starts).
    case stopped(serverStopped: Bool)
}

extension ConnectionState {
    /// The case name only: no attempt number, no error text (safe for the public log).
    public var logName: String {
        switch self {
        case .connecting: "connecting"
        case .connected: "connected"
        case .reconnecting: "reconnecting"
        case .failed(let error): "failed(\(error.logName))"
        case .stopping: "stopping"
        case .stopped(let serverStopped): serverStopped ? "stopped(server)" : "stopped"
        }
    }
}

/// Something that says "the network may be back": the Mac woke, or the network path changed. Elements carry no data.
public protocol NetworkEvents: Sendable {
    func events() -> AsyncStream<Void>
}

/// The laptop-side manager of one remote window's connection: installs `alloy-host` if needed, opens the `SSHLink`, keeps one
/// `RemoteHost` for the window's lifetime and brings it back after a drop.
///
/// Reconnects. After a drop, attempt n waits 1, 2, 4, 8, 16, 30 s (30 s from then on), counted on `clock`. A network or wake
/// event, or `retryNow()`, starts an attempt at once and resets the backoff; triggers that arrive while one is pending make one
/// attempt. The backoff otherwise resets only after a link stayed up for 30 s, so a link that drops again at once keeps
/// backing off. A reconnect opens a new link and hands it to `host.replace(link:)`.
///
/// Idle cost. While connected nothing runs but waits on the link's `closed` stream and on the shared network events. A wake or
/// path change while connected sends one `ping` (3 s); if it goes unanswered the link is closed and the normal reconnect starts.
/// Timers exist only while reconnecting. The connection listens for network events only while it is connecting, connected or
/// reconnecting.
///
/// Generations. Every start, restart, `stop()` and `stopServer()` bumps `generation`. A task or attempt that finds its
/// generation stale does nothing more, and a link it opened is closed, so an old attempt can never bring a stopped connection
/// back.
@MainActor @Observable
public final class RemoteConnection {
    public private(set) var state: ConnectionState = .connecting
    /// Set when the first connect succeeds; the same instance for the connection's whole life.
    public private(set) var host: RemoteHost?
    /// Why the last attempt (install, open, replace) failed; nil once one connects.
    public private(set) var lastError: SSHError?
    /// Attempts that have failed in a row since the last connect (each sets `lastError`).
    public private(set) var failedAttempts = 0

    @ObservationIgnored private let target: SSHTarget
    @ObservationIgnored private let binaries: HostBinary.Lookup
    @ObservationIgnored private let clientID: UUID
    @ObservationIgnored private let clientName: String
    @ObservationIgnored private let clock: any AutosaveClock
    @ObservationIgnored private let network: any NetworkEvents
    @ObservationIgnored private let environment: @Sendable () -> [String: String?]
    @ObservationIgnored private let commandTimeout: Duration
    @ObservationIgnored private let probeTimeout: Duration

    @ObservationIgnored private var remoteBinary: String?
    @ObservationIgnored private var link: SSHLink?
    @ObservationIgnored private var connectedAt = 0.0
    @ObservationIgnored private var linkWatcher: Task<Void, Never>?
    @ObservationIgnored private var networkTask: Task<Void, Never>?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var firstTask: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var firstWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var started = false
    /// The very first `setState` (connecting, on `start()`) is logged although it equals the initial state.
    @ObservationIgnored private var loggedFirstState = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var retrying = false
    @ObservationIgnored private var firstPending = false
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var backoffIndex = 0
    /// The backoff wait. The reconnect loop holds this, not the connection, while it sleeps: a connection dropped while it is
    /// reconnecting is freed, and `deinit` ends the wait.
    @ObservationIgnored private let waiter = BackoffWait()
    @ObservationIgnored private var probeID = 0
    @ObservationIgnored private var stopGate: Gate<SSHLink>?
    /// Test hook: called with a freshly opened link just before it is handed to `host.replace(link:)`.
    @ObservationIgnored var beforeReplace: (@Sendable (SSHLink) async -> Void)?
    /// Attempts (install, open, replace) that have started and not yet ended. Tests wait on it.
    @ObservationIgnored private(set) var attemptsInFlight = 0
    /// Liveness probes (wake or path change while connected) that have ended. Tests wait on it.
    @ObservationIgnored private(set) var probesFinished = 0

    static let backoff: [Double] = [1, 2, 4, 8, 16, 30]
    /// How long a link must have stayed up before a drop starts the backoff over.
    static let stableAfter = 30.0
    static let stopServerDeadline = 15.0

    public convenience init(target: SSHTarget, binaries: @escaping HostBinary.Lookup, clientID: UUID, clientName: String,
                clock: any AutosaveClock = SystemAutosaveClock(), network: any NetworkEvents = SystemNetworkEvents()) {
        self.init(target: target, binaries: binaries, clientID: clientID, clientName: clientName, clock: clock, network: network,
                  environment: { [:] }, commandTimeout: .seconds(30), probeTimeout: .seconds(3))
    }

    /// Tests pass the fake ssh's environment (read at each attempt, so a test can change it between attempts), and one binary
    /// for every platform.
    convenience init(target: SSHTarget, localBinary: URL, clientID: UUID, clientName: String, clock: any AutosaveClock,
                     network: any NetworkEvents, environment: @escaping @Sendable () -> [String: String?], commandTimeout: Duration,
                     probeTimeout: Duration) {
        self.init(target: target, binaries: { _ in localBinary }, clientID: clientID, clientName: clientName, clock: clock,
                  network: network, environment: environment, commandTimeout: commandTimeout, probeTimeout: probeTimeout)
    }

    init(target: SSHTarget, binaries: @escaping HostBinary.Lookup, clientID: UUID, clientName: String, clock: any AutosaveClock,
         network: any NetworkEvents, environment: @escaping @Sendable () -> [String: String?], commandTimeout: Duration,
         probeTimeout: Duration) {
        self.target = target
        self.binaries = binaries
        self.clientID = clientID
        self.clientName = clientName
        self.clock = clock
        self.network = network
        self.environment = environment
        self.commandTimeout = commandTimeout
        self.probeTimeout = probeTimeout
    }

    deinit {
        loop?.cancel()
        firstTask?.cancel()
        networkTask?.cancel()
        linkWatcher?.cancel()
        probeTask?.cancel()
        waiter.cancel()
        if let link { Task { await link.close() } }
    }

    /// Errors that retrying cannot fix. Everything else (timeouts, unreachable, an ssh that exited, a refused bridge, a missing
    /// install after a reinstall attempt) retries with backoff.
    static func retries(_ error: SSHError) -> Bool {
        switch error {
        case .authFailed, .hostKey, .unsupported, .badAlias, .versionMismatch, .noServerProgram: false
        case .unreachable, .notInstalled, .bridgeRefused, .exited, .timedOut: true
        }
    }

    // MARK: - Public

    /// Installs `alloy-host` if needed, opens the link and says hello. Returns when connected, failed, stopped, or (for an error
    /// that retries) once the first attempt has failed and the reconnect loop has taken over. After `stop()` (even one before
    /// this call) it returns at once.
    public func start() async {
        guard !started else { return }
        started = true
        setState(.connecting)
        let g = generation
        firstTask = Task { [weak self] in await self?.firstConnect(g) }
        await withCheckedContinuation { firstWaiters.append($0) }
    }

    /// Tries again now: skips the backoff wait, and also starts over after a `.failed` or `.stopped(serverStopped: true)`.
    /// Does nothing during the first connect, while `stopServer()` runs, when connected, and after `stop()`.
    public func retryNow() {
        guard started else { return }
        switch state {
        case .reconnecting: if retrying { waiter.trigger() }
        case .failed, .stopped(serverStopped: true): restart()
        case .connecting, .connected, .stopping, .stopped(serverStopped: false): break
        }
    }

    /// The window is closing: closes the link, cancels everything (an attempt in flight included). The daemon keeps running and
    /// nothing restarts. Final, also when called before `start()`.
    public func stop() async {
        started = true
        let old = invalidate()
        setState(.stopped(serverStopped: false))
        await old?.close()
    }

    /// "Stop Server": asks the daemon to exit (over the live link, or over one opened just for this), closes the link, and ends
    /// in `.stopped(serverStopped: true)` with no reconnect. One 15 s budget covers opening the link and the stop call. State is
    /// `.stopping` meanwhile. If the host can't be reached, or it isn't certain that the daemon ended, the state becomes
    /// `.failed(...)` (no automatic reconnect: `retryNow()` starts over) and this throws; it never claims the server stopped when
    /// it may not have. A `stop()` during this wins and this returns quietly.
    public func stopServer() async throws {
        if case .stopped(serverStopped: false) = state { return }
        started = true
        let old = invalidate()
        setState(.stopping)
        let g = generation
        let deadline = clock.now + Self.stopServerDeadline
        var stopLink = old
        do {
            if stopLink == nil { stopLink = try await openForStop(deadline: deadline) }
            guard let stopLink else { return }
            guard g == generation else { await stopLink.close(); return }
            try await sendStop(on: stopLink, deadline: deadline)
            await stopLink.close()
        } catch {
            await stopLink?.close()
            guard g == generation else { return }
            let reason = (error as? SSHError) ?? .unreachable("couldn't reach the host to stop the server")
            setState(.failed(reason))
            throw reason
        }
        if g == generation { setState(.stopped(serverStopped: true)) }
    }

    private func sendStop(on link: SSHLink, deadline: Double) async throws {
        let budget = max(1, deadline - clock.now)
        do {
            let _: HostRPC.Empty = try await HostRPC.call(.stop, HostRPC.Empty(), on: link.rpc, timeout: .seconds(budget))
        } catch let error as JSONRPCError where error == .connectionClosed {
            // The connection ended before the answer. That is what an exiting daemon looks like, but so is a dead ssh: only
            // a clean end of the bridge (it exits 0 when the daemon closes its socket) counts as the daemon having ended.
            guard await Self.endedCleanly(link) else { throw SSHError.unreachable("couldn't confirm that the server stopped") }
        }
    }

    private static func endedCleanly(_ link: SSHLink) async -> Bool {
        let gate = Gate<Bool>()
        let reader = Task { for await reason in link.closed { gate.finish(.success(reason == nil)); return } }
        let timer = Task { try? await Task.sleep(for: .seconds(2)); gate.finish(.success(false)) }
        defer { reader.cancel(); timer.cancel() }
        return (try? await withCheckedThrowingContinuation { gate.install($0) }) ?? false
    }

    // MARK: - State and generations

    /// `backoff` is only for the log: the wait before the attempt that follows a drop.
    private func setState(_ new: ConnectionState, backoff: Double? = nil) {
        let old = state
        state = new
        // One line per change of state kind. A reconnect loop moving from attempt n to n+1 is not one (the loop logs that at debug).
        if old.logName != new.logName || !loggedFirstState {
            loggedFirstState = true
            let log = AlloyLog.logger(.remote)
            if old.logName == new.logName {
                log.notice("connection \(new.logName, privacy: .public): starting")
            } else if let backoff {
                log.notice("connection \(old.logName, privacy: .public) -> \(new.logName, privacy: .public), first attempt in \(Int(backoff), privacy: .public)s")
            } else if case .connected = new, attempts > 0 {
                log.notice("connection \(old.logName, privacy: .public) -> connected after \(self.attempts, privacy: .public) reconnect attempt(s)")
            } else {
                log.notice("connection \(old.logName, privacy: .public) -> \(new.logName, privacy: .public)")
            }
        }
        let wantsEvents: Bool
        switch new {
        case .connecting, .connected, .reconnecting: wantsEvents = started
        case .failed, .stopped, .stopping: wantsEvents = false
        }
        if wantsEvents, networkTask == nil {
            let events = network.events()
            networkTask = Task { [weak self] in
                for await _ in events { self?.networkEvent() }
            }
        } else if !wantsEvents, let task = networkTask {
            task.cancel()
            networkTask = nil
        }
    }

    /// Ends everything of the current generation; returns the link that was up.
    private func invalidate() -> SSHLink? {
        generation += 1
        loop?.cancel(); loop = nil
        firstTask?.cancel(); firstTask = nil
        probeTask?.cancel(); probeTask = nil
        linkWatcher?.cancel(); linkWatcher = nil
        networkTask?.cancel(); networkTask = nil
        retrying = false
        firstPending = false
        waiter.cancel()
        stopGate?.finish(.failure(CancellationError()))
        stopGate = nil
        resumeFirstWaiters()
        let old = link
        link = nil
        return old
    }

    private func resumeFirstWaiters() {
        let waiting = firstWaiters
        firstWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// A new run of the reconnect loop, starting with an immediate attempt.
    private func restart() {
        _ = invalidate()
        attempts = 0
        backoffIndex = 0
        waiter.trigger()
        firstPending = host == nil
        startRetryLoop(generation)
    }

    // MARK: - Attempts

    private enum Outcome { case connected, cancelled, fatal(SSHError), retry(SSHError) }

    private func firstConnect(_ g: Int) async {
        defer { if g == generation { resumeFirstWaiters() } }
        switch await attempt(g, firstConnect: true) {
        case .connected, .cancelled: break
        case .fatal(let error): if g == generation { setState(.failed(error)) }
        case .retry: if g == generation { startRetryLoop(g) }
        }
    }

    /// Install if needed and open a link. Not adopted yet.
    private func openLink(firstConnect: Bool) async throws -> SSHLink {
        let env = environment()
        var remote = remoteBinary
        if firstConnect || remote == nil {
            remote = try await HostInstaller.ensureInstalled(target, binaries: binaries, environment: env, commandTimeout: commandTimeout)
            remoteBinary = remote
        }
        do {
            return try await SSHLink.open(target, remoteBinary: remote ?? "", clientID: clientID, clientName: clientName, environment: env)
        } catch SSHError.notInstalled where !firstConnect {
            // The server lost its install (wiped, or never finished): put it back and try the open once more.
            let reinstalled = try await HostInstaller.ensureInstalled(target, binaries: binaries, environment: env,
                                                                      commandTimeout: commandTimeout)
            remoteBinary = reinstalled
            return try await SSHLink.open(target, remoteBinary: reinstalled, clientID: clientID, clientName: clientName, environment: env)
        }
    }

    private func attempt(_ g: Int, firstConnect: Bool) async -> Outcome {
        attemptsInFlight += 1
        defer { attemptsInFlight -= 1 }
        do {
            let opened = try await openLink(firstConnect: firstConnect)
            return await adopt(opened, generation: g)
        } catch {
            if g != generation || Task.isCancelled { return .cancelled }
            let reason = (error as? SSHError) ?? .exited(-1, String(describing: error))
            lastError = reason
            failedAttempts += 1
            return Self.retries(reason) ? .retry(reason) : .fatal(reason)
        }
    }

    private func adopt(_ opened: SSHLink, generation g: Int) async -> Outcome {
        if g != generation || Task.isCancelled { await opened.close(); return .cancelled }
        do {
            if let host {
                await beforeReplace?(opened)
                try await host.replace(link: opened)
            } else {
                host = RemoteHost(target: target, link: opened)
            }
        } catch {
            // The link ended before the host took it (or the host refused it): this attempt failed.
            if !opened.isEnded { await opened.close() }
            guard g == generation else { return .cancelled }
            let reason = SSHError.unreachable("the new link ended before it could be used")
            lastError = reason
            failedAttempts += 1
            return .retry(reason)
        }
        if g != generation || Task.isCancelled { await opened.close(); return .cancelled }
        lastError = nil
        failedAttempts = 0
        link = opened
        connectedAt = clock.now
        waiter.clearPending()
        setState(.connected)
        linkWatcher = Task { [weak self] in
            for await reason in opened.closed {
                self?.linkEnded(opened, reason: reason)
                break
            }
        }
        return .connected
    }

    private func linkEnded(_ ended: SSHLink, reason: SSHError?) {
        guard link === ended else { return }
        let upFor = Int(clock.now - connectedAt)
        AlloyLog.logger(.remote).notice("link dropped: \(reason?.logName ?? "clean", privacy: .public), up for \(upFor, privacy: .public)s")
        link = nil
        linkWatcher = nil
        probeTask?.cancel(); probeTask = nil
        if let reason, !Self.retries(reason) {
            setState(.failed(reason))
            return
        }
        if clock.now - connectedAt >= Self.stableAfter {
            attempts = 0
            backoffIndex = 0
        }
        startRetryLoop(generation)
    }

    /// Opens a link only to send `stop`, before `deadline` on the clock. `stop()` ends the wait (and a link that arrives late is
    /// closed).
    private func openForStop(deadline: Double) async throws -> SSHLink {
        let first = remoteBinary == nil
        let gate = Gate<SSHLink>()
        stopGate = gate
        defer { stopGate = nil }
        let alias = target.alias
        let timer = Task { [clock] in
            do { try await clock.sleep(until: deadline) } catch { return }
            gate.finish(.failure(SSHError.timedOut("Couldn't reach \(alias) in time")))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SSHLink, Error>) in
            gate.install(continuation)
            Task {
                do {
                    let opened = try await self.openLink(firstConnect: first)
                    // The deadline passed, or stop() came, first: nobody wants this link.
                    if !gate.finish(.success(opened)) { await opened.close() }
                } catch {
                    gate.finish(.failure(error))
                }
            }
        }
    }

    // MARK: - Reconnect loop

    private enum LoopStep { case again, done }

    private func startRetryLoop(_ g: Int) {
        guard !retrying, g == generation else { return }
        retrying = true
        setState(firstPending ? .connecting : .reconnecting(attempt: attempts + 1), backoff: Self.backoff[min(backoffIndex, Self.backoff.count - 1)])
        let waiter = waiter, clock = clock
        // The loop re-acquires the connection weakly for each step and holds only the wait while it sleeps.
        loop = Task { [weak self] in
            while true {
                guard let delay = self?.beginIteration(g) else { return }
                let triggered = await waiter.wait(clock: clock, seconds: delay)
                guard let step = await self?.runAttempt(g, triggered: triggered), step == .again else { return }
            }
        }
    }

    /// The delay before the next attempt, or nil when this loop is stale.
    private func beginIteration(_ g: Int) -> Double? {
        guard g == generation, !Task.isCancelled else { return nil }
        attempts += 1
        setState(firstPending ? .connecting : .reconnecting(attempt: attempts))
        let delay = Self.backoff[min(backoffIndex, Self.backoff.count - 1)]
        backoffIndex += 1
        AlloyLog.logger(.remote).debug("reconnect attempt \(self.attempts, privacy: .public), next in \(delay, privacy: .public)s")
        return delay
    }

    private func runAttempt(_ g: Int, triggered: Bool) async -> LoopStep {
        guard g == generation, !Task.isCancelled else { return .done }
        if triggered { backoffIndex = 0 }
        let outcome = await attempt(g, firstConnect: host == nil && remoteBinary == nil)
        guard g == generation, !Task.isCancelled else { return .done }
        firstPending = false
        switch outcome {
        case .connected, .cancelled: retrying = false; return .done
        case .fatal(let error): retrying = false; setState(.failed(error)); return .done
        case .retry: return .again
        }
    }

    // MARK: - Network events

    /// A wake or a network change. Reconnecting: try now. Connected: the link may be dead without ssh having noticed, so ask
    /// the host once (`ping`); no answer closes the link and the normal reconnect follows, at once.
    private func networkEvent() {
        switch state {
        case .reconnecting: if retrying { waiter.trigger() }
        case .connected: probe()
        case .connecting, .failed, .stopped, .stopping: break
        }
    }

    private func probe() {
        guard probeTask == nil, let probed = link else { return }
        let timeout = probeTimeout
        probeID += 1
        let id = probeID
        probeTask = Task { [weak self] in
            let alive = await Self.ping(probed, timeout: timeout)
            guard let self, probeID == id else { return }
            probeTask = nil
            probesFinished += 1
            if !alive, link === probed, !Task.isCancelled {
                waiter.trigger()  // a wake should not wait out the first backoff
                await probed.close()
            }
        }
    }
}

extension RemoteConnection {
    /// One `ping` on `link`, answered within `timeout`.
    nonisolated static func ping(_ link: SSHLink, timeout: Duration) async -> Bool {
        do {
            let _: HostRPC.Empty = try await HostRPC.call(.ping, HostRPC.Empty(), on: link.rpc, timeout: timeout)
            return true
        } catch { return false }
    }

    /// While connected, asks the host once whether the link still works: a `ping` with the probe timeout (3 s), as a wake
    /// does. No answer closes the link, and the normal reconnect follows at once. True when the host answered; false when it
    /// did not, or the connection was not connected.
    public func probeLink() async -> Bool {
        guard state == .connected, let probed = link else { return false }
        let alive = await Self.ping(probed, timeout: probeTimeout)
        if !alive, link === probed, !Task.isCancelled {
            waiter.trigger()
            await probed.close()
        }
        return alive
    }
}

/// The reconnect loop's wait: a timer on the clock that a trigger cuts short. A trigger with no wait in progress is kept for the
/// next wait (one, however many arrive).
private final class BackoffWait: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var pending = false
    private var id = 0

    func trigger() {
        let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            if let continuation { self.continuation = nil; return continuation }
            pending = true
            return nil
        }
        waiting?.resume(returning: true)
    }

    /// Ends a wait in progress and forgets any pending trigger.
    func cancel() {
        let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            pending = false
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: true)
    }

    func clearPending() { lock.withLock { pending = false } }

    /// True when a trigger ended it, false when the time did.
    func wait(clock: any AutosaveClock, seconds: Double) async -> Bool {
        let mine = lock.withLock { () -> Int? in
            if pending { pending = false; return nil }
            id += 1
            return id
        }
        guard let mine else { return true }
        let deadline = clock.now + seconds
        let timer = Task { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            self?.timeout(mine)
        }
        let triggered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let early = lock.withLock { () -> Bool in
                if pending { pending = false; return true }
                self.continuation = continuation
                return false
            }
            if early { continuation.resume(returning: true) }
        }
        timer.cancel()
        return triggered
    }

    private func timeout(_ mine: Int) {
        let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard id == mine, let continuation else { return nil }
            self.continuation = nil
            return continuation
        }
        waiting?.resume(returning: false)
    }
}

/// Resumes one continuation once, with whichever result comes first.
private final class Gate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var early: Result<T, Error>?
    private var done = false

    func install(_ continuation: CheckedContinuation<T, Error>) {
        let ready = lock.withLock { () -> Result<T, Error>? in
            if let early { return early }
            self.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(with: ready) }
    }

    /// True when this result was the one taken.
    @discardableResult func finish(_ result: Result<T, Error>) -> Bool {
        let (won, continuation) = lock.withLock { () -> (Bool, CheckedContinuation<T, Error>?) in
            if done { return (false, nil) }
            done = true
            if let continuation { self.continuation = nil; return (true, continuation) }
            early = result
            return (true, nil)
        }
        continuation?.resume(with: result)
        return won
    }
}
