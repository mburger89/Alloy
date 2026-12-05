import AlloyCore
import AlloyRemote
import AlloyRPC
import Foundation

/// Which client owns which project root, and the guard that keeps a client that lost its root from writing to it.
///
/// Ownership is keyed by client ID and outlives connections: a Mac that sleeps keeps its record, so when it reconnects it can
/// learn (`attach` with `takeOver: false`) that another Mac took the root meanwhile. A stale client that returns and writes
/// without attaching is refused.
///
/// Roots overlap when one contains the other (lexically, on normalized paths). `attach` from another client than an overlapping
/// root's owner is a takeover of those roots: they move to the new client, their owners get `project.takenOver`.
///
/// A root is keyed by its real path (`resolve`: symbolic links followed, once, at `attach`), so a project opened through a
/// symlink and through its target has one owner and one store (`storeKeys` holds only the real path's key, which `attach`
/// returns). The spelling each client attached with is kept beside it (`spellings`): its writes and processes are checked
/// against it, and its `project.takenOver` names the root as that client knows it.
///
/// ## Write leases (no stale write lands after a takeover)
/// A write takes a lease on the roots it touches, under the same lock that checks ownership, right before its syscall, and
/// holds it until the syscall ends (`beginWrite` ... `WriteLease.end`). `attach` switches the owner first, then waits for the
/// leases taken earlier on overlapping roots to end before it replies. So once the new owner's `attach` has returned, no write
/// of the previous owner is running or can start.
final class Projects: @unchecked Sendable {
    struct Owner: Equatable {
        var clientID: UUID
        var clientName: String
        /// The root as this client attached it (normalized, not resolved): what its `project.takenOver` names.
        var spelling: String
    }

    private struct Lease {
        var roots: Set<String>
        var epoch: UInt64
        var clientID: UUID
        var clientName: String
    }

    private struct DrainWaiter {
        var token: UInt64
        var roots: Set<String>
        var before: UInt64
        /// Leases of this client do not hold the wait up (an owner does not wait for its own writes).
        var except: UUID
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        /// Real root path -> its owner.
        var owners: [String: Owner] = [:]
        /// Every root spelling a client attached with (normalized) -> the real root it resolved to (a real root maps to
        /// itself). A spelling whose real root has no owner guards nothing.
        var spellings: [String: String] = [:]
        /// Store directory name (first 16 hex of sha256 of the root path) -> root.
        var storeKeys: [String: String] = [:]
        var connections: [UUID: [UInt64: HostConnection]] = [:]
        var hooked: Set<UInt64> = []
        var leases: [UInt64: Lease] = [:]
        var nextLease: UInt64 = 0
        var epoch: UInt64 = 0
        var waiters: [DrainWaiter] = []
        var nextWaiter: UInt64 = 0
        var takeoverHooks: [@Sendable (_ root: String, _ clientID: UUID) -> Void] = []
    }

    private let state = Locked(State())
    /// `<home>/projects`, normalized: a path `<storeRoot>/<16 hex>/...` belongs to the root whose store that is.
    let storeRoot: String
    /// How long `attach` waits for writes that were already running (see "Write leases").
    let drainDeadline: Duration

    init(storeRoot: String = Projects.normalize(HostPaths.home().appendingPathComponent("projects").path),
         drainDeadline: Duration = .seconds(10)) {
        self.storeRoot = storeRoot
        self.drainDeadline = drainDeadline
    }

    // MARK: Connections

    /// Records that `connection` speaks for its client (after `host.hello`), so a takeover can notify it.
    func connected(_ connection: HostConnection, _ identity: HostConnection.Identity) {
        let hook = state.withLock { s -> Bool in
            s.connections[identity.clientID, default: [:]][connection.token] = connection
            return s.hooked.insert(connection.token).inserted
        }
        guard hook else { return }  // one close hook per connection, however often it says hello
        connection.onClose { [weak self, token = connection.token] in
            self?.state.withLock { s in
                s.hooked.remove(token)
                for id in Array(s.connections.keys) {
                    s.connections[id]?[token] = nil
                    if s.connections[id]?.isEmpty == true { s.connections[id] = nil }
                }
            }
        }
    }

    /// The live connection of the client that owns `root` (the owner of the root itself or of one that contains it, the
    /// innermost first), or nil when no client owns it or its owner has no connection now (a sleeping Mac). Of a client's
    /// connections the newest answers.
    func ownerConnection(root: String) -> HostConnection? {
        let target = Self.resolve(Self.normalize(root))
        return state.withLock { s in
            let owner = s.owners.filter { Self.contains(root: $0.key, path: target) }.max { $0.key.count < $1.key.count }?.value
            guard let owner else { return nil }
            return (s.connections[owner.clientID] ?? [:]).filter { !$0.value.isClosed }.max { $0.key < $1.key }?.value
        }
    }

    /// Whether `clientID` owns `root` now: the innermost attached root that contains it belongs to that client. A root nobody
    /// has attached is owned by no one.
    func isOwner(root: String, clientID: UUID) -> Bool {
        let target = Self.resolve(Self.normalize(root))
        return state.withLock { s in
            s.owners.filter { Self.contains(root: $0.key, path: target) }.max { $0.key.count < $1.key.count }?.value.clientID == clientID
        }
    }

    /// Runs `hook` after a root moves from one client to another, with the root (real path) and the client that lost it. Hooks
    /// run on the attaching request's task, before its reply.
    func onTakeover(_ hook: @escaping @Sendable (_ root: String, _ clientID: UUID) -> Void) {
        state.withLock { $0.takeoverHooks.append(hook) }
    }

    // MARK: Attach

    /// Makes `identity`'s client the owner of `root` and returns the name of the client that lost it (nil when none did).
    /// With `takeOver` false and another client owning an overlapping root it throws `takenOver` (data `{"by": name}`) and
    /// changes nothing. Returns once writes of the previous owners that were already running have ended.
    func attach(root: String, takeOver: Bool, identity: HostConnection.Identity) async throws -> String? {
        try await attachResolving(root: root, takeOver: takeOver, identity: identity).lostTo
    }

    /// `attach`, also returning the real root it keyed the project by (its store is `ProjectStoreKey.of(root:)` of that).
    func attachResolving(root: String, takeOver: Bool, identity: HostConnection.Identity) async throws -> (lostTo: String?, real: String) {
        let spelling = Self.normalize(root)
        let key = Self.resolve(spelling)
        // `ProjectStoreKey.of(root:)` of the real root is the name the app uses (`RemoteHost.projectStore` with the root
        // `attach` returned); the raw form is accepted too when it names the real root itself.
        var hexes: Set<String> = [ProjectStoreKey.of(root: key)]
        if spelling == key { hexes.insert(Self.storeKey(root)) }
        let outcome = try state.withLock { s -> (lost: [(root: String, owner: Owner, connections: [HostConnection])], epoch: UInt64, running: String?) in
            let conflicts = s.owners.filter { Self.overlap($0.key, key) && $0.value.clientID != identity.clientID }
                .sorted { $0.key < $1.key }
            if !takeOver, let first = conflicts.first {
                throw JSONRPCError(code: HostRPCError.takenOver.code, message: "\(key) is open on \(first.value.clientName)",
                                   data: .object(["by": .string(first.value.clientName)]))
            }
            var lost: [(root: String, owner: Owner, connections: [HostConnection])] = []
            for (root, owner) in conflicts {
                s.owners[root] = nil
                s.storeKeys = s.storeKeys.filter { $0.value != root }
                lost.append((root, owner, Array((s.connections[owner.clientID] ?? [:]).values)))
            }
            s.owners[key] = Owner(clientID: identity.clientID, clientName: identity.clientName, spelling: spelling)
            s.spellings[spelling] = key
            s.spellings[key] = key
            for hex in hexes { s.storeKeys[hex] = key }
            s.epoch += 1
            // Writes of another client still running on these roots: a retry after a drain timeout finds them here, so it
            // waits again (and still names the client whose writes they are) instead of returning at once.
            let running = s.leases.values.filter { $0.clientID != identity.clientID && $0.roots.contains { Self.overlap($0, key) } }
                .sorted { $0.epoch < $1.epoch }.first?.clientName
            return (lost, s.epoch, running)
        }
        let hooks = state.withLock { $0.takeoverHooks }
        for entry in outcome.lost {
            for hook in hooks { hook(entry.root, entry.owner.clientID) }
        }
        // Every live connection of the previous owner's client hears of it, not just the newest.
        for entry in outcome.lost {
            for connection in entry.connections {
                connection.cancelClientRequests(root: entry.root)  // what the daemon still asks the Mac that lost the root is moot
                connection.post(.takenOver, HostRPC.TakenOver(root: entry.owner.spelling, by: identity.clientName))
            }
        }
        // A reconnecting client re-sends attach with backoff, so only an attach that took a root over is a notice.
        if outcome.lost.isEmpty {
            Daemon.logger.debug("project attached by \(identity.clientName, privacy: .private), writes running: \(outcome.running != nil, privacy: .public)")
        } else {
            Daemon.logger.notice("project attached by \(identity.clientName, privacy: .private): \(outcome.lost.count, privacy: .public) root(s) taken over, writes running: \(outcome.running != nil, privacy: .public)")
        }
        if !outcome.lost.isEmpty || outcome.running != nil {
            try await drain(roots: Set(outcome.lost.map(\.root) + [key]), before: outcome.epoch, except: identity.clientID)
        }
        return (outcome.lost.first?.owner.clientName ?? outcome.running, key)
    }

    /// Waits until no lease of another client taken before `before` is left on a root overlapping `roots`. Gives up after
    /// `drainDeadline` with `writeInProgress` ("a write on the server is still running"); a cancelled wait throws
    /// `CancellationError`. Either way the owner has already switched, so the writer that is still running cannot take a new
    /// lease.
    private func drain(roots: Set<String>, before: UInt64, except: UUID) async throws {
        let token: UInt64 = state.withLock { $0.nextWaiter += 1; return $0.nextWaiter }
        let deadline = drainDeadline
        let timer = Locked<Task<Void, Never>?>(nil)
        defer { timer.withLock { $0?.cancel() } }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Result<Void, any Error>? = state.withLock { s in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if !Self.blocked(s, roots: roots, before: before, except: except) { return .success(()) }
                    s.waiters.append(DrainWaiter(token: token, roots: roots, before: before, except: except, continuation: continuation))
                    // The clock starts with the wait, under the same lock that queued it.
                    timer.withLock {
                        $0 = Task { [weak self] in
                            try? await Task.sleep(for: deadline)
                            guard !Task.isCancelled else { return }
                            self?.expireWaiter(token, JSONRPCError(code: HostRPCError.writeInProgress.code,
                                                                   message: "a write on the server is still running"))
                        }
                    }
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            expireWaiter(token, CancellationError())
        }
    }

    private func expireWaiter(_ token: UInt64, _ error: any Error) {
        let waiter = state.withLock { s -> DrainWaiter? in
            guard let i = s.waiters.firstIndex(where: { $0.token == token }) else { return nil }
            return s.waiters.remove(at: i)
        }
        waiter?.continuation.resume(throwing: error)
    }

    private static func blocked(_ s: State, roots: Set<String>, before: UInt64, except: UUID) -> Bool {
        s.leases.values.contains { $0.clientID != except && $0.epoch < before && $0.roots.contains { l in roots.contains { overlap(l, $0) } } }
    }

    // MARK: Write guard

    /// A write in progress; `end()` when its syscall is done.
    final class WriteLease: @unchecked Sendable {
        private let projects: Projects
        private let id: UInt64
        fileprivate init(_ projects: Projects, _ id: UInt64) { self.projects = projects; self.id = id }
        func end() { projects.endLease(id) }
    }

    /// Checks that `connection`'s client owns every root the write to `paths` touches and takes a lease on them. Call it on the
    /// thread that does the syscall, right before it, and `end()` the lease right after. `forDelete` (remove, move) also covers
    /// attached roots beneath the paths.
    ///
    /// Throws `notAttached` when a path lies under no attached root (and for a client that never said hello), and `takenOver`
    /// when a root belongs to another client. Containment is lexical, on normalized paths, against every spelling of an
    /// attached root (see the type comment): no symlink is followed here.
    func beginWrite(_ paths: [String], forDelete: Bool, from connection: HostConnection) throws -> WriteLease {
        guard let identity = connection.identity else {
            throw JSONRPCError(code: HostRPCError.notAttached.code, message: "hello first")
        }
        return try state.withLock { s in
            var roots = Set<String>()
            for path in paths { roots.formUnion(try involvedRoots(s, path, forDelete: forDelete)) }
            for root in roots where s.owners[root]?.clientID != identity.clientID { throw HostRPCError.takenOver }
            s.nextLease += 1
            s.epoch += 1
            s.leases[s.nextLease] = Lease(roots: roots, epoch: s.epoch, clientID: identity.clientID, clientName: identity.clientName)
            return WriteLease(self, s.nextLease)
        }
    }

    private func endLease(_ id: UInt64) {
        let ready = state.withLock { s -> [CheckedContinuation<Void, any Error>] in
            s.leases[id] = nil
            var ready: [CheckedContinuation<Void, any Error>] = []
            var waiting: [DrainWaiter] = []
            for waiter in s.waiters {
                if Self.blocked(s, roots: waiter.roots, before: waiter.before, except: waiter.except) { waiting.append(waiter) } else { ready.append(waiter.continuation) }
            }
            s.waiters = waiting
            return ready
        }
        for continuation in ready { continuation.resume() }
    }

    /// For a process that starts in `cwd`: refused (`takenOver`) when an attached root containing it belongs to another
    /// client. A directory under no attached root is not guarded. Checked once at start (no lease: a run can take minutes).
    func checkProcess(cwd: String, from connection: HostConnection) throws {
        let target = Self.normalize(cwd)
        try state.withLock { s in
            let containing = Self.owners(containing: target, in: s)
            guard !containing.isEmpty else { return }
            guard let identity = connection.identity else {
                throw JSONRPCError(code: HostRPCError.notAttached.code, message: "hello first")
            }
            if containing.contains(where: { $0.clientID != identity.clientID }) { throw HostRPCError.takenOver }
        }
    }

    /// The owners of the attached roots (as any client spelled them) that contain `target`, a normalized path. With the state held.
    private static func owners(containing target: String, in s: State) -> [Owner] {
        attachedSpellings(s).filter { contains(root: $0.spelling, path: target) }.compactMap { s.owners[$0.real] }
    }

    /// For a service that starts something under `root` for the caller (a pty): the caller's client must own a root that
    /// contains it. `takenOver` when another client owns one, `notAttached` when no client owns one.
    func requireOwner(root: String, from connection: HostConnection) throws {
        let target = Self.normalize(root)
        try state.withLock { s in
            let containing = Self.owners(containing: target, in: s)
            guard !containing.isEmpty else { throw HostRPCError.notAttached }
            guard let identity = connection.identity else { throw HostRPCError.notAttached }
            if containing.contains(where: { $0.clientID != identity.clientID }) { throw HostRPCError.takenOver }
        }
    }

    private func involvedRoots(_ s: State, _ path: String, forDelete: Bool) throws -> Set<String> {
        let target = Self.normalize(path)
        var roots = Set<String>()
        if target == storeRoot || target.hasPrefix(storeRoot + "/") {
            // The project store belongs to the root it is named for: `<storeRoot>/<16 hex of sha256(root)>/...`.
            let name = target.dropFirst(storeRoot.count).split(separator: "/").first.map(String.init)
            guard let name, let root = s.storeKeys[name] else { throw HostRPCError.notAttached }
            roots.insert(root)
        } else {
            for entry in Self.attachedSpellings(s) where Self.contains(root: entry.spelling, path: target) { roots.insert(entry.real) }
            if roots.isEmpty { throw HostRPCError.notAttached }
        }
        if forDelete {
            for entry in Self.attachedSpellings(s) where Self.contains(root: target, path: entry.spelling) { roots.insert(entry.real) }
        }
        return roots
    }

    /// Every spelling of a root that has an owner now, with that real root.
    private static func attachedSpellings(_ s: State) -> [(spelling: String, real: String)] {
        s.spellings.compactMap { s.owners[$0.value] == nil ? nil : ($0.key, $0.value) }
    }

    // MARK: Paths

    /// The store directory name of a path as given: the first 16 hex characters of its SHA-256 (`ProjectStoreKey.hash`).
    static func storeKey(_ root: String) -> String { ProjectStoreKey.hash(root) }

    /// An absolute path with `.`, `..` and repeated slashes resolved; a relative path stays relative (and so lies under no root).
    static func normalize(_ path: String) -> String { ProjectStoreKey.normalize(path) }

    /// The real path of a normalized absolute root (`realpath(3)`: every symbolic link followed); the root itself when it
    /// cannot be resolved (it does not exist yet, or is relative).
    static func resolve(_ root: String) -> String {
        guard root.hasPrefix("/"), let real = realpath(root, nil) else { return root }
        defer { free(real) }
        return normalize(String(cString: real))
    }

    static func contains(root: String, path: String) -> Bool {
        guard root.hasPrefix("/"), path.hasPrefix("/") else { return false }
        if root == "/" { return true }
        return path == root || path.hasPrefix(root + "/")
    }

    static func overlap(_ a: String, _ b: String) -> Bool { contains(root: a, path: b) || contains(root: b, path: a) }
}

/// `project.attach`.
struct ProjectService: HostService {
    let projects: Projects

    func register(on router: RPCRouter) {
        router.register(.attach) { [projects] (connection, params: HostRPC.AttachParams) -> HostRPC.AttachResult in
            guard let identity = connection.identity else {
                throw JSONRPCErrors.invalid("project.attach needs host.hello first")
            }
            let attached = try await projects.attachResolving(root: params.root, takeOver: params.takeOver, identity: identity)
            return HostRPC.AttachResult(takenOverFrom: attached.lostTo, root: attached.real)
        }
    }
}
