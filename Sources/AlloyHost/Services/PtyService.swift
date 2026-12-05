import AlloyCore
import AlloyRemote
import AlloyRPC
import AlloyTerminal
import Foundation
import MetalUITerminal
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// `pty.start`, `pty.resize`, `pty.signal` and `pty.list`: shells that run inside the daemon, not inside any connection.
///
/// Each pty is a `HostStream` of kind `.pty` (`StreamRegistry.create`): its output goes to `publish` (so the stream's replay
/// ring, sized from the scrollback setting, holds the last bytes for a client that comes back), and the client's input frames
/// on the stream channel are written to the pty (`onInput`). The stream is `Idle` work until the shell exits, which ends it.
///
/// Reading: the pty's read source fires on one shared serial queue; each wakeup reads in chunks of at most 64 KiB, up to 1 MiB,
/// then yields. The pty's exit drains whatever is left before `end`, so the end item is the last one.
///
/// Guard: starting, resizing and signalling need the caller to own the root (`Projects.requireOwner`: `takenOver` when another
/// client owns it, `notAttached` when none does).
struct PtyService: HostService {
    let registry: StreamRegistry
    let projects: Projects
    let table: PtyTable
    /// Starts the shells (tests give a scripted one).
    let spawner: any PtySpawner

    init(registry: StreamRegistry, projects: Projects, spawner: any PtySpawner = LivePtySpawner()) {
        self.registry = registry
        self.projects = projects
        self.spawner = spawner
        let table = PtyTable()
        self.table = table
        // A stream that leaves the registry (end acknowledged, dropped, idle) takes its shell, ring and read buffer with it.
        registry.addRemovalObserver { [table] id in table.remove(id) }
    }

    #if DEBUG
    /// TEST ONLY: runs in `pty.start` right after the stopping check that follows the spawn, to let a stop land in that window.
    static let afterStoppingCheck = Locked<(@Sendable () -> Void)?>(nil)
    #endif

    /// The ring of a pty with `scrollbackLines` lines: about 256 bytes a line, at least 64 KiB, at most `terminalCap`.
    static func ringCap(scrollbackLines: Int) -> Int {
        let (bytes, overflow) = max(scrollbackLines, 0).multipliedReportingOverflow(by: 256)
        return min(ReplayRing.terminalCap, max(64 << 10, overflow ? Int.max : bytes))
    }

    struct PasswordEntry: Sendable, Equatable {
        var name: String
        var home: String
        var shell: String
    }

    /// The server user's passwd entry.
    static func passwordEntry() -> PasswordEntry? {
        guard let entry = getpwuid(getuid()) else { return nil }
        func text(_ p: UnsafeMutablePointer<CChar>?) -> String { p.map { String(cString: $0) } ?? "" }
        return PasswordEntry(name: text(entry.pointee.pw_name), home: text(entry.pointee.pw_dir), shell: text(entry.pointee.pw_shell))
    }

    /// The daemon's environment without `ALLOY_*`, `SHELL`/`HOME`/`USER`/`LOGNAME` filled from the passwd entry when missing,
    /// then `overrides` on top (which win, whatever their names).
    static func environment(base: [String: String], overrides: [String: String]) -> [String: String] {
        var env = base.filter { !$0.key.hasPrefix("ALLOY_") }
        if let entry = passwordEntry() {
            if env["SHELL"] == nil, !entry.shell.isEmpty { env["SHELL"] = entry.shell }
            if env["HOME"] == nil, !entry.home.isEmpty { env["HOME"] = entry.home }
            if env["USER"] == nil, !entry.name.isEmpty { env["USER"] = entry.name }
            if env["LOGNAME"] == nil, !entry.name.isEmpty { env["LOGNAME"] = entry.name }
        }
        for (key, value) in overrides { env[key] = value }
        return env
    }

    func register(on router: RPCRouter) {
        let registry = registry, projects = projects, table = table, spawner = spawner
        router.register(.ptyStart) { (connection, p: HostRPC.PtyStartParams) -> HostRPC.PtyStartResult in
            try projects.requireOwner(root: p.root, from: connection)
            try Daemon.requireNotStopping()
            let request = PtySpawnRequest(
                executable: p.executable, argv: p.argv,
                env: Self.environment(base: ProcessInfo.processInfo.environment, overrides: p.envOverrides), cwd: p.cwd,
                size: TerminalSize(cols: max(1, min(p.cols, 1000)), rows: max(1, min(p.rows, 1000))))
            let pty: any PtyHandle
            do { pty = try spawner.spawn(request) } catch {
                throw JSONRPCError(code: RPCErrors.serverError, message: "cannot start \(p.executable): \(error)")
            }
            // The daemon began to stop while the shell was being spawned: its hang-up sweep may have passed already.
            if Daemon.isStopping { pty.signalGroup(.hangup); pty.close(); try Daemon.requireNotStopping() }
            #if DEBUG
            Self.afterStoppingCheck.withLock { $0 }?()
            #endif
            let stream = registry.create(kind: .pty, root: p.root, ringCap: Self.ringCap(scrollbackLines: p.scrollbackLines))
            let session = PtySession(pty: pty, stream: stream, paneID: p.paneID)
            table.add(session, pruning: registry)
            // The stopping check and the registration for the hang-up sweep are one step (`PtySession.start`): a stop that landed since
            // the check above refuses here, so no shell starts after the sweep's snapshot.
            guard session.start() else {
                pty.signalGroup(.hangup)
                pty.close()
                registry.drop(stream.id)
                try Daemon.requireNotStopping()
                throw JSONRPCError(code: RPCErrors.serverError, message: "the server is stopping")
            }
            return HostRPC.PtyStartResult(streamID: stream.id, epoch: stream.epoch, processID: pty.processID)
        }
        router.register(.ptyResize) { (connection, p: HostRPC.PtyResizeParams) -> HostRPC.Empty in
            let session = try Self.owned(p.streamID, connection, table, registry, projects)
            session.pty.resize(cols: max(1, min(p.cols, 1000)), rows: max(1, min(p.rows, 1000)))
            return HostRPC.Empty()
        }
        router.register(.ptySignal) { (connection, p: HostRPC.PtySignalParams) -> HostRPC.Empty in
            let session = try Self.owned(p.streamID, connection, table, registry, projects)
            switch p.signal {
            case .hangup: session.pty.signalGroup(.hangup)
            case .interrupt: session.pty.signalGroup(.interrupt)
            case .terminate: session.pty.signalGroup(.terminate)
            case .kill: session.pty.signalGroup(.kill)
            }
            return HostRPC.Empty()
        }
        router.register(.ptyList) { (connection, p: HostRPC.PtyListParams) -> [HostRPC.PtyInfo] in
            try projects.requireOwner(root: p.root, from: connection)
            return registry.list(root: Projects.resolve(Projects.normalize(p.root))).compactMap { stream in
                guard stream.kind == .pty, let session = table.session(stream.id) else { return nil }
                return HostRPC.PtyInfo(streamID: stream.id, epoch: stream.epoch, paneID: session.paneID,
                                       processID: session.pty.processID, running: !stream.hasEnded)
            }
        }
    }

    private static func owned(_ id: UUID, _ connection: HostConnection, _ table: PtyTable, _ registry: StreamRegistry,
                              _ projects: Projects) throws -> PtySession {
        guard let stream = registry.stream(id), let session = table.session(id) else { throw HostRPCError.unknownStream }
        try projects.requireOwner(root: stream.root, from: connection)
        return session
    }
}

/// The ptys by stream id. An entry goes when its stream leaves the registry (`StreamRegistry.addRemovalObserver`); `add` also
/// sweeps any that slipped by.
final class PtyTable: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [UUID: PtySession] = [:]

    func add(_ session: PtySession, pruning registry: StreamRegistry) {
        lock.withLock {
            sessions = sessions.filter { registry.stream($0.key) != nil }
            sessions[session.stream.id] = session
        }
    }

    func session(_ id: UUID) -> PtySession? { lock.withLock { sessions[id] } }

    var count: Int { lock.withLock { sessions.count } }

    func remove(_ id: UUID) {
        let gone = lock.withLock { sessions.removeValue(forKey: id) }
        _ = gone  // released here, outside the lock
    }

    /// The ptys whose shell is still running.
    var running: [PtySession] { lock.withLock { Array(sessions.values) }.filter(\.isRunning) }
}

/// `host.sessions` counts the running shells and `host.stopSessions` hangs them up (the shell is killed if it ignores that).
extension PtyService: SessionOwner {
    var runningSessions: Int { table.running.count }

    func stopAllSessions() async -> Int {
        let running = table.running
        await withTaskGroup(of: Void.self) { group in
            for session in running { group.addTask { await session.stopAndWait() } }
        }
        return running.count
    }
}

/// One running shell wired to its stream.
final class PtySession: @unchecked Sendable {
    /// One serial queue for every pty's reads, like the app's own terminal sessions.
    private static let readerQueue = DispatchQueue(label: "alloy.host.pty.read")
    private static let chunk = 64 << 10
    static let wakeupBudget = 1 << 20

    let pty: any PtyHandle
    let stream: HostStream
    let paneID: UUID
    /// Sessions whose shell has not exited, for `hangUpAll` at daemon shutdown.
    private static let live = Locked<[ObjectIdentifier: PtySession]>([:])
    private let exited = Locked(false)
    private let inputGate = AsyncGate()
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: PtySession.chunk, alignment: 16)

    init(pty: any PtyHandle, stream: HostStream, paneID: UUID) {
        self.pty = pty; self.stream = stream; self.paneID = paneID
    }

    deinit { buffer.deallocate() }

    var isRunning: Bool { !stream.hasEnded && !exited.withLock { $0 } }

    /// Hangs the shell up and waits for its end to be published; a shell that ignores SIGHUP is killed.
    func stopAndWait() async {
        hangUp()
        for signal in [nil, PseudoTerminal.Signal.kill] {
            if let signal { pty.signalGroup(signal) }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(1))
            while !stream.hasEnded, clock.now < deadline { try? await Task.sleep(for: .milliseconds(15)) }
            if stream.hasEnded { return }
        }
    }

    /// Hangs up every pty still running: the daemon is going away, and a shell must not outlive it.
    static func hangUpAll() {
        for session in live.withLock({ Array($0.values) }) { session.hangUp() }
    }

    /// Hangs up the shell's process group and closes the master.
    private func hangUp() {
        pty.signalGroup(.hangup)
        pty.close()
    }

    /// Registers the session for `hangUpAll` and wires it to its stream. False, and nothing wired, when the daemon is stopping: the
    /// flag is read under the lock the sweep snapshots `live` under, and `markStopping` sets it before the sweep, so a session is either
    /// in the sweep's snapshot or refused here.
    @discardableResult
    func start() -> Bool {
        let admitted = Self.live.withLock { live -> Bool in
            if Daemon.isStopping { return false }
            live[ObjectIdentifier(self)] = self
            return true
        }
        guard admitted else { return false }
        let pty = pty
        // Awaited by the stream's input loop, and single-flight per pty (`inputGate`): the next frame is taken off a channel only
        // once the pty accepted the previous one (or closed), whichever subscriber's frame that was. A child that never reads
        // therefore stalls the client's sends instead of growing a queue in the daemon, and across a reattach a new subscriber's
        // frame waits behind the old one's: at most ONE frame is in the pty's hands, ever.
        stream.onInput = { [pty, inputGate] data in
            await inputGate.run {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    pty.write([UInt8](data), completion: { done.resume() })
                }
            }
        }
        // The stream ended without the shell having exited (dropped): nothing reads it any more, so it must not run on.
        stream.onEnd = { [weak self] in
            guard let self, !self.exited.withLock({ $0 }) else { return }
            self.hangUp()
        }
        pty.onReadable(queue: Self.readerQueue) { [weak self] in self?.wakeup() }
        Task.detached { [self] in
            let status = await pty.exitStatus
            Self.readerQueue.async { self.finish(status) }
        }
        return true
    }

    /// On the reader queue.
    private func wakeup() {
        var consumed = 0
        while consumed < Self.wakeupBudget {
            let n = pty.read(into: buffer)
            if n <= 0 { return }
            if let base = buffer.baseAddress { stream.publish(StreamItem.dataKind, Data(bytes: base, count: n)) }
            consumed += n
        }
        Self.readerQueue.async { [weak self] in self?.wakeup() }
    }

    /// On the reader queue, after the child was reaped: the rest of the output, then the end.
    func finish(_ status: PseudoTerminal.ExitStatus) {
        exited.withLock { $0 = true }
        Self.live.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(self)) }
        // A child that kept the slave open may still be writing: take what is there, up to the wakeup budget, then end.
        var drained = 0
        while drained < Self.wakeupBudget {
            let n = pty.read(into: buffer)
            if n <= 0 { break }
            if let base = buffer.baseAddress { stream.publish(StreamItem.dataKind, Data(bytes: base, count: n)) }
            drained += n
        }
        let code: Int32
        let detail: String
        switch status {
        case .exited(let n): code = n; detail = "exited"
        case .signaled(let s): code = 128 + s; detail = "signaled"
        }
        stream.onInput = nil
        stream.end(status: code, detail: detail)
        pty.close()
    }
}

/// Runs one async body at a time, in call order (a FIFO async mutex).
///
/// Waiters are bounded: each caller is a stream subscriber's input loop, which waits for its own frame before it takes the next, but a
/// subscriber that is replaced while its frame is stuck leaves that waiter behind (the gate does not see its cancellation). So a client
/// that attaches again and again to a pty whose child never reads could grow the queue; past `maxWaiters` a frame is dropped (its body
/// not run), which is what a child that never reads would have meant for it anyway.
final class AsyncGate: @unchecked Sendable {
    static let maxWaiters = 64

    private let lock = NSLock()
    private var busy = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func run(_ body: () async -> Void) async {
        guard await acquire() else { return }
        await body()
        release()
    }

    /// False when the queue is full (the caller does not run).
    private func acquire() async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let outcome = lock.withLock { () -> Bool? in
                if busy {
                    guard waiters.count < Self.maxWaiters else { return false }
                    waiters.append(c)
                    return nil
                }
                busy = true
                return true
            }
            if let outcome { c.resume(returning: outcome) }
        }
    }

    private func release() {
        let next = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            if waiters.isEmpty { busy = false; return nil }
            return waiters.removeFirst()
        }
        next?.resume(returning: true)
    }
}
