import AlloyCore
import AlloyRPC
import Foundation

/// The `ProjectHost` of a project on another machine: every file, process, watch and search call goes to its `alloy-host`
/// daemon over an `SSHLink`, 1:1 with `HostRPC`, with `Data` over blobs.
///
/// Errors. Every call goes through `HostRPC.call`. A transport failure (a closed or timed-out link) and the host's own
/// `hostUnavailable` throw `HostUnavailable`; `takenOver`, `notAttached` and `writeInProgress` throw `HostAccessError`; a file
/// system or process error the host reports throws an `NSError` with the host's domain, code and description. The host's
/// `blobMissing` (a request blob it no longer holds, such as one past its 60 s TTL) and `unknownWatch` fail that one call: an
/// `NSError` in the `AlloyRemote` domain with the host's code, never `HostUnavailable`, so they don't turn a window offline. A method that
/// cannot throw returns its "unknown" value instead: `kind` `.other` (never `.missing`), `stamp` nil, `existingFiles` `[]`
/// (logged once per failure transition), `walkFiles` `([], true)`, `readForEditing` `.unreadable`, a run `status -1`.
///
/// Bounds. Fewer than 48 requests are outstanding per link (`maxOutstanding`; the daemon reads at most 64 ahead, so a
/// `$/cancelRequest` always gets through). Cancelling a caller's task cancels its request. Each response's blobs are claimed
/// as soon as the response arrives. Watch batches are coalesced per watch into one pending set of at most
/// `pendingByteCap` bytes (past it, one rescan), handed out when the consumer asks. A search stream holds at most
/// `maxSearchBatches` batches (see there). Notifications that arrive before their watch or search is known are held per id in
/// an `OrphanStore`.
///
/// Links. `replace(link:)` (a reconnect) takes over the new link and closes the old one: it owns that close. It re-attaches
/// every attached root without taking it over, publishes on `takenOver` the roots another Mac has meanwhile, and resumes the
/// other roots' watches from what they last delivered. Searches end with the link they ran on. A link is used once: never
/// pass `replace` a link this host has used before.
///
/// Watches. A `changes(root:)` stream ends only when its consumer goes away. A watch the host does not start or resume (a
/// timeout, a refusal) on a live link is parked and retried after `watchRetryDelays` (1, 2, 4, 8, 16, 30 s, then 30 s for
/// ever) for as long as that link is the current one; every `replace` runs parked watches again at once. A watch that
/// runs again after a failure hands its consumer a rescan first.
public final class RemoteHost: ProjectHost, @unchecked Sendable {
    /// Requests outstanding at once per link.
    static let maxOutstanding = 47
    /// The daemon's requests (`handle`) served at once per link.
    public static let maxClientRequests = 16
    /// Slots of `maxOutstanding` that watch starts and resumes may hold at once. Each can stay open for `lateReplyTimeout`, so
    /// a stalled daemon watch service must not be able to take every slot and starve saves.
    static let maxWatchCalls = 8
    /// `fs.walkFiles`, `fs.existingFiles`, `fs.list`: 100,000 paths on a slow disk, then a multi-MB listing blob over ssh.
    static let listingTimeout: Duration = .seconds(120)
    /// Calls that carry file bytes (reads and writes up to the 64 MiB blob cap): the reply follows the blob over ssh.
    static let dataTimeout: Duration = .seconds(120)
    /// `fs.remove`, `fs.move`, `fs.createDirectory`: a recursive remove (or a move across volumes) of a large tree must not be
    /// reported as `HostUnavailable` while it is still running.
    static let treeTimeout: Duration = .seconds(300)
    /// `proc.loginPATH`, `proc.locate`: up to two login shells of 5 s each on the host.
    static let shellTimeout: Duration = .seconds(30)
    /// `search.start`: decodes a paths listing of up to 100,000 entries before it answers.
    static let searchStartTimeout: Duration = .seconds(60)
    /// `project.attach`: waits up to 10 s for a write of the previous owner (then `writeInProgress`).
    static let attachTimeout: Duration = .seconds(30)
    /// Re-attaches and watch runs in flight at once during `replace` and `attach`, so a stalled link costs one timeout per
    /// four roots or watches rather than one each.
    static let reattachParallelism = 4
    /// `watch.start`, `watch.resume`: how long an attempt waits for its answer before it counts as failed and the watch is
    /// parked. The request itself stays in flight for `lateReplyTimeout`, so a late answer is adopted (or its host watch
    /// stopped), never leaked; a watch has at most one such request at a time.
    static let watchTimeout: Duration = .seconds(30)
    static let lateReplyTimeout: Duration = .seconds(600)
    /// Attempt times kept for tests.
    static let maxRecordedAttempts = 64
    /// The waits between retries of a parked watch; the last repeats.
    static let defaultWatchRetryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)]
    /// A watch's coalesced paths waiting for its consumer never exceed this many bytes; past it they collapse to a rescan. The
    /// daemon's replay ring: a full replay after a resume fits.
    static let pendingByteCap = HostRPC.watchRingCap
    /// The batches a search stream can hold. The host's engine stops at `SearchLimits.maxFiles` files with matches (and at
    /// `maxResults` matches, which the daemon clamps to `AlloySettings.searchResultRange`), and every batch before the last
    /// carries at least one file; plus the last, plus an eviction notice. A stream that would hold more ends (without a
    /// finished batch) and its search is cancelled on the host.
    static let maxSearchBatches = SearchLimits().maxFiles + 2

    public let target: SSHTarget
    let watchRetryDelays: [Duration]
    public var id: HostID { .remote(alias: target.alias) }
    public var fs: any HostFileSystem { RemoteFileSystem(host: self) }
    public var processes: any HostProcesses { RemoteProcesses(host: self) }

    /// Lock order: never held while a `RemoteStream` lock is taken (collect streams under it, call them after releasing it).
    private let lock = NSLock()
    private var state: State

    /// One link and what belongs to it.
    final class Connection: @unchecked Sendable {
        let link: SSHLink
        let generation: UInt64
        let gate = RequestGate(capacity: RemoteHost.maxOutstanding)
        /// Taken by a watch call before `gate`, so held watch calls never hold more than `maxWatchCalls` of its slots.
        let watchGate = RequestGate(capacity: RemoteHost.maxWatchCalls)
        /// Set once the link's notification handler is installed; every call waits for it.
        let ready: Task<Void, Never>
        /// The daemon's requests this link is serving; they end with it.
        let clientRequests = ClientRequests(limit: RemoteHost.maxClientRequests)
        private let lock = NSLock()
        private var hasEnded = false
        private var retired = false
        private var sleepers: [UInt64: CheckedContinuation<Void, Never>] = [:]
        private var woken: Set<UInt64> = []
        private var nextSleeper: UInt64 = 0

        init(link: SSHLink, generation: UInt64, host: RemoteHost) {
            self.link = link
            self.generation = generation
            let requests = clientRequests
            ready = Task { [weak host] in
                await link.rpc.onNotification { [weak host] method, params in
                    if method == "$/cancelRequest", let id = params?["id"]?.intValue {
                        requests.cancel(id)
                        return
                    }
                    host?.notified(method, params, generation: generation)
                }
                // The daemon's requests (`handle`): at most `maxClientRequests` run at once, the rest are answered `clientBusy`
                // at once. The read loop is never held, so the client's own calls on this link keep completing.
                await link.rpc.onRawRequest { [weak host] request in
                    guard let host else { return RemoteHost.refusal(request.method) }
                    return await requests.serve(request) { await host.serveClientRequest(request) }
                }
            }
        }

        /// The link has reported its end.
        var ended: Bool { lock.withLock { hasEnded } }
        func markEnded() {
            lock.withLock { hasEnded = true }
            retire()
            // The daemon's requests of a link that ended have no one to answer: a handler that waits on the user (a protected-write
            // approval card) is cancelled, so the card is withdrawn instead of staying open for an answer nobody will receive.
            clientRequests.cancelAll()
        }

        /// `replace` moved on, or the link ended: retry waits on this connection end now.
        func retire() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                retired = true
                defer { sleepers = [:] }
                return Array(sleepers.values)
            }
            for waiter in waiting { waiter.resume() }
        }

        /// Waits `delay`; returns early when the connection is retired. True when the wait ran out on a live connection.
        func sleep(for delay: Duration) async -> Bool {
            let id = lock.withLock { () -> UInt64 in nextSleeper += 1; return nextSleeper }
            let timer = Task { [weak self] in
                guard (try? await Task.sleep(for: delay)) != nil else { return }  // cancelled: the wait is already over
                self?.wake(id)
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let now = lock.withLock { () -> Bool in
                        if retired || Task.isCancelled || woken.remove(id) != nil { return true }
                        sleepers[id] = continuation
                        return false
                    }
                    if now { continuation.resume() }
                }
            } onCancel: { wake(id) }
            timer.cancel()
            return lock.withLock { () -> Bool in
                woken.remove(id)
                return !retired && !hasEnded
            } && !Task.isCancelled
        }

        /// Ends every wait on this connection now, as if its delay had run out (a user's "Retry now"): retry loops run
        /// their next attempt at once.
        func wakeAll() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                defer { sleepers = [:] }
                return Array(sleepers.values)
            }
            for waiter in waiting { waiter.resume() }
        }

        private func wake(_ id: UInt64) {
            let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                if let waiter = sleepers.removeValue(forKey: id) { return waiter }
                woken.insert(id)  // before the wait was queued: it returns at once
                return nil
            }
            waiter?.resume()
        }
    }

    /// The daemon requests a link is serving, by request id: a bounded set, so a stuck handler cannot take the link's other work
    /// with it. `$/cancelRequest` cancels the handler's task and frees its permit at once, even if the handler ignores it.
    final class ClientRequests: @unchecked Sendable {
        private let limit: Int
        private let lock = NSLock()
        /// A slot is reserved before the handler's task exists (`task` nil until then).
        private struct Slot { var task: Task<RawResponse, Never>? }
        private var running: [Int: Slot] = [:]
        /// Ids a `$/cancelRequest` named before their request's slot was reserved: the request does not run. A cancel that
        /// arrives later (the slot reserved, the handler's task created) only cancels that task. Bounded; ids are never reused
        /// by the daemon, so a stale entry is harmless.
        private var cancelledEarly: Set<Int> = []
        private var anonymous = 0
        private static let maxCancelledEarly = 256

        init(limit: Int) { self.limit = limit }

        var count: Int { lock.withLock { running.count } }

        func serve(_ request: RawRequest, _ work: @escaping @Sendable () async -> RawResponse) async -> RawResponse {
            enum Admission { case busy, cancelled, admitted(Int) }
            let admission = lock.withLock { () -> Admission in
                let key = request.id.intValue ?? { anonymous -= 1; return anonymous }()
                if cancelledEarly.remove(key) != nil { return .cancelled }
                // The slot is taken before the handler starts: a refused request never runs it.
                guard running.count < limit else { return .busy }
                running[key] = Slot()
                return .admitted(key)
            }
            switch admission {
            case .busy:
                return RawResponse(result: .failure(JSONRPCError(code: HostRPC.ErrorCode.clientBusy.rawValue,
                                                                 message: "too many requests in flight on the client")))
            case .cancelled:
                return RawResponse(result: .failure(JSONRPCError(code: JSONRPCError.requestCancelled, message: "cancelled")))
            case .admitted(let key):
                let task = Task { await work() }
                let early = lock.withLock { () -> Bool in
                    if running[key] != nil { running[key]?.task = task; return false }
                    return cancelledEarly.remove(key) != nil  // a cancel that landed in the gap is applied to the task only
                }
                if early { task.cancel() }
                let response = await task.value
                lock.withLock { if running[key]?.task == task { running[key] = nil } }
                return response
            }
        }

        /// Cancels every handler task that is running (the link ended).
        func cancelAll() {
            let tasks = lock.withLock { running.values.compactMap(\.task) }
            for task in tasks { task.cancel() }
        }

        func cancel(_ id: Int) {
            let task = lock.withLock { () -> Task<RawResponse, Never>? in
                if let slot = running.removeValue(forKey: id) {
                    if slot.task == nil { remember(id) }
                    return slot.task
                }
                remember(id)
                return nil
            }
            task?.cancel()
        }

        private func remember(_ id: Int) {
            if cancelledEarly.count >= Self.maxCancelledEarly, let any = cancelledEarly.first { cancelledEarly.remove(any) }
            cancelledEarly.insert(id)
        }
    }

    /// A link this host has used, held weakly so a reused one can be refused.
    private final class UsedLink {
        weak var link: SSHLink?
        init(_ link: SSHLink) { self.link = link }
    }

    private struct State {
        /// Set in `init` right after `self` exists, never nil after.
        var connection: Connection {
            get {
                guard let connection = storedConnection else { preconditionFailure("State.connection read before init installed it") }
                return connection
            }
            set { storedConnection = newValue }
        }
        private var storedConnection: Connection?
        var generation: UInt64 = 1
        /// Roots this Mac has attached and still owns.
        var attached: Set<String> = []
        /// Roots another Mac took over: not re-attached on a reconnect, their watches not resumed until `attach` again.
        var lost: Set<String> = []
        /// Attached roots whose re-attach on the current link failed (not refused) and is being retried: not owned until
        /// it succeeds.
        var reattaching: Set<String> = []
        var watches: [UInt64: RemoteWatch] = [:]
        /// Watches a reconnect did not resume because another Mac has their root (tokens); `attach` resumes them.
        var parked: Set<UInt64> = []
        var searches: [UInt64: RemoteSearch] = [:]
        var nextToken: UInt64 = 0
        /// Watches and searches of the current link, by the host's id.
        var routedWatches: [UInt64: RemoteWatch] = [:]
        var routedSearches: [UInt64: RemoteSearch] = [:]
        var orphanWatchBatches = OrphanStore<HostRPC.WatchBatch>()
        var orphanSearchBatches = OrphanStore<SearchBatch>()
        var takenOverSubscribers: [UUID: AsyncStream<String>.Continuation] = [:]
        /// Each attached root (as this Mac spells it) -> the root as the host keys it (`AttachResult.root`), for `projectStore`.
        var realRoots: [String: String] = [:]
        var reattachedSubscribers: [UUID: AsyncStream<String>.Continuation] = [:]
        var existingFilesFailing = false
        var usedLinks: [UsedLink] = []
        /// Test hooks: `watch.start`/`watch.resume` calls to fail, and when each attempt began.
        #if DEBUG
        var watchFaults = 0
        /// Test hook: watch calls wait (holding a slot of each gate) until this is cleared.
        var watchStall = false
        #endif
        var attachFaults = 0
        #if DEBUG
        /// Test hook (`overrideWhileAwayCursor`): what `supportsWhileAwayCursor` answers instead of the daemon's hello.
        var whileAwayCursorOverride: Bool?
        /// Test hook (`failNextReplaces`): `replaceAtomically` calls left to fail as a timeout would.
        var replaceFaults = 0
        #endif
        var watchAttempts: [ContinuousClock.Instant] = []
        /// Each parked watch's retry loop (`runWatch`), by token: `stop` and a takeover end it at once.
        var retryLoops: [UInt64: (id: UUID, task: Task<Void, Never>)] = [:]
        /// Each watch's start or resume in flight (`WatchCall`), by token: at most one per watch.
        var watchCalls: [UInt64: WatchCall] = [:]
        /// Handlers of the daemon's requests (`handle`), shared by every link.
        var clientHandlers: [HostRPC.ClientMethod: ClientHandler] = [:]
        /// Runs after a root is attached again on a new link, before its watches resume (`onReattached`).
        var reattachHook: (@Sendable (String) async -> Void)?
        /// Open streams (`attachStream`), re-attached on every `replace`.
        var streams: [UUID: RemoteStream] = [:]
        #if DEBUG
        var streamAttachFaults = 0
        var takeoverCollectedHook: (@Sendable () -> Void)?
        #endif
    }

    public convenience init(target: SSHTarget, link: SSHLink) {
        self.init(target: target, link: link, watchRetryDelays: Self.defaultWatchRetryDelays)
    }

    /// `watchRetryDelays` (non-empty; the last repeats) is for tests.
    init(target: SSHTarget, link: SSHLink, watchRetryDelays: [Duration]) {
        precondition(!watchRetryDelays.isEmpty, "watchRetryDelays must not be empty")
        self.target = target
        self.watchRetryDelays = watchRetryDelays
        state = State()
        // The connection's notification handler needs `self`.
        let connection = Connection(link: link, generation: 1, host: self)
        state.connection = connection
        state.usedLinks = [UsedLink(link)]
        watchEnd(of: connection)
    }

    private var current: Connection { lock.withLock { state.connection } }

    /// `host.hello` of the current link.
    var currentHello: HostRPC.HelloResult { current.link.hello }

    /// The current link's generation, for tests.
    var currentGeneration: UInt64 { current.generation }

    // MARK: - ProjectHost

    public func changes(root: URL) -> any FileChangeSource { RemoteChanges(host: self, root: Self.plain(root.path)) }

    /// The store is named for the root as the host keys it (`AttachResult.root`, its real path), so every spelling of one
    /// project (a symlink, its target) shares one store; before the first attach answers, for the root as given.
    public func projectStore(root: URL, appSupport: URL) -> URL {
        let path = Self.plain(root.path)
        let (storeRoot, real) = lock.withLock { (state.connection.link.hello.storeRoot, state.realRoots[path]) }
        return URL.hostPath(storeRoot, isDirectory: true)
            .appendingHostPath(ProjectStoreKey.of(root: real ?? root.path), isDirectory: true)
    }

    /// What `project.attach` answered for `root` (the host's real path), as `projectStore` names the store by it.
    public func attachedRealRoot(of root: URL) -> String? {
        let path = Self.plain(root.path)
        return lock.withLock { state.realRoots[path] }
    }

    public func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                       maxResults: Int) -> AsyncStream<SearchBatch> {
        let params = (root: root.path, query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated,
                      maxResults: maxResults)
        return makeSearchStream { search in
            Task { [weak self] in
                await self?.startSearch(search, root: params.root, query: params.query, paths: params.paths, exclude: params.exclude,
                                        indexTruncated: params.indexTruncated, maxResults: params.maxResults)
            }
        }
    }

    /// Registers a search and returns its stream; `start` begins it (and returns the task that does).
    private func makeSearchStream(start: (RemoteSearch) -> Task<Void, Never>) -> AsyncStream<SearchBatch> {
        let (stream, continuation) = AsyncStream<SearchBatch>.makeStream(bufferingPolicy: .bufferingOldest(Self.maxSearchBatches))
        let search = RemoteSearch(continuation: continuation)
        lock.withLock {
            state.nextToken += 1
            search.token = state.nextToken
            state.searches[search.token] = search
        }
        let task = start(search)
        continuation.onTermination = { [weak self] _ in
            task.cancel()
            // Not inline: a consumer that is cancelled while suspended in `next()` runs this under its task's status lock, and
            // `endSearch` takes the host's lock, which `notified` holds while it yields a batch that resumes that task (resuming
            // needs the status lock): a deadlock. The hop keeps the order that matters: `endLocked` takes the search out of the
            // tables once, under the lock, so a batch after the cancel finds no search, and `search.cancel` is sent from there
            // once. (Yielding outside the lock instead would have to keep batch order across threads; the hop does not.)
            guard let host = self else { return }
            DispatchQueue.global().async { host.endSearch(search, cancelOnHost: true) }
        }
        return stream
    }

    /// For tests: a search that is already routed as `id` (as if the host had answered `search.start`), so batches can be fed to
    /// it with `notified` at once.
    func routedSearchStreamForTests(id: UInt64) -> AsyncStream<SearchBatch> {
        makeSearchStream { search in
            lock.withLock {
                search.searchID = id
                search.generation = state.connection.generation
                state.routedSearches[id] = search
            }
            return Task {}
        }
    }

    // MARK: - Sessions

    /// `project.attach` with `takeOver: true` (the user opened the project, or chose "Reopen here"). Returns the name of the
    /// Mac that had it, if any. Every watch under the root that is not running (stopped by a takeover, or waiting for a
    /// re-attach) runs at once.
    public func attach(root: URL) async throws -> String? {
        let path = Self.plain(root.path)
        let result: HostRPC.AttachResult = try await call(.attach, HostRPC.AttachParams(root: path, takeOver: true),
                                                          timeout: Self.attachTimeout)
        let (connection, watches, candidates, wasLost) = lock.withLock { () -> (Connection, [RemoteWatch], [RemoteStream], Set<UUID>) in
            noteRealRootLocked(result.root, for: path)
            // Streams under the root, spelled as it is attached or as the host keys it: parked ones (their root taken, or their attach not
            // made) resume below.
            let real = result.root
            let candidates = state.streams.values.filter { stream in
                Self.contains(path, stream.root) || real.map { Self.contains($0, stream.root) } == true
            }
            let wasLost = Set(candidates.filter { isLostLocked($0.root) }.map(\.id))
            state.attached.insert(path)
            state.lost.remove(path)
            state.reattaching.remove(path)
            let watches = state.watches.values.filter { Self.contains(path, $0.root) }.sorted { $0.token < $1.token }
            for watch in watches { state.parked.remove(watch.token) }
            return (state.connection, watches, candidates, wasLost)
        }
        // `isBound` takes the stream's lock: read outside the host's.
        let streams = candidates.filter { stream in !stream.isBound || wasLost.contains(stream.id) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        await Self.forEach(watches, limit: Self.reattachParallelism) { [self] in await runWatch($0, on: connection) }
        await Self.forEach(streams, limit: Self.reattachParallelism) { [self] in await resumeStream($0, on: connection) }
        return result.takenOverFrom
    }

    /// Whether this Mac has `root` attached on the current link: no other Mac has taken it over, and its re-attach after
    /// the last reconnect did not fail (a failed one is retried; see `reattached`). Up to date once `attach` or `replace`
    /// returns (a re-attach that was refused or failed is recorded before `replace` returns), so a window that sees its
    /// connection come back asks this before it calls itself online.
    public func owns(root: URL) -> Bool {
        let path = Self.plain(root.path)
        return lock.withLock { state.attached.contains(path) && !state.lost.contains(path) && !state.reattaching.contains(path) }
    }

    /// Runs `hook(root)` each time a reconnect has attached `root` again, before its watches resume (the root as this Mac spells it).
    /// At most one; nil removes it. A slow hook delays the reconnect, so it must be bounded.
    public func onReattached(_ hook: (@Sendable (String) async -> Void)?) { lock.withLock { state.reattachHook = hook } }

    /// Runs the waiting retries of the current link now (a failed re-attach, a parked watch) instead of after their delay.
    public func retryNow() { current.wakeAll() }

    /// A root whose failed re-attach has now succeeded (it is owned again). Each access is a new subscription.
    public var reattached: AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(16))
        let id = UUID()
        lock.withLock { state.reattachedSubscribers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = lock.withLock { self.state.reattachedSubscribers.removeValue(forKey: id) }
        }
        return stream
    }

    /// The name of the Mac that took over an attached root (`project.takenOver`, or a refused re-attach on reconnect).
    /// Each access is a new subscription.
    public var takenOver: AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(16))
        let id = UUID()
        lock.withLock { state.takenOverSubscribers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = lock.withLock { self.state.takenOverSubscribers.removeValue(forKey: id) }
        }
        return stream
    }

    /// Moves to a new link (C3, on reconnect), and closes the old one: `replace` owns that close, so calls still waiting on
    /// the old link fail at once with `HostUnavailable` instead of waiting for their timeouts. The old link's `closed` then
    /// fires with nil (a clean close): it is not a reason to reconnect. Returns once the old link is closed and the new one has
    /// re-attached and made one attempt at each watch (a watch that fails is parked and retried in the background).
    ///
    /// Never reuse a link: `link` must be fresh. One that has ended (closed, or its ssh gone), or that this host has used
    /// before (the current one, or one an earlier `replace` retired), is refused with `HostUnavailable` and changes nothing.
    ///
    /// Searches of the old link end. Every attached root is re-attached with `takeOver: false` (see `reattach`): a root
    /// another Mac owns now is published on `takenOver` and its watches stay parked (until `attach`); a root whose re-attach
    /// fails otherwise is retried with backoff, and its watches run once it is attached. Every other watch resumes from the
    /// last batch it delivered (a fresh watch, and its rescan, when the host lost it).
    public func replace(link: SSHLink) async throws {
        guard !link.isEnded else { throw HostUnavailable() }
        let swapped = lock.withLock { () -> (new: Connection, old: Connection, roots: [String], ended: [RemoteSearch])? in
            state.usedLinks.removeAll { $0.link == nil }
            guard !state.usedLinks.contains(where: { $0.link === link }) else { return nil }
            state.usedLinks.append(UsedLink(link))
            let old: Connection = state.connection
            state.generation += 1
            let connection = Connection(link: link, generation: state.generation, host: self)
            state.connection = connection
            state.routedWatches = [:]
            state.routedSearches = [:]
            state.orphanWatchBatches.removeAll()
            state.orphanSearchBatches.removeAll()
            let ended = state.searches.values.filter { $0.generation != connection.generation }
            return (connection, old, state.attached.sorted(), ended)
        }
        guard let swapped else { throw HostUnavailable() }
        let connection = swapped.new
        swapped.old.retire()
        watchEnd(of: connection)
        for search in swapped.ended { endSearch(search, cancelOnHost: false) }
        AlloyLog.logger(.remote).notice("host link replaced, re-attaching \(swapped.roots.count, privacy: .public) root(s)")
        let oldLink = swapped.old.link
        let closing = Task { await oldLink.close() }
        await reattach(swapped.roots, on: connection)
        await reattachStreams(on: connection)
        await closing.value
    }

    /// With the lock held: records the host's answer for `path`. An answer equal to the spelling (the host could not resolve the path and
    /// gave it back) is not a real root learned, and never replaces one that was: the store's directory is named by it.
    private func noteRealRootLocked(_ real: String?, for path: String) {
        guard let real else { return }
        if Self.plain(real) == path, state.realRoots[path] != nil { return }
        state.realRoots[path] = real
    }

    /// Test hook: what a `project.attach` answer does to the root learned for `path`.
    func noteRealRootForTests(_ real: String?, for path: String) { lock.withLock { noteRealRootLocked(real, for: path) } }

    /// With the lock held: whether `root` (a stream's) lies under a root this Mac lost, as the root is spelled in the attach or as the host
    /// keys it (`realRoots`): a stream made with the host's spelling of the folder parks with the attach's.
    private func isLostLocked(_ root: String) -> Bool {
        state.lost.contains { lost in Self.contains(lost, root) || state.realRoots[lost].map { Self.contains($0, root) } == true }
    }

    /// `retried`: the root's earlier re-attach had failed and was being retried (it was not owned meanwhile): the caller publishes
    /// `reattached` once it has run the reattach hook, never before.
    private enum AttachOutcome: Sendable { case attached(retried: Bool), takenOver(String), failed }

    /// `project.attach {takeOver: false}` of `root` on `connection`, as an outcome. A takeover is recorded (the root is lost)
    /// and published here.
    private func reattachOne(_ root: String, on connection: Connection) async -> AttachOutcome {
        let faulted = lock.withLock { () -> Bool in
            guard state.attachFaults > 0 else { return false }
            state.attachFaults -= 1
            return true
        }
        if faulted { return .failed }
        do {
            let result: HostRPC.AttachResult = try await call(.attach, HostRPC.AttachParams(root: root, takeOver: false),
                                                              on: connection, timeout: Self.attachTimeout)
            let wasRetrying = lock.withLock { () -> Bool in
                noteRealRootLocked(result.root, for: root)
                return state.reattaching.remove(root) != nil
            }
            return .attached(retried: wasRetrying)
        } catch HostAccessError.takenOver(let by) {
            let seen = resumeTokens()
            let parked = lock.withLock { () -> [RemoteStream] in
                state.attached.remove(root)
                state.lost.insert(root)
                state.reattaching.remove(root)
                return state.streams.values.filter { isLostLocked($0.root) }
            }
            cancelResumes(of: parked, seen: seen)
            AlloyLog.logger(.remote).notice("project taken over by \(by ?? "another client", privacy: .private)")
            publishTakenOver(by ?? "")
            return .takenOver(by ?? "")
        } catch {
            return .failed
        }
    }

    /// Re-attaches `roots` on the new link (`reattachParallelism` at a time), then runs every watch whose root is attached
    /// (also `reattachParallelism` at a time). A root another Mac took parks its watches. A root whose attach fails otherwise
    /// (a timeout, `writeInProgress`, the host's own `hostUnavailable`) parks its watches in an attach retry loop with the
    /// watch backoff (`watchRetryDelays`), for as long as the link is current; once the attach succeeds its watches run, with a
    /// rescan. The other roots carry on.
    private func reattach(_ roots: [String], on connection: Connection) async {
        let outcomes = await Self.map(roots, limit: Self.reattachParallelism) { [self] root in
            (root, await reattachOne(root, on: connection))
        }
        // Before any watch runs: what a window must take in first (the writes agents made while the link was down) is in before the
        // watches report those files as outside edits.
        if let hook = lock.withLock({ state.reattachHook }), isCurrent(connection) {
            for (root, outcome) in outcomes.sorted(by: { $0.0 < $1.0 }) {
                guard case .attached = outcome else { continue }
                await hook(root)
            }
        }
        // A root that was not owned until now is owned again: said only after the hook (what a window takes in first).
        for (root, outcome) in outcomes.sorted(by: { $0.0 < $1.0 }) {
            if case .attached(retried: true) = outcome { publishReattached(root) }
        }
        let failed = outcomes.compactMap { root, outcome -> String? in
            if case .failed = outcome { return root }
            return nil
        }.sorted()
        let runnable = lock.withLock { () -> [RemoteWatch] in
            guard state.connection === connection else { return [] }
            // Not owned until a retry attaches it: recorded before `replace` returns. Only for the current link, so a stale
            // link's failure never marks a root not owned.
            state.reattaching.formUnion(failed)
            var runnable: [RemoteWatch] = []
            for watch in state.watches.values {
                if state.lost.contains(where: { Self.contains($0, watch.root) }) {
                    state.parked.insert(watch.token)
                } else if failed.contains(where: { Self.contains($0, watch.root) }) {
                    watch.markMissed()  // waits for its root's attach (below), then rescans
                } else {
                    runnable.append(watch)
                }
            }
            return runnable.sorted { $0.token < $1.token }
        }
        for root in failed { retryAttach(root, on: connection) }
        await Self.forEach(runnable, limit: Self.reattachParallelism) { [self] in await runWatch($0, on: connection) }
    }

    /// The attach retry loop of a root whose re-attach failed on a live link: waits, attaches again, and once that works runs
    /// the root's watches. Ends when the link is no longer current (the next `replace` re-attaches again) or another Mac has
    /// the root.
    private func retryAttach(_ root: String, on connection: Connection) {
        let delays = watchRetryDelays
        Task { [weak self, connection] in
            var attempt = 0
            while true {
                let delay = delays[min(attempt, delays.count - 1)]
                attempt += 1
                guard await connection.sleep(for: delay), let self else { return }
                switch await reattachOne(root, on: connection) {
                case .failed:
                    continue
                case .takenOver:
                    lock.withLock {
                        for watch in state.watches.values where Self.contains(root, watch.root) { state.parked.insert(watch.token) }
                    }
                    return
                case .attached(let retried):
                    if let hook = lock.withLock({ state.reattachHook }), isCurrent(connection) { await hook(root) }
                    if retried { publishReattached(root) }  // after the hook, as `reattach` does
                    let watches = lock.withLock { () -> [RemoteWatch] in
                        guard state.connection === connection else { return [] }
                        return state.watches.values.filter { watch in
                            Self.contains(root, watch.root) && !state.lost.contains { Self.contains($0, watch.root) }
                        }.sorted { $0.token < $1.token }
                    }
                    await Self.forEach(watches, limit: Self.reattachParallelism) { [self] in await runWatch($0, on: connection) }
                    return
                }
            }
        }
    }

    /// Runs `body` for each item, at most `limit` at once; the results in completion order.
    static func map<T: Sendable, R: Sendable>(_ items: [T], limit: Int, _ body: @escaping @Sendable (T) async -> R) async -> [R] {
        await withTaskGroup(of: R.self) { group in
            var results: [R] = []
            var running = 0
            for item in items {
                if running == limit, let result = await group.next() {
                    results.append(result)
                    running -= 1
                }
                group.addTask { await body(item) }
                running += 1
            }
            for await result in group { results.append(result) }
            return results
        }
    }

    /// Runs `body` for each item, at most `limit` at once.
    static func forEach<T: Sendable>(_ items: [T], limit: Int, _ body: @escaping @Sendable (T) async -> Void) async {
        _ = await map(items, limit: limit, body)
    }

    // MARK: - Calls

    /// `HostRPC.call` on the current link, holding one of its request slots, with errors mapped (see the type comment).
    func call<P: Encodable, R: Decodable>(_ method: HostRPC.Method, _ params: P, timeout: Duration? = nil) async throws -> R {
        try await call(method, params, on: current, timeout: timeout)
    }

    func call<P: Encodable, R: Decodable>(_ method: HostRPC.Method, _ params: P, on connection: Connection,
                                          timeout: Duration? = nil) async throws -> R {
        try await withConnection(connection) { c in try await HostRPC.call(method, params, on: c.link.rpc, timeout: timeout) }
    }

    /// Runs `body` (blob sends, one call, the claims of its reply's blobs) on `connection` while holding a request slot.
    func withConnection<T>(_ connection: Connection? = nil, _ body: (Connection) async throws -> T) async throws -> T {
        let connection = connection ?? current
        await connection.ready.value
        do { try await connection.gate.acquire() } catch { throw Self.mapped(error) }
        defer { connection.gate.release() }
        do { return try await body(connection) } catch { throw Self.mapped(error) }
    }

    /// The most request slots held at once on the current link, for tests.
    var requestPeak: Int { current.gate.peak }

    /// The error a host call throws to its caller.
    static func mapped(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError, is HostUnavailable, is HostAccessError: return error
        case let remote as HostRPCRemoteError:
            switch remote.hostError {
            case .hostUnavailable?: return HostUnavailable()
            // One call's failure on a link that works: not a reason to call the host unusable.
            case .blobMissing?, .unknownWatch?, .unknownStream?: return describedError(domain: "AlloyRemote", code: remote.code, remote.message)
            case .takenOver?: return HostAccessError.takenOver(by: remote.data?["by"]?.stringValue)
            case .notAttached?: return HostAccessError.notAttached
            case .writeInProgress?: return HostAccessError.writeInProgress(remote.message)
            case .blobTooLarge?: return describedError(domain: "AlloyRemote", code: remote.code, "larger than 64 MB")
            case nil:
                if remote.code == JSONRPCError.requestCancelled { return CancellationError() }
                if let domain = remote.data?["domain"]?.stringValue, let code = remote.data?["code"]?.intValue {
                    return describedError(domain: domain, code: code, remote.message)
                }
                return describedError(domain: "AlloyRemote", code: remote.code, remote.message)
            }
        case let local as HostRPCError where local == .blobTooLarge:
            return describedError(domain: "AlloyRemote", code: HostRPCError.blobTooLarge.code, "larger than 64 MB")
        default:
            // The link itself: `JSONRPCError` (closed, timed out), `MuxError`, a blob that never came, an unreadable reply.
            return HostUnavailable()
        }
    }

    private static func describedError(domain: String, code: Int, _ message: String) -> NSError {
        NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Sends `data` as a blob on `connection`'s link.
    static func blob(_ data: Data, on connection: Connection) async throws -> HostRPC.BlobRef {
        try await connection.link.sendBlob(data)
    }

    /// `items` as a `Listing` on `connection`'s link (a blob past 1,000 entries).
    static func listing<T: Codable & Sendable>(_ items: [T], on connection: Connection) async throws -> HostRPC.Listing<T> {
        try await HostRPC.Listing<T>.encode(items, blobs: connection.link.blobs, over: connection.link.blobChannel)
    }

    /// Logs the first failure of `existingFiles` after a success (or at all), and nothing more until one succeeds.
    func noteExistingFiles(failed: Bool) {
        let log = lock.withLock { () -> Bool in
            defer { state.existingFilesFailing = failed }
            return failed && !state.existingFilesFailing
        }
        if log { AlloyLog.logger(.remote).error("existingFiles failed: the host did not answer; treating every file as missing") }
    }

    /// A path without a trailing slash (but "/" stays "/").
    static func plain(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// Whether `path` is `root` or below it, lexically on normalized paths.
    static func contains(_ root: String, _ path: String) -> Bool {
        let root = ProjectStoreKey.normalize(root), path = ProjectStoreKey.normalize(path)
        if root == "/" { return path.hasPrefix("/") }
        return path == root || path.hasPrefix(root + "/")
    }

    // MARK: - Notifications

    /// Runs on the link's read loop: must not block. Notifications of a superseded link are ignored. Routing and delivery
    /// happen under the host's lock, the same lock under which `adopt` hands over a watch's early batches, so a newer batch
    /// can never overtake older ones.
    func notified(_ method: String, _ params: JSONValue?, generation: UInt64) {
        guard let params, let body = try? JSONEncoder().encode(params) else { return }
        switch HostRPC.Notification(rawValue: method) {
        case .watchBatch?:
            guard let batch = try? JSONDecoder().decode(HostRPC.WatchBatch.self, from: body) else { return }
            lock.withLock {
                guard state.connection.generation == generation else { return }
                if let watch = state.routedWatches[batch.watchID] {
                    watch.deliver(batch)
                } else {
                    state.orphanWatchBatches.add(batch, id: batch.watchID, seq: batch.seq, bytes: batch.orphanBytes)
                }
            }
        case .searchBatch?:
            guard let message = try? JSONDecoder().decode(HostRPC.SearchBatchMessage.self, from: body) else { return }
            let ended = lock.withLock { () -> EndedSearch? in
                guard state.connection.generation == generation else { return nil }
                guard let search = state.routedSearches[message.searchID] else {
                    state.orphanSearchBatches.add(message.batch, id: message.searchID, bytes: message.batch.orphanBytes)
                    return nil
                }
                return offerLocked(message.batch, to: search)
            }
            if let ended { finish(ended) }
        case .takenOver?:
            guard let note = try? JSONDecoder().decode(HostRPC.TakenOver.self, from: body) else { return }
            let seen = resumeTokens()
            let (mine, parked) = lock.withLock { () -> (Bool, [RemoteStream]) in
                guard state.connection.generation == generation else { return (false, []) }
                // The notice names the root as the latest attach spelled it; a window that attached the same folder by
                // another spelling (a symlink, `..`, another case) is matched by the real root the host keyed it by.
                let realRoots = state.realRoots, noteReal = realRoots[note.root]
                let affected = { (root: String) -> Bool in
                    if Self.contains(root, note.root) || Self.contains(note.root, root) { return true }
                    let real = realRoots[root]
                    if let real, Self.contains(real, note.root) || Self.contains(note.root, real) { return true }
                    guard let noteReal else { return false }
                    return Self.contains(root, noteReal) || Self.contains(noteReal, root)
                        || real.map { Self.contains($0, noteReal) || Self.contains(noteReal, $0) } == true
                }
                let mine = state.attached.contains(where: affected)
                for root in state.attached where affected(root) {
                    state.attached.remove(root)
                    state.lost.insert(root)
                }
                // Its watches park: those running keep delivering, those retrying stop until `attach` ("Reopen here").
                for watch in state.watches.values where state.lost.contains(where: { Self.contains($0, watch.root) }) {
                    state.parked.insert(watch.token)
                    state.retryLoops.removeValue(forKey: watch.token)?.task.cancel()
                }
                let parked = state.streams.values.filter { isLostLocked($0.root) }
                return (mine, parked)
            }
            cancelResumes(of: parked, seen: seen)
            if mine { publishTakenOver(note.by) }
        case nil:
            return
        }
    }

    private func publishReattached(_ root: String) {
        let subscribers = lock.withLock { Array(state.reattachedSubscribers.values) }
        for subscriber in subscribers { subscriber.yield(root) }
    }

    private func publishTakenOver(_ by: String) {
        let subscribers = lock.withLock { Array(state.takenOverSubscribers.values) }
        for subscriber in subscribers { subscriber.yield(by) }
    }

    /// When `connection`'s link ends, the searches running on it end too (without a finished batch), and a watch start that
    /// fails from then on waits for the next link.
    private func watchEnd(of connection: Connection) {
        let closed = connection.link.closed, generation = connection.generation
        Task { [weak self, connection] in
            for await _ in closed { break }
            connection.markEnded()
            guard let self else { return }
            let ended = lock.withLock { state.searches.values.filter { $0.generation == generation } }
            for search in ended { endSearch(search, cancelOnHost: false) }
        }
    }

    // MARK: - Watches

    func register(_ watch: RemoteWatch) {
        lock.withLock {
            state.nextToken += 1
            watch.token = state.nextToken
            state.watches[watch.token] = watch
        }
    }

    /// Starts (or resumes, when it had a host watch) `watch` on `connection` (the current link by default), once per link: a
    /// loop already running or done there is not repeated. One attempt runs before this returns; when it fails on a live link
    /// the watch is parked and retried in the background after `watchRetryDelays`, for as long as `connection` is current. A
    /// link that ends (or is replaced) ends the loop: the next `replace` runs the watch again. `stop` (the consumer left) and a
    /// takeover of its root end it at once. A watch that runs after a failed attempt hands its consumer a rescan first.
    func runWatch(_ watch: RemoteWatch, on connection: Connection? = nil) async {
        let connection = connection ?? current
        guard watch.claimRun(generation: connection.generation) else { return }
        guard await !attemptWatch(watch, on: connection) else { return }
        let delays = watchRetryDelays, token = watch.token, loop = UUID()
        let task = Task { [weak self, connection] in
            var attempt = 0
            while !Task.isCancelled {
                let delay = delays[min(attempt, delays.count - 1)]
                attempt += 1
                guard await connection.sleep(for: delay), let self else { break }
                if await attemptWatch(watch, on: connection) { break }
            }
            watch.runEnded(generation: connection.generation)
            self?.lock.withLock { () -> Void in
                if self?.state.retryLoops[token]?.id == loop { self?.state.retryLoops[token] = nil }
            }
        }
        let live = lock.withLock { () -> Bool in
            guard state.watches[token] === watch, !state.parked.contains(token) else { return false }
            state.retryLoops[token] = (loop, task)
            return true
        }
        if !live { task.cancel() }  // stopped or parked while the first attempt ran
    }

    /// One `watch.start` or `watch.resume`, or a wait for the one still in flight (`WatchCall`). True when the loop is over:
    /// adopted, or nothing more to do on `connection` (the watch stopped or is parked, the link ended or was replaced). False:
    /// it failed or ran past `watchTimeout` on a live link, and the caller retries.
    private func attemptWatch(_ watch: RemoteWatch, on connection: Connection) async -> Bool {
        let generation = connection.generation
        let call = lock.withLock { () -> WatchCall? in
            guard state.watches[watch.token] === watch, state.connection === connection, !watch.isFinished, !connection.ended,
                  watch.currentID(generation: generation) == nil else { return nil }
            if state.lost.contains(where: { Self.contains($0, watch.root) }) {
                state.parked.insert(watch.token)  // another Mac has the root: no retries until `attach`
                return nil
            }
            state.watchAttempts.append(.now)
            if state.watchAttempts.count > Self.maxRecordedAttempts { state.watchAttempts.removeFirst() }
            if let call = state.watchCalls[watch.token], call.generation == generation { return call }
            let call = WatchCall(generation: generation)
            state.watchCalls[watch.token] = call
            return call
        }
        guard let call else {
            watch.runEnded(generation: generation)
            return true
        }
        if call.claimSend() { send(call, for: watch, on: connection) }
        let outcome = await call.wait(upTo: Self.watchTimeout, on: connection)
        if outcome == .adopted { return true }
        let live = lock.withLock { state.watches[watch.token] === watch && state.connection === connection }
        if !live || connection.ended || Task.isCancelled || watch.isFinished {
            watch.runEnded(generation: generation)
            return true
        }
        watch.markMissed()  // only a failure on the live link: a flapping link resumes by replay instead
        return false
    }

    /// Sends `call`'s request (a resume when the watch has a host watch, else a start) with the long `lateReplyTimeout`, and
    /// adopts whatever it answers whenever it answers. An attempt that gave up waiting (`watchTimeout`) leaves it running, so a
    /// late reply's host watch is adopted, or stopped by `adopt` when it is nobody's: never leaked.
    private func send(_ call: WatchCall, for watch: RemoteWatch, on connection: Connection) {
        Task { [weak self, connection] in
            var adopted = false
            defer {
                call.finish(adopted ? .adopted : .failed)
                self?.lock.withLock { () -> Void in
                    if self?.state.watchCalls[watch.token] === call { self?.state.watchCalls[watch.token] = nil }
                }
            }
            guard let self else { return }
            do { try await connection.watchGate.acquire() } catch { return }
            defer { connection.watchGate.release() }
            // Waiting for the gate can outlast the watch or the link: no wasted request then.
            let stillWanted = lock.withLock { state.watches[watch.token] === watch && state.connection === connection }
            guard stillWanted, !watch.isFinished, !connection.ended else { return }
            #if DEBUG
            if lock.withLock({ state.watchStall }) {
                // Holds a main-gate slot too, as a call waiting on a stalled daemon would.
                try? await self.withConnection(connection) { _ in
                    // A cancelled sleep ends the loop through `Task.isCancelled` below.
                    while self.lock.withLock({ self.state.watchStall }), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                }
            }
            let faulted = lock.withLock { () -> Bool in
                guard state.watchFaults > 0 else { return false }
                state.watchFaults -= 1
                return true
            }
            if faulted { return }
            #endif
            if let (id, epoch, after) = watch.resumePoint {
                let params = HostRPC.WatchResumeParams(watchID: id, epoch: epoch, after: after, root: watch.root)
                guard let result: HostRPC.WatchResumeResult = try? await self.call(.watchResume, params, on: connection,
                                                                                    timeout: Self.lateReplyTimeout) else { return }
                adopted = adopt(watch, id: result.watchID, epoch: result.epoch, resolvedRoot: nil, fresh: !result.resumed,
                                rescan: false, on: connection)
            } else {
                guard let result: HostRPC.WatchStartResult = try? await self.call(.watch, HostRPC.WatchStartParams(root: watch.root),
                                                                                  on: connection, timeout: Self.lateReplyTimeout)
                else { return }
                adopted = adopt(watch, id: result.watchID, epoch: result.epoch, resolvedRoot: Self.plain(result.root), fresh: true,
                                rescan: false, on: connection)
            }
        }
    }

    #if DEBUG
    /// Test hook: `supportsWhileAwayCursor` answers `supported` (nil: the daemon's hello again), as a daemon that changed under a
    /// window that stays open would.
    func overrideWhileAwayCursor(_ supported: Bool?) { lock.withLock { state.whileAwayCursorOverride = supported } }
    var whileAwayCursorOverride: Bool? { lock.withLock { state.whileAwayCursorOverride } }
    /// Test hook: watch starts and resumes stall, holding their slots, while `stalled` is true.
    func stallWatchCalls(_ stalled: Bool) { lock.withLock { state.watchStall = stalled } }
    /// Test hook: the next `count` watch starts or resumes fail (as a refusal would).
    func failNextWatchCalls(_ count: Int) { lock.withLock { state.watchFaults = count } }
    /// Test hook: the next `count` `replaceAtomically` calls fail with `HostUnavailable` without being sent, as a call that ran
    /// out its time on a live link does (a stalled daemon, a slow relay): the link stays up. Debug builds only, so a release
    /// save takes no extra lock.
    func failNextReplaces(_ count: Int) { lock.withLock { state.replaceFaults = count } }
    /// Takes one `failNextReplaces` fault, if one is left.
    func takeReplaceFault() -> Bool {
        lock.withLock {
            guard state.replaceFaults > 0 else { return false }
            state.replaceFaults -= 1
            return true
        }
    }
    #endif
    /// Test hook: the next `count` re-attaches (in `replace` and its retries) fail, as a timeout would.
    func failNextReattaches(_ count: Int) { lock.withLock { state.attachFaults = count } }
    var watchAttemptTimes: [ContinuousClock.Instant] { lock.withLock { state.watchAttempts } }

    /// Routes the host's watch `id` to `watch` and, under the same lock, hands it the batches that arrived before this reply
    /// was processed (a rescan when they overflowed). The consumer gets a rescan when `rescan` is set or an earlier attempt
    /// failed (`RemoteWatch.takeMissed`, consumed only here, on success). A start or resume that lost a race (the watch
    /// stopped, the link changed, another start was adopted first) stops the host watch it made. True when adopted.
    @discardableResult
    func adopt(_ watch: RemoteWatch, id: UInt64, epoch: UInt64, resolvedRoot: String?, fresh: Bool, rescan: Bool,
               on connection: Connection) -> Bool {
        let adopted = lock.withLock { () -> Bool in
            guard state.connection === connection, state.watches[watch.token] === watch else { return false }
            if let other = watch.currentID(generation: connection.generation), other != id { return false }
            watch.adopt(id: id, epoch: epoch, resolvedRoot: resolvedRoot, fresh: fresh, generation: connection.generation)
            switch state.orphanWatchBatches.take(id) {
            case .items(let early)?: for batch in early { watch.deliver(batch) }
            case .overflowed(let last)?: watch.collapseToRescan(through: last)
            case nil: break
            }
            if watch.takeMissed() || rescan { watch.collapseToRescan(through: nil) }
            state.routedWatches[id] = watch
            return true
        }
        guard !adopted else { return true }
        if watch.currentID(generation: connection.generation) == nil { watch.runEnded(generation: connection.generation) }
        Task { [weak self] in let _: HostRPC.Empty? = try? await self?.call(.watchStop, HostRPC.WatchStopParams(watchID: id), on: connection) }
        return false
    }

    /// `adopt` on the current link, for tests.
    func adoptForTests(_ watch: RemoteWatch, id: UInt64, epoch: UInt64, resolvedRoot: String, fresh: Bool) {
        adopt(watch, id: id, epoch: epoch, resolvedRoot: resolvedRoot, fresh: fresh, rescan: false, on: current)
    }

    func acknowledge(id: UInt64, through seq: UInt64, generation: UInt64) {
        let connection = current
        guard connection.generation == generation else { return }
        Task { let _: HostRPC.Empty? = try? await call(.watchAck, HostRPC.WatchAckParams(watchID: id, through: seq), on: connection) }
    }

    /// The consumer went away: the watch stops here (its retry loop ends at once) and on the host. Runs once per watch.
    func stop(_ watch: RemoteWatch) {
        let stopped = lock.withLock { () -> (UInt64?, Connection)? in
            guard state.watches.removeValue(forKey: watch.token) != nil else { return nil }
            state.parked.remove(watch.token)
            state.retryLoops.removeValue(forKey: watch.token)?.task.cancel()
            let id = watch.currentID(generation: state.connection.generation)
            if let id, state.routedWatches[id] === watch { state.routedWatches[id] = nil }
            return (id, state.connection)
        }
        guard let (id, connection) = stopped, let id else { return }
        Task { let _: HostRPC.Empty? = try? await call(.watchStop, HostRPC.WatchStopParams(watchID: id), on: connection) }
    }

    /// Watches this host still runs, and their retry loops, for tests.
    var watchCount: Int { lock.withLock { state.watches.count } }
    var retryLoopCount: Int { lock.withLock { state.retryLoops.count } }

    // MARK: - Searches

    private func startSearch(_ search: RemoteSearch, root: String, query: SearchQuery, paths: [String], exclude: [String],
                             indexTruncated: Bool, maxResults: Int) async {
        let started: (id: UInt64, connection: Connection)
        do {
            started = try await withConnection { c in
                let params = HostRPC.SearchStartParams(root: root, query: query, paths: try await Self.listing(paths, on: c),
                                                       exclude: try await Self.listing(exclude, on: c),
                                                       indexTruncated: indexTruncated, maxResults: maxResults)
                let result: HostRPC.SearchStartResult = try await HostRPC.call(.search, params, on: c.link.rpc,
                                                                               timeout: Self.searchStartTimeout)
                return (result.searchID, c)
            }
        } catch {
            endSearch(search, cancelOnHost: false)
            return
        }
        enum Outcome { case routed, lost, ended(EndedSearch) }
        let outcome = lock.withLock { () -> Outcome in
            guard state.connection === started.connection, state.searches[search.token] === search else { return .lost }
            search.searchID = started.id
            search.generation = started.connection.generation
            state.routedSearches[started.id] = search
            switch state.orphanSearchBatches.take(started.id) {
            case .items(let early)?:
                for batch in early { if let ended = offerLocked(batch, to: search) { return .ended(ended) } }
            case .overflowed?:
                // Batches of this search were dropped before it was known: what it found is incomplete.
                if let ended = endLocked(search, cancelOnHost: true) { return .ended(ended) }
            case nil: break
            }
            return .routed
        }
        switch outcome {
        case .routed: break
        case .ended(let ended): finish(ended)
        case .lost:
            let id = started.id, connection = started.connection
            Task { let _: HostRPC.Empty? = try? await call(.searchCancel, HostRPC.SearchCancelParams(searchID: id), on: connection) }
        }
    }

    /// A search taken out of the tables under the lock; `finish` ends its stream after the lock is released (finishing runs the
    /// stream's `onTermination`, which takes the lock).
    struct EndedSearch {
        let search: RemoteSearch
        let cancel: (id: UInt64, connection: Connection)?
    }

    /// Under the lock: yields `batch`; returns the search when it is over (its last batch, or a full buffer).
    private func offerLocked(_ batch: SearchBatch, to search: RemoteSearch) -> EndedSearch? {
        if !search.offer(batch) { return endLocked(search, cancelOnHost: true) }
        return batch.finished != nil ? endLocked(search, cancelOnHost: false) : nil
    }

    /// Under the lock: takes `search` out of the tables, once.
    private func endLocked(_ search: RemoteSearch, cancelOnHost: Bool) -> EndedSearch? {
        guard state.searches.removeValue(forKey: search.token) != nil else { return nil }
        var cancel: (UInt64, Connection)?
        if let searchID = search.searchID, state.routedSearches[searchID] === search {
            state.routedSearches[searchID] = nil
            if cancelOnHost, search.generation == state.connection.generation { cancel = (searchID, state.connection) }
        }
        return EndedSearch(search: search, cancel: cancel)
    }

    private func finish(_ ended: EndedSearch) {
        ended.search.continuation.finish()
        if let (id, connection) = ended.cancel {
            Task { let _: HostRPC.Empty? = try? await call(.searchCancel, HostRPC.SearchCancelParams(searchID: id), on: connection) }
        }
    }

    /// Ends the stream once; `cancelOnHost` sends `search.cancel` when the host is still searching.
    private func endSearch(_ search: RemoteSearch, cancelOnHost: Bool) {
        if let ended = lock.withLock({ endLocked(search, cancelOnHost: cancelOnHost) }) { finish(ended) }
    }
}

/// One `search(…)` stream.
final class RemoteSearch: @unchecked Sendable {
    let continuation: AsyncStream<SearchBatch>.Continuation
    // Guarded by the host's lock.
    var token: UInt64 = 0
    var searchID: UInt64?
    var generation: UInt64 = 0
    init(continuation: AsyncStream<SearchBatch>.Continuation) { self.continuation = continuation }

    /// Yields `batch`; false when it was not taken: the stream's buffer (`RemoteHost.maxSearchBatches`) is full, or the
    /// stream has ended.
    func offer(_ batch: SearchBatch) -> Bool {
        if case .enqueued = continuation.yield(batch) { return true }
        return false
    }
}

// MARK: - Daemon requests and streams

extension RemoteHost {
    /// Serves one daemon request: the body of the whole JSON-RPC message in, the JSON text of the result out.
    typealias ClientHandler = @Sendable (Data) async throws -> Data

    private struct ParamsEnvelope<P: Decodable>: Decodable {
        var params: P?
        private enum CodingKeys: String, CodingKey { case params }
        init(from decoder: Decoder) throws {
            params = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(P.self, forKey: .params)
        }
    }

    /// Registers the handler of a request the daemon sends (`HostRPC.ClientMethod`). Registered once, it serves every link of
    /// this host, including the ones a reconnect opens. A second registration of the same method replaces the first. A request
    /// for a method with no handler is answered "method not found". A handler that throws answers the daemon with that error.
    public func handle<P: Decodable & Sendable, R: Encodable & Sendable>(
        _ method: HostRPC.ClientMethod, _ handler: @escaping @Sendable (P) async throws -> R
    ) {
        let raw: ClientHandler = { body in
            let params: P
            do {
                if let given = try JSONDecoder().decode(ParamsEnvelope<P>.self, from: body).params { params = given } else {
                    params = try JSONDecoder().decode(P.self, from: Data("{}".utf8))
                }
            } catch {
                throw JSONRPCError(code: -32602, message: "invalid params for \(method.rawValue): \(error)")
            }
            return try JSONEncoder().encode(try await handler(params))
        }
        lock.withLock { state.clientHandlers[method] = raw }
    }

    static func refusal(_ method: String) -> RawResponse {
        RawResponse(result: .failure(JSONRPCError(code: JSONRPCError.methodNotFoundCode, message: "unknown method \(method)")))
    }

    func serveClientRequest(_ request: RawRequest) async -> RawResponse {
        guard let method = HostRPC.ClientMethod(rawValue: request.method),
              let handler = lock.withLock({ state.clientHandlers[method] }) else { return RemoteHost.refusal(request.method) }
        do {
            return RawResponse(result: .success(try await handler(request.body)))
        } catch let error as JSONRPCError {
            return RawResponse(result: .failure(error))
        } catch {
            return RawResponse(result: .failure(JSONRPCError(code: -32000, message: error.localizedDescription)))
        }
    }

    // Streams (see RemoteStream.swift).

    /// The stream registered for `id`, or `make()`'s, registered, in one critical section (`make` takes no locks). `created` says which.
    func streamForAttach(id: UUID, make: () -> RemoteStream) -> (stream: RemoteStream, created: Bool) {
        lock.withLock {
            if let existing = state.streams[id] { return (existing, false) }
            let stream = make()
            state.streams[id] = stream
            return (stream, true)
        }
    }
    func registerStream(_ stream: RemoteStream) { lock.withLock { state.streams[stream.id] = stream } }
    func unregisterStream(_ stream: RemoteStream) {
        lock.withLock { if state.streams[stream.id] === stream { state.streams[stream.id] = nil } }
    }
    #if DEBUG
    /// Test hook: runs after a takeover collected its streams and before it cancels their re-attach loops.
    var takeoverCollectedHook: (@Sendable () -> Void)? {
        get { lock.withLock { state.takeoverCollectedHook } }
        set { lock.withLock { state.takeoverCollectedHook = newValue } }
    }
    /// Test hook: the next `n` stream re-attaches fail as a timeout would.
    func failNextStreamAttaches(_ n: Int) { lock.withLock { state.streamAttachFaults = n } }
    var pendingStreamAttachFaults: Int { lock.withLock { state.streamAttachFaults } }
    func consumeStreamAttachFault() -> Bool {
        lock.withLock {
            guard state.streamAttachFaults > 0 else { return false }
            state.streamAttachFaults -= 1
            return true
        }
    }
    #endif
    /// Each open stream's resume token, read before a takeover collects its streams and outside the host's lock (a stream's
    /// lock is never taken inside it).
    private func resumeTokens() -> [UUID: UInt64] {
        Dictionary(uniqueKeysWithValues: openStreams().map { ($0.id, $0.currentResumeToken) })
    }

    /// Cancels the re-attach loops of `parked` that no newer request has superseded since `seen`. A request begun after the
    /// takeover collected its streams (`attach(root:)` taking the root back) is never cancelled by it.
    private func cancelResumes(of parked: [RemoteStream], seen: [UUID: UInt64]) {
        #if DEBUG
        takeoverCollectedHook?()
        #endif
        for stream in parked { if let token = seen[stream.id] { stream.cancelResume(ifToken: token) } }
    }

    func openStreams() -> [RemoteStream] { lock.withLock { state.streams.values.sorted { $0.id.uuidString < $1.id.uuidString } } }
    /// The link calls and stream channels currently use.
    var currentConnection: Connection { current }
    /// Another Mac owns a root containing `root`.
    func isLost(root: String) -> Bool { lock.withLock { state.lost.contains { Self.contains($0, root) } } }
    func isCurrent(_ connection: Connection) -> Bool { lock.withLock { state.connection === connection } }
}
