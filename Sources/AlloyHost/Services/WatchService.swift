import AlloyCore
import AlloyRemote
import Foundation

/// Sends one notification to the client that asked. Awaited: the caller (the connection) provides ordering and backpressure,
/// so a slow client slows only this service's pump, never the FSEvents callback. A notifier must fail promptly (throw) once its
/// connection has closed, and should honour task cancellation: the service cancels a send it abandons (owner replaced), but
/// can only free the task when the notifier returns.
typealias HostNotify = @Sendable (HostRPC.Notification, any Encodable & Sendable) async throws -> Void

/// The daemon's file-watch streams (`watch.*`). Transport-free: handlers take decoded params and a `notify` closure.
///
/// - One FSEvents source runs per watched root while at least one watch exists, and is shared by every watch on that root.
///   With no watch there is no stream: no idle CPU. (Its `AsyncStream` buffer is unbounded, which is acceptable because
///   `deliver` never blocks: it only coalesces.)
/// - A watch has a single owner, identified by the connection's `client` id and a per-connection `token`. `start` always
///   creates a new watch (two consumers on one root get two watches, and stopping one never affects the other). Only a
///   `resume` of a known watch with the same epoch (a reconnect) replaces the owner. `detach(client:token:)` removes only the
///   owner with that token, so an old connection's late teardown never removes its successor. A watch left behind by a retried
///   resume belongs to that connection's token: detach plus the grace period frees it.
/// - Each watch has a `ReplayRing` (1 MiB). Batches are appended before they are sent, so a reconnecting client can `resume`.
///   `ack` frees ring space early.
/// - Nothing is unbounded: the FSEvents consumer only coalesces paths into a per-watch pending set (at most `pendingByteCap`
///   bytes of paths; past it the set collapses to one rescan marker `<root>/`), and a separate pump drains it into batches
///   while awaiting `notify`. A blocked client therefore keeps coalescing, up to the cap, then rescans.
/// - Sends are serialised per watch by a FIFO lock, and the normal path calls `notify` directly (no per-batch task). When the
///   owner is replaced or dropped, the lock is force-released and the pump that may be stuck in a send to the old owner is
///   orphaned: its generation is bumped, its task cancelled, and a new pump starts; the orphan touches nothing when its
///   `notify` finally returns. The new owner gets the batch from the ring on its resume, and receives nothing live until its
///   replay is done (`ready`).
/// - A watch lives until `stop` or until no client has been attached for `grace` (60 s in production; one one-shot timer per
///   detach, guarded by a generation so a stale timer cannot expire a re-attached watch). Watches are not "work" for `Idle`.
/// - A rescan batch (a path equal to `<root>/`) tells the client to rescan the whole root and reset its seq cursor to the
///   batch's seq. `WatchStartResult.root` is the resolved root every batch path is relative to.
/// - A `resume` superseded by a newer resume while it waited or replayed returns `resumed: true` to a caller that is no longer
///   the owner; it receives nothing more.
/// - Resume of a watch the daemon lacks, or with a different epoch, starts a fresh watch on the request's `root` (first batch:
///   rescan, seq 1) and answers `resumed: false`; without a `root` it throws `HostRPCError.unknownWatch`. Another watch's
///   root is never sent.
actor WatchService {
    typealias SourceFactory = @Sendable (URL) -> AsyncStream<[String]>

    static let defaultRingCap = HostRPC.watchRingCap
    /// Coalesced paths waiting for the pump never exceed this many bytes; past it they collapse to a rescan.
    static let defaultPendingByteCap = 128 << 10
    /// The smallest ring a test may ask for (a rescan batch must always fit).
    static let minimumRingCap = 4096

    private final class Source {
        var task: Task<Void, Never>?
        var watchIDs: Set<UInt64> = []
    }

    private final class Subscription {
        let client: UUID
        let token: UInt64
        let notify: HostNotify
        /// False until a resuming owner has been replayed everything it missed; the pump skips unready owners.
        var ready: Bool
        init(client: UUID, token: UInt64, notify: @escaping HostNotify, ready: Bool) {
            self.client = client; self.token = token; self.notify = notify; self.ready = ready
        }
    }

    private final class Watch {
        let id: UInt64
        let epoch: UInt64
        let root: String
        var ring: ReplayRing
        let pendingByteCap: Int
        var owner: Subscription?
        var pending: Set<String> = []
        var pendingBytes = 0
        var rescanPending = false
        var pumping = false
        var locked = false
        var waiters: [CheckedContinuation<UInt64, Never>] = []
        /// Identifies the current lock holder; bumped on every acquire and on a forced release.
        var lockEpoch: UInt64 = 0
        /// Identifies the current pump; bumped when a pump is orphaned.
        var pumpGeneration: UInt64 = 0
        var pumpTask: Task<Void, Never>?
        var grace: Task<Void, Never>?
        var graceGeneration: UInt64 = 0
        init(id: UInt64, epoch: UInt64, root: String, ringCap: Int, pendingByteCap: Int) {
            self.id = id; self.epoch = epoch; self.root = root
            ring = ReplayRing(byteCap: ringCap)
            self.pendingByteCap = pendingByteCap
        }

        var rescanMarker: String { root + "/" }
        var hasPending: Bool { rescanPending || !pending.isEmpty }

        func add(_ paths: [String]) {
            guard !rescanPending else { return }
            for path in paths {
                if path == rescanMarker { collapse(); return }
                if pending.insert(path).inserted { pendingBytes += path.utf8.count }
                if pendingBytes > pendingByteCap { collapse(); return }
            }
        }

        func collapse() {
            rescanPending = true
            pending = []
            pendingBytes = 0
        }

        func takePending() -> [String] {
            defer { rescanPending = false; pending = []; pendingBytes = 0 }
            return rescanPending ? [rescanMarker] : pending.sorted()
        }
    }

    private let makeSource: SourceFactory
    private let grace: Duration
    private let ringCap: Int
    private let pendingByteCap: Int
    private var watches: [UInt64: Watch] = [:]
    private var sources: [String: Source] = [:]
    private var nextWatchID: UInt64 = 0

    /// `grace` is how long a watch outlives its last attached client; `makeSource` yields the change stream for a root
    /// (the daemon passes `FSEventsSource`).
    /// `ringCap` is each watch's replay ring in bytes (1 MiB in production); the pending set is capped at a quarter of it, at
    /// most 128 KiB, so even a collapsed batch fits the ring.
    init(grace: Duration, ringCap: Int = WatchService.defaultRingCap, makeSource: @escaping SourceFactory) {
        self.grace = grace
        self.ringCap = max(ringCap, Self.minimumRingCap)
        self.pendingByteCap = min(Self.defaultPendingByteCap, self.ringCap / 4)
        self.makeSource = makeSource
    }

    static func fsEvents(grace: Duration, ringCap: Int = WatchService.defaultRingCap) -> WatchService {
        WatchService(grace: grace, ringCap: ringCap) { FileChangeSources.make(root: $0).changes() }
    }

    // Test observation.
    var watchCount: Int { watches.count }
    var sourceCount: Int { sources.count }
    func isRescanPending(_ watchID: UInt64) -> Bool { watches[watchID]?.rescanPending ?? false }
    func ringBytes(of watchID: UInt64) -> Int? { watches[watchID]?.ring.byteCount }
    func lockIsHeld(_ watchID: UInt64) -> Bool { watches[watchID]?.locked ?? false }
    func hasOwner(_ watchID: UInt64) -> Bool { watches[watchID]?.owner != nil }

    // MARK: Handlers

    /// `deferActivation` holds the watch's live batches back until `activate` (the daemon activates after the reply to
    /// `watch.start` is queued, so the response always precedes the first `watch.batch`).
    func start(_ params: HostRPC.WatchStartParams, client: UUID, token: UInt64, notify: @escaping HostNotify,
               deferActivation: Bool = false) -> HostRPC.WatchStartResult {
        let watch = attach(root: params.root, client: client, token: token, notify: notify, rescan: false, ready: !deferActivation)
        return .init(watchID: watch.id, epoch: watch.epoch, root: watch.root)
    }

    /// Lets the owner with `token` receive live batches (and the queued rescan of a fresh watch).
    func activate(watchID: UInt64, token: UInt64) {
        guard let watch = watches[watchID], let owner = watch.owner, owner.token == token else { return }
        owner.ready = true
        kick(watch)
    }

    /// Frees ring space. A watch the caller does not own is `notAttached`; an unknown watch is ignored.
    func ack(_ params: HostRPC.WatchAckParams, token: UInt64) throws {
        guard let watch = watches[params.watchID] else { return }
        guard watch.owner?.token == token else { throw HostRPCError.notAttached }
        watch.ring.acknowledge(through: params.through)
    }

    /// The answer to a resume, and what must happen after the answer is on the wire: the replay (or, for a fresh watch, the
    /// first batch). Sending anything before the reply would reach the client ahead of the answer it needs to interpret it.
    struct ResumeOutcome: Sendable {
        var result: HostRPC.WatchResumeResult
        var afterReply: @Sendable () async throws -> Void
    }

    /// Re-attaches the caller as the watch's owner and replays what it missed (see the type comment for the fresh-watch case).
    /// Throws `HostRPCError.unknownWatch`, or what `notify` throws.
    func resume(_ params: HostRPC.WatchResumeParams, client: UUID, token: UInt64, notify: @escaping HostNotify) async throws
        -> HostRPC.WatchResumeResult {
        let outcome = try beginResume(params, client: client, token: token, notify: notify)
        try await outcome.afterReply()
        return outcome.result
    }

    /// The synchronous half of `resume`: decides and takes ownership. Call `afterReply` once the reply is queued.
    func beginResume(_ params: HostRPC.WatchResumeParams, client: UUID, token: UInt64, notify: @escaping HostNotify) throws
        -> ResumeOutcome {
        if let watch = watches[params.watchID], watch.epoch == params.epoch {
            // Take ownership first: it cancels the grace timer and force-releases a lock held by a send to the old owner.
            replaceOwner(of: watch, with: Subscription(client: client, token: token, notify: notify, ready: false))
            let id = watch.id, after = params.after
            return .init(result: .init(watchID: id, epoch: watch.epoch, resumed: true),
                         afterReply: { [self] in try await replay(watchID: id, token: token, after: after) })
        }
        guard let root = params.root else { throw HostRPCError.unknownWatch }
        let fresh = attach(root: root, client: client, token: token, notify: notify, rescan: true, ready: false)
        let id = fresh.id
        return .init(result: .init(watchID: id, epoch: fresh.epoch, resumed: false),
                     afterReply: { [self] in await activate(watchID: id, token: token) })
    }

    private func replay(watchID: UInt64, token: UInt64, after: UInt64) async throws {
        guard let watch = watches[watchID], let sub = watch.owner, sub.token == token else { return }
        let ticket = await lock(watch)
        defer { unlock(watch, ticket) }
        // Stopped or superseded while waiting: this caller receives nothing more (a superseded resume still answered
        // `resumed: true`).
        guard watches[watch.id] === watch, watch.owner === sub, watch.lockEpoch == ticket else { return }
        do {
            switch watch.ring.resume(after: after) {
            case .items(let entries):
                for entry in entries {
                    try await sub.notify(.watchBatch, try JSONDecoder().decode(HostRPC.WatchBatch.self, from: entry.payload))
                    guard watch.owner === sub, watch.lockEpoch == ticket else { return }
                }
            case .gapTooLarge:
                // One rescan supersedes everything retained: record it as the next batch and free the rest.
                let superseded = watch.ring.lastSeq
                let batch = try record([watch.rescanMarker], in: watch)
                watch.ring.acknowledge(through: superseded)
                try await sub.notify(.watchBatch, batch)
                guard watch.owner === sub, watch.lockEpoch == ticket else { return }
            }
        } catch {
            if watch.owner === sub { drop(sub, from: watch) }
            throw error
        }
        sub.ready = true
        kick(watch)  // paths coalesced while this owner was not ready go out now
    }

    /// Stops the caller's watch. A watch the caller does not own is `notAttached`; an unknown watch is ignored.
    func stop(_ params: HostRPC.WatchStopParams, token: UInt64) throws {
        guard let watch = watches[params.watchID] else { return }
        guard watch.owner?.token == token else { throw HostRPCError.notAttached }
        remove(watch)
    }

    /// One connection ended: if it still owns watches, they start their grace timers. Superseded tokens change nothing.
    func detach(client: UUID, token: UInt64) {
        for watch in Array(watches.values) {
            if let owner = watch.owner, owner.client == client, owner.token == token { drop(owner, from: watch) }
        }
    }

    // MARK: Attach

    /// A new watch on `root` owned by the caller, always queueing one rescan batch (seq 1) when `rescan` is set.
    private func attach(root rawRoot: String, client: UUID, token: UInt64, notify: @escaping HostNotify, rescan: Bool, ready: Bool) -> Watch {
        let root = FileWatchPaths.realPath(URL(fileURLWithPath: rawRoot))
        nextWatchID += 1
        let watch = Watch(id: nextWatchID, epoch: UInt64.random(in: 0 ..< (1 << 53)), root: root, ringCap: ringCap, pendingByteCap: pendingByteCap)  // exact via JSON doubles
        watch.owner = Subscription(client: client, token: token, notify: notify, ready: ready)
        watches[watch.id] = watch
        let source: Source
        if let s = sources[root] {
            source = s
        } else {
            source = Source()
            sources[root] = source
            let stream = makeSource(URL(fileURLWithPath: root))
            source.task = Task { [weak self] in
                for await paths in stream { await self?.deliver(root: root, paths) }
            }
        }
        source.watchIDs.insert(watch.id)
        if rescan {
            watch.collapse()
            kick(watch)
        }
        return watch
    }

    @discardableResult
    private func replaceOwner(of watch: Watch, with sub: Subscription) -> Subscription {
        watch.graceGeneration &+= 1  // any armed grace timer is now stale
        watch.grace?.cancel()
        watch.grace = nil
        abandonSends(of: watch)
        watch.owner = sub
        return sub
    }

    /// Orphans whoever holds the lock (a send to a superseded or dropped owner, which may never return): the lock is released,
    /// the pump is cancelled and replaced on demand, and the orphan touches nothing when it wakes.
    private func abandonSends(of watch: Watch) {
        watch.pumpGeneration &+= 1
        watch.pumpTask?.cancel()
        watch.pumpTask = nil
        watch.pumping = false
        if watch.locked { handOff(watch) }
    }

    // MARK: Delivery

    private func deliver(root: String, _ paths: [String]) {
        guard let source = sources[root] else { return }
        for id in source.watchIDs {
            guard let watch = watches[id] else { continue }
            watch.add(paths)
            kick(watch)
        }
    }

    private func kick(_ watch: Watch) {
        guard watch.hasPending, !watch.pumping, watch.owner?.ready == true else { return }
        watch.pumping = true
        let generation = watch.pumpGeneration
        watch.pumpTask = Task { await self.pump(watch, generation) }
    }

    private func pump(_ watch: Watch, _ generation: UInt64) async {
        func current() -> Bool { watches[watch.id] === watch && watch.pumpGeneration == generation }
        while current(), watch.hasPending, let owner = watch.owner, owner.ready {
            let ticket = await lock(watch)
            guard current() else { unlock(watch, ticket); return }  // orphaned while queued
            var failed = false
            if watch.hasPending, let owner = watch.owner, owner.ready {
                let taken = watch.takePending()
                // On an encode failure the taken paths are lost, so fall back to a rescan.
                if let batch = (try? record(taken, in: watch)) ?? (try? record([watch.rescanMarker], in: watch)) {
                    do { try await owner.notify(.watchBatch, batch) } catch { failed = true }
                    guard current(), watch.lockEpoch == ticket else { return }  // orphaned mid-send: touch nothing
                    if failed { drop(owner, from: watch) }
                }
            }
            unlock(watch, ticket)
        }
        if current() { watch.pumping = false; watch.pumpTask = nil }
    }

    /// Appends a batch to the ring under the next seq.
    private func record(_ paths: [String], in watch: Watch) throws -> HostRPC.WatchBatch {
        let batch = HostRPC.WatchBatch(watchID: watch.id, seq: watch.ring.lastSeq + 1, paths: paths)
        // `ringPayload` is what the app's `ringCost` measures, so the two agree on what a full replay costs.
        watch.ring.append(try batch.ringPayload())
        return batch
    }

    /// Serialises sends per watch (FIFO) so a replay and the live pump never interleave. Returns the holder's ticket.
    private func lock(_ watch: Watch) async -> UInt64 {
        if !watch.locked {
            watch.locked = true
            watch.lockEpoch &+= 1
            return watch.lockEpoch
        }
        return await withCheckedContinuation { watch.waiters.append($0) }
    }

    /// Releases the lock if `ticket` still holds it (a forced release invalidates it).
    private func unlock(_ watch: Watch, _ ticket: UInt64) {
        guard watch.locked, watch.lockEpoch == ticket else { return }
        handOff(watch)
    }

    private func handOff(_ watch: Watch) {
        watch.lockEpoch &+= 1
        if watch.waiters.isEmpty {
            watch.locked = false
        } else {
            watch.waiters.removeFirst().resume(returning: watch.lockEpoch)
        }
    }

    // MARK: Lifetime

    /// Removes `sub` if it is still the owner, abandons any send to it, and arms the grace timer.
    private func drop(_ sub: Subscription, from watch: Watch) {
        guard watch.owner === sub else { return }
        watch.owner = nil
        abandonSends(of: watch)
        watch.graceGeneration &+= 1
        let id = watch.id, generation = watch.graceGeneration, grace = grace
        watch.grace?.cancel()
        watch.grace = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            await self?.expire(id, generation: generation)
        }
    }

    private func expire(_ id: UInt64, generation: UInt64) {
        guard let watch = watches[id], watch.owner == nil, watch.graceGeneration == generation else { return }
        remove(watch)
    }

    /// Frees the watch and its ring; the FSEvents stream stops with its last watch.
    private func remove(_ watch: Watch) {
        watch.grace?.cancel()
        watch.grace = nil
        abandonSends(of: watch)
        watches[watch.id] = nil
        guard let source = sources[watch.root] else { return }
        source.watchIDs.remove(watch.id)
        if source.watchIDs.isEmpty {
            source.task?.cancel()
            sources[watch.root] = nil
        }
    }
}

/// `watch.start`, `watch.ack`, `watch.resume` and `watch.stop` on the daemon's router.
///
/// Ordering: the reply to `watch.start` / `watch.resume` is queued before any `watch.batch` of that watch (live batches, the
/// replay and a fresh watch's rescan are all held back until `RequestContext.afterReply`). Watches are not `Idle` work: only
/// the requests themselves are. A connection's watches are detached (grace timer) when it closes.
struct WatchEndpoint: HostService {
    let service: WatchService
    private let hooked = Locked<Set<UInt64>>([])

    /// Seconds a watch outlives its last attached connection: 60, or `ALLOY_HOST_WATCH_GRACE` (TEST ONLY: lets tests shorten it;
    /// values outside 0.01 ... 3600 are ignored).
    static func configuredGrace() -> Duration {
        if let raw = ProcessInfo.processInfo.environment["ALLOY_HOST_WATCH_GRACE"], let seconds = Double(raw), (0.01 ... 3600).contains(seconds) {
            return .milliseconds(Int(seconds * 1000))
        }
        return .seconds(60)
    }

    /// Bytes of each watch's replay ring: 1 MiB, or `ALLOY_HOST_WATCH_RING_CAP` (TEST ONLY: lets tests overflow it cheaply; the
    /// service clamps it to at least 4096; values above 64 MiB are ignored).
    static func configuredRingCap() -> Int {
        if let raw = ProcessInfo.processInfo.environment["ALLOY_HOST_WATCH_RING_CAP"], let bytes = Int(raw), (1 ... (64 << 20)).contains(bytes) {
            return bytes
        }
        return WatchService.defaultRingCap
    }

    init(service: WatchService = .fsEvents(grace: WatchEndpoint.configuredGrace(), ringCap: WatchEndpoint.configuredRingCap())) {
        self.service = service
    }

    private func identify(_ connection: HostConnection) throws -> UUID {
        guard let identity = connection.identity else { throw JSONRPCErrors.invalid("hello first") }
        let token = connection.token, service = service
        if hooked.withLock({ $0.insert(token).inserted }) {
            connection.onClose { [hooked] in
                hooked.withLock { _ = $0.remove(token) }
                Task { await service.detach(client: identity.clientID, token: token) }
            }
        }
        return identity.clientID
    }

    private static func notifier(_ connection: HostConnection) -> HostNotify {
        { notification, value in try await connection.notify(notification, value) }
    }

    /// Every handler needs a `hello` first. `watch.ack` and `watch.stop` on a watch another connection owns fail with
    /// `notAttached`.
    func register(on router: RPCRouter) {
        let service = service
        router.register(.watch) { (connection, p: HostRPC.WatchStartParams) -> HostRPC.WatchStartResult in
            let client = try identify(connection)
            let token = connection.token
            let result = await service.start(p, client: client, token: token, notify: Self.notifier(connection), deferActivation: true)
            // A close hook that ran before the watch existed found nothing to detach.
            if connection.isClosed { await service.detach(client: client, token: token) }
            RequestContext.afterReply { Task { await service.activate(watchID: result.watchID, token: token) } }
            return result
        }
        router.register(.watchAck) { (connection, p: HostRPC.WatchAckParams) -> HostRPC.Empty in
            _ = try identify(connection)
            try await service.ack(p, token: connection.token)
            return HostRPC.Empty()
        }
        router.register(.watchStop) { (connection, p: HostRPC.WatchStopParams) -> HostRPC.Empty in
            _ = try identify(connection)
            try await service.stop(p, token: connection.token)
            return HostRPC.Empty()
        }
        router.register(.watchResume) { (connection, p: HostRPC.WatchResumeParams) -> HostRPC.WatchResumeResult in
            let client = try identify(connection)
            let token = connection.token
            let outcome = try await service.beginResume(p, client: client, token: token, notify: Self.notifier(connection))
            if connection.isClosed { await service.detach(client: client, token: token) }
            // `replay` drops its own subscriber when a send fails; nothing more to do here.
            RequestContext.afterReply { Task { try? await outcome.afterReply() } }
            return outcome.result
        }
    }
}
