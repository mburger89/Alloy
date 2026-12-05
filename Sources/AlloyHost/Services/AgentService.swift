import AlloyACP
import AlloyCore
import AlloyRemote
import Foundation

/// What `host.sessions` counts and `host.stopSessions` ends: a service that runs sessions of its own (agents here, ptys in the
/// pty service) registers one owner.
protocol SessionOwner: Sendable {
    /// Sessions running now.
    var runningSessions: Int { get }
    /// Ends every running session (waiting for them to be gone) and returns how many were running.
    func stopAllSessions() async -> Int
}

final class SessionOwners: @unchecked Sendable {
    private let owners = Locked<[any SessionOwner]>([])

    func register(_ owner: any SessionOwner) { owners.withLock { $0.append(owner) } }
    var count: Int { owners.withLock { $0 }.reduce(0) { $0 + $1.runningSessions } }

    func stopAll() async -> Int {
        let all = owners.withLock { $0 }
        return await withTaskGroup(of: Int.self) { group in
            for owner in all { group.addTask { await owner.stopAllSessions() } }
            return await group.reduce(0, +)
        }
    }
}

/// A start that is under way: placed in `AgentService.state.starting` at the very beginning of `agent.start`, before the launch files
/// and the login PATH are prepared, so `agent.stop` and `stopAllSessions` see a session that has no object yet. `cancelled` and
/// `registered` are guarded by the service's state lock; `wait()` returns once the start has returned or thrown (its cleanup done).
private final class StartGate: @unchecked Sendable {
    let root: String
    var cancelled = false
    var registered = false
    private let waiters = Locked<(done: Bool, list: [CheckedContinuation<Void, Never>])>((false, []))

    init(root: String) { self.root = root }

    func finish() {
        let list = waiters.withLock { w -> [CheckedContinuation<Void, Never>] in w.done = true; defer { w.list = [] }; return w.list }
        for c in list { c.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let done = waiters.withLock { w -> Bool in if !w.done { w.list.append(c) }; return w.done }
            if done { c.resume() }
        }
    }
}

/// `agent.start`, `agent.attach`, `agent.send`, `agent.stop`, `agent.list`, `host.sessions` and `host.stopSessions`.
///
/// A session belongs to the daemon (its `HostStream` is in the `StreamRegistry`), not to a connection: it keeps running when the
/// Mac sleeps or the link drops, and any attaching Mac that owns its root continues it. Starting one is refused unless the
/// caller owns `root` (`takenOver` when another client does, `notAttached` when nobody does); the other methods are refused as
/// `takenOver` once another client owns the session's root, like `stream.attach`.
///
/// Secrets: nothing here reads the Keychain or `AgentSecrets`; an ACP agent gets the plain variables the client sent and the
/// host's own logins. The session token is made by `HostLaunchFiles` and goes only into a 0600 file.
final class AgentService: HostService, SessionOwner, @unchecked Sendable {
    private let projects: Projects
    private let streams: StreamRegistry
    private let launchFiles: HostLaunchFiles
    private let pool: WorkerPool

    private struct State {
        var sessions: [UUID: HostAgentSession] = [:]
        var starting: [UUID: StartGate] = [:]
    }

    private let state = Locked(State())

    init(projects: Projects, streams: StreamRegistry, launchFiles: HostLaunchFiles = HostLaunchFiles(), pool: WorkerPool = Daemon.workers) {
        self.projects = projects
        self.streams = streams
        self.launchFiles = launchFiles
        self.pool = pool
        // A session whose stream left the registry (end acknowledged, dropped, idle) is released now, not at the next `agent.*` RPC.
        streams.addRemovalObserver { [weak self] _ in self?.prune() }
    }

    /// Sessions the service still holds (running, or ended and not yet pruned).
    var sessionCount: Int { state.withLock { $0.sessions.count } }

    /// Holds `session` as a started one (tests build sessions around a stub transport).
    func adopt(_ session: HostAgentSession) { state.withLock { $0.sessions[session.sessionID] = session } }

    // MARK: Registering

    func register(on router: RPCRouter) {
        router.register(.agentStart) { [self] (connection, p: HostRPC.AgentStartParams) -> HostRPC.AgentStartResult in
            try await start(p, from: connection)
        }
        router.register(.agentAttach) { [self] (connection, p: HostRPC.AgentSessionParams) -> HostRPC.AgentAttachResult in
            let session = try lookup(p.sessionID, from: connection)
            return HostRPC.AgentAttachResult(streamID: session.stream.id, epoch: session.stream.epoch,
                                             status: session.isRunning ? "running" : "exited", pending: session.pending)
        }
        router.register(.agentSend) { [self] (connection, p: HostRPC.AgentSendParams) -> HostRPC.Empty in
            try await lookup(p.sessionID, from: connection).send(p.message)
            return HostRPC.Empty()
        }
        router.register(.agentStop) { [self] (connection, p: HostRPC.AgentSessionParams) -> HostRPC.Empty in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            prune()
            // A start still preparing (no session object yet): cancel it and wait until its preparation is undone.
            var sawGate = false
            if let gate = state.withLock({ s in s.sessions[p.sessionID] == nil ? s.starting[p.sessionID] : nil }) {
                sawGate = true
                try projects.checkProcess(cwd: gate.root, from: connection)
                await Self.testHold("ALLOY_HOST_HOLD_AGENT_STOP_CHECK")
                // Checked and cancelled under one lock: a start that was admitted since (its session registered) is not cancelled here
                // but stopped below, through the session, whose `stop` waits for the start.
                let cancelled = state.withLock { s -> Bool in
                    guard s.starting[p.sessionID] === gate, !gate.registered else { return false }
                    gate.cancelled = true
                    return true
                }
                if cancelled {
                    await gate.wait()
                    return HostRPC.Empty()
                }
            }
            let session: HostAgentSession
            do { session = try lookup(p.sessionID, from: connection) } catch HostRPCError.unknownStream where sawGate {
                // The start this stop found was undone meanwhile (it failed, or another stop took it): there is nothing left to stop.
                return HostRPC.Empty()
            }
            await session.stop(timeout: .seconds(2))
            return HostRPC.Empty()
        }
        router.register(.agentWhileAway) { [self] (connection, p: HostRPC.WhileAwayParams) -> HostRPC.WhileAwayResult in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            try projects.checkProcess(cwd: p.root, from: connection)
            let log = whileAwayLog(root: Projects.resolve(Projects.normalize(p.root)))
            let after = max(0, p.after ?? 0), page = Self.whileAwayPageBytes
            return HostRPC.WhileAwayResult(entries: try await pool.run { log.entries(after: after, maxBytes: page) })
        }
        router.register(.agentWhileAwayClear) { [self] (connection, p: HostRPC.WhileAwayClearParams) -> HostRPC.Empty in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            try projects.checkProcess(cwd: p.root, from: connection)
            let log = whileAwayLog(root: Projects.resolve(Projects.normalize(p.root)))
            try await pool.run { try log.clear(through: p.through) }
            return HostRPC.Empty()
        }
        router.register(.agentList) { [self] (connection, p: HostRPC.AgentListParams) -> [HostRPC.AgentInfo] in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            try projects.checkProcess(cwd: p.root, from: connection)
            prune()
            let root = Projects.resolve(Projects.normalize(p.root))
            return state.withLock { $0.sessions.values }
                .filter { Projects.contains(root: root, path: $0.stream.root) }
                .map { HostRPC.AgentInfo(sessionID: $0.sessionID, streamID: $0.stream.id, epoch: $0.stream.epoch, running: $0.isRunning) }
                .sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        }
    }

    /// The project root of a running session (what `alloy-host mcp` and `hook` use to find the laptop), nil for any other.
    func sessionRoot(_ id: UUID) -> String? {
        state.withLock { $0.sessions[id] }.flatMap { $0.isRunning ? $0.stream.root : nil }
    }

    // MARK: SessionOwner

    var runningSessions: Int {
        state.withLock { s in s.sessions.values.filter(\.isRunning).count + s.starting.values.filter { !$0.registered }.count }
    }

    /// Ends every running session and every start still preparing. Starts are cancelled under the same lock that registers a session,
    /// so each start is either in the snapshot (registered: stopped here) or sees `cancelled` and registers nothing.
    func stopAllSessions() async -> Int {
        let (running, gates) = state.withLock { s -> ([HostAgentSession], [StartGate]) in
            let gates = Array(s.starting.values)
            for gate in gates { gate.cancelled = true }
            return (s.sessions.values.filter(\.isRunning), gates)
        }
        await withTaskGroup(of: Void.self) { group in
            for session in running { group.addTask { await session.stop(timeout: .seconds(2)) } }
            for gate in gates { group.addTask { await gate.wait() } }
        }
        let unregistered = state.withLock { _ in gates.filter { !$0.registered }.count }
        return running.count + unregistered
    }

    // MARK: Start

    private func start(_ p: HostRPC.AgentStartParams, from connection: HostConnection) async throws -> HostRPC.AgentStartResult {
        guard let identity = connection.identity else { throw JSONRPCErrors.invalid("hello first") }
        guard projects.isOwner(root: p.root, clientID: identity.clientID) else {
            try projects.checkProcess(cwd: p.root, from: connection)  // another client owns it: takenOver
            throw HostRPCError.notAttached
        }
        try Daemon.requireNotStopping()
        prune()
        // One session per id: a running one is returned as it is (a retried start); an ended one is replaced.
        let gate = StartGate(root: p.root)
        let claimed = state.withLock { s -> (existing: HostAgentSession?, claimed: Bool) in
            if let existing = s.sessions[p.sessionID], existing.isRunning { return (existing, false) }
            guard s.starting[p.sessionID] == nil else { return (nil, false) }
            s.starting[p.sessionID] = gate  // before any preparation: a stop from here on finds this start
            return (s.sessions.removeValue(forKey: p.sessionID), true)
        }
        if let existing = claimed.existing, !claimed.claimed {
            return HostRPC.AgentStartResult(streamID: existing.stream.id, epoch: existing.stream.epoch)
        }
        guard claimed.claimed else { throw JSONRPCErrors.invalid("session \(p.sessionID) is already starting") }
        defer {
            state.withLock { _ = $0.starting.removeValue(forKey: p.sessionID) }
            gate.finish()
        }
        // An ended stream is not dropped: a client that has not read its end item still gets the real exit status. Its end acknowledgement, or
        // the daemon's idle sweep (`dropEnded`), retires it. Only one that somehow still runs is ended here.
        if let old = claimed.existing, !old.stream.hasEnded { streams.drop(old.stream.id) }

        let id = p.sessionID
        let files = launchFiles
        var wroteFiles = false
        var acpFiles: HostACPFiles?
        do {
            let transport: any SessionTransport
            let root = Projects.resolve(Projects.normalize(p.root))
            switch p.backend {
            case .claude(var configuration, let tools):
                try Self.requireInside(configuration.projectDirectory.path, root: root)
                var paths = SessionLaunchFiles.Paths()
                if tools.mcp || tools.hooks {
                    paths = try await pool.run { try files.write(sessionID: id, mcp: tools.mcp, hooks: tools.hooks) }
                    wroteFiles = true
                }
                // The host's own files, never a path the client names.
                configuration.mcpConfigArgument = tools.mcp ? paths.mcpConfigPath : nil
                configuration.settingsArgument = tools.hooks ? paths.settingsPath : nil
                if tools.mcp, let guidance = tools.guidance, !guidance.isEmpty {
                    configuration.appendSystemPrompt = [configuration.appendSystemPrompt, guidance].compactMap { $0 }.joined(separator: "\n\n")
                }
                configuration.alloyTools = nil
                // The login PATH is this host's, whatever the client sent.
                configuration.loginPATH = try await pool.run { LocalProcesses().loginPATHBlocking() }
                transport = ClaudeProcess(configuration: configuration)
            case .acp(let launch, let tools):
                var configuration = launch.configuration()
                try Self.requireInside(configuration.projectDirectory.path, root: root)
                if tools.mcp {
                    _ = try await pool.run { try files.write(sessionID: id, mcp: false, hooks: false) }  // the token `alloy-host mcp` reads
                    wroteFiles = true
                    configuration.mcp = .stdio(name: "alloy", command: files.binary, args: ["mcp", "--session", id.uuidString.lowercased()])
                    if let guidance = tools.guidance, !guidance.isEmpty {
                        configuration.systemPrompt = [configuration.systemPrompt, guidance].compactMap { $0 }.joined(separator: "\n\n")
                    }
                }
                configuration.loginPATH = try await pool.run { LocalProcesses().loginPATHBlocking() }
                configuration.history = ACPHistory(directory: historyDirectory(root: root), sessionID: launch.sessionID,
                                                   fs: LocalFileSystem(), writable: nil)
                let files = HostACPFiles(sessionID: id, root: root, projects: projects, log: whileAwayLog(root: root))
                acpFiles = files
                configuration.fileService = files
                configuration.leadingContext = { [projects] in
                    await Self.leadingContext(sessionID: id, root: root, owner: { projects.ownerConnection(root: root) })
                }
                configuration.alloyTools = nil
                transport = ACPTransport(configuration: configuration)
            }

            await Self.testHold("ALLOY_HOST_HOLD_AGENT_PREP")
            // Stopped while it was preparing: nothing is registered; the catch below takes the launch files away.
            guard !state.withLock({ $0.starting[id]?.cancelled ?? true }) else { throw JSONRPCErrors.invalid("the session start was stopped") }
            // One item size for every stream, sized for the default window (a client with a smaller window is refused at attach, and is
            // told of no stream features in the hello).
            let stream = streams.create(kind: .agent, root: root, ringCap: Self.configuredRingCap(), maxItemBytes: HostStream.maxMessageItem)
            let session = HostAgentSession(sessionID: id, stream: stream, transport: transport) { [files, pool] in
                Task { try? await pool.run { files.remove(sessionID: id) } }
            }
            acpFiles?.bind(session: session)
            session.beforeTransportStart = Self.testStartHold()
            let startRun = session.beginStart()  // before the session is visible: a stop that finds it waits for this start
            // Registered only when no stop came while preparing (the same lock `stopAllSessions` cancels under).
            let admitted = state.withLock { s -> Bool in
                // Not once the daemon is stopping: its sweep of the sessions may have been taken already.
                guard s.starting[id]?.cancelled == false, !Daemon.isStopping else { return false }
                s.sessions[id] = session
                s.starting[id]?.registered = true
                return true
            }
            guard admitted else {
                await session.stop(timeout: .seconds(2))  // its start was begun: wait for it and end what it launched
                stream.end(status: -1, detail: "stopped")
                streams.drop(stream.id)
                throw JSONRPCErrors.invalid("the session start was stopped")
            }
            await Self.testHold("ALLOY_HOST_HOLD_AGENT_ADMITTED")
            do { try await startRun.value } catch {
                state.withLock { _ = $0.sessions.removeValue(forKey: id) }
                stream.end(status: -1, detail: "could not start")
                streams.drop(stream.id)
                throw error
            }
            return HostRPC.AgentStartResult(streamID: stream.id, epoch: stream.epoch)
        } catch {
            if wroteFiles { try? await pool.run { files.remove(sessionID: id) } }
            throw error
        }
    }

    /// The notice text the owner Mac adds to an ACP agent's next prompt: nil when detached or the Mac does not answer. The request is
    /// tagged with the root, so a takeover cancels it and it goes to the Mac that owns the root now (`ForwardRequest`); a lost or
    /// stale notice is harmless.
    static func leadingContext(sessionID: UUID, root: String, owner: () -> HostConnection?) async -> String? {
        let outcome: ForwardRequest.Outcome<HostRPC.AgentLeadingContextResult>? = try? await ForwardRequest.send(
            .agentLeadingContext, HostRPC.AgentLeadingContextParams(sessionID: sessionID), owner: owner, root: root,
            timeout: .seconds(2), busyBudget: .milliseconds(500))
        guard case .value(let reply)? = outcome else { return nil }
        return reply.text
    }

    /// Bytes of each agent stream's replay ring: `ReplayRing.agentCap`, or `ALLOY_HOST_AGENT_RING_CAP` (TEST ONLY: lets a test overflow
    /// it cheaply; the stream clamps it to at least 4096; values above the default are ignored).
    static func configuredRingCap() -> Int {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["ALLOY_HOST_AGENT_RING_CAP"], let bytes = Int(raw), (1 ... ReplayRing.agentCap).contains(bytes) {
            return bytes
        }
        #endif
        return ReplayRing.agentCap
    }

    /// TEST ONLY (debug builds): with `ALLOY_HOST_HOLD_AGENT_START=<file>` every agent start waits, before its process launches, until
    /// `<file>` exists, so a test can send `agent.stop` or `stop` while a session is still starting.
    static func testStartHold() -> (@Sendable () async -> Void)? {
        #if DEBUG
        guard let path = ProcessInfo.processInfo.environment["ALLOY_HOST_HOLD_AGENT_START"] else { return nil }
        return { while !FileManager.default.fileExists(atPath: path) { try? await Task.sleep(for: .milliseconds(20)) } }
        #else
        return nil
        #endif
    }

    /// TEST ONLY (debug builds): waits until the file named by the environment variable `name` exists (no wait when it is not set).
    /// `ALLOY_HOST_HOLD_AGENT_PREP` holds a start after its launch files are written and before its session exists;
    /// `ALLOY_HOST_HOLD_AGENT_ADMITTED` holds a start after its session registered, so its gate is still in place;
    /// `ALLOY_HOST_HOLD_AGENT_STOP_CHECK` holds `agent.stop` between finding a starting gate and cancelling it.
    /// Each creates `<file>.reached` when its hold begins.
    static func testHold(_ name: String) async {
        #if DEBUG
        guard let path = ProcessInfo.processInfo.environment[name] else { return }
        // `<path>.reached` says the hold was entered, so a test waits for that instead of a pause.
        FileManager.default.createFile(atPath: path + ".reached", contents: Data())
        while !FileManager.default.fileExists(atPath: path) { try? await Task.sleep(for: .milliseconds(20)) }
        #endif
    }

    /// A session's working directory must be the project or inside it, so an agent never starts elsewhere on the caller's say-so.
    private static func requireInside(_ directory: String, root: String) throws {
        guard Projects.contains(root: root, path: Projects.resolve(Projects.normalize(directory))) else {
            throw JSONRPCErrors.invalid("the working directory is outside the project root")
        }
    }

    /// The while-away log of the project whose real root is `root`.
    private func whileAwayLog(root: String) -> WhileAwayLog { projects.whileAwayLog(root: root) }

    /// The most one `agent.whileAway` answer carries (`WhileAwayLog.batchBytes`). TEST ONLY (debug builds, with test hooks):
    /// `ALLOY_HOST_TEST_WHILE_AWAY_PAGE` names a smaller page, so a test can make a log of several pages from a few writes.
    private static var whileAwayPageBytes: Int {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["ALLOY_HOST_TEST_HOOKS"] == "1", let named = env["ALLOY_HOST_TEST_WHILE_AWAY_PAGE"].flatMap(Int.init), named > 0 { return named }
        #endif
        return WhileAwayLog.batchBytes
    }

    private func historyDirectory(root: String) -> URL {
        URL.hostPath(projects.storeRoot, isDirectory: true)
            .appendingHostPath(ProjectStoreKey.of(root: root), isDirectory: true)
            .appendingHostPath("acp-history", isDirectory: true)
    }

    // MARK: Lookup

    private func lookup(_ id: UUID, from connection: HostConnection) throws -> HostAgentSession {
        guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
        prune()
        guard let session = state.withLock({ $0.sessions[id] }) else { throw HostRPCError.unknownStream }
        try projects.checkProcess(cwd: session.stream.root, from: connection)
        return session
    }

    /// Forgets sessions whose stream is gone (ended, acknowledged and dropped, or dropped on idle).
    private func prune() {
        let gone = state.withLock { $0.sessions.values }.filter { streams.stream($0.stream.id) == nil }
        guard !gone.isEmpty else { return }
        let released = state.withLock { s -> [HostAgentSession] in
            gone.compactMap { session in s.sessions[session.sessionID] === session ? s.sessions.removeValue(forKey: session.sessionID) : nil }
        }
        _ = released  // dropped here, outside the lock
    }
}
