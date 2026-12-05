import AlloyCore
import AlloyRemote
import Foundation

/// The daemon's project search (`search.*`), run on the host by a `SearchEngine`. Transport-free like `WatchService`.
///
/// Overlays (open documents) are applied by the client, so `search.start` carries none. Batches stream through the awaited
/// `notify` until one has `finished`. At most `maxPerConnection` (2) searches run per connection (keyed by the connection token): starting another cancels the
/// oldest, which is sent one empty finished batch so the client's stream ends. `cancel` stops the engine promptly (the
/// engine's scan tasks are cancelled with the consumer) and sends nothing. Engine output is bounded by its own limits
/// (`maxFiles`, `maxResults`, reorder window), so awaiting a slow `notify` cannot grow memory without bound.
actor SearchService {
    static let maxPerConnection = 2

    private struct Running {
        let connection: UInt64
        let latch: Latch
        let task: Task<Void, Never>
        var evicted = false
    }

    /// Opens once. `wait` also returns when its task is cancelled; `waitUntilOpen` does not (it is how an evicted search holds
    /// its finished notice back until its own `search.start` reply is queued).
    final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen: Bool
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        private var openWaiters: [CheckedContinuation<Void, Never>] = []
        init(open: Bool) { isOpen = open }
        func open() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                isOpen = true
                defer { waiters = [:]; openWaiters = [] }
                return Array(waiters.values) + openWaiters
            }
            for w in all { w.resume() }
        }
        func wait() async {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    let now = lock.withLock { () -> Bool in
                        if isOpen || Task.isCancelled { return true }
                        waiters[id] = c
                        return false
                    }
                    if now { c.resume() }
                }
            } onCancel: {
                lock.withLock { waiters.removeValue(forKey: id) }?.resume()
            }
        }
        func waitUntilOpen() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now = lock.withLock { () -> Bool in
                    if isOpen { return true }
                    openWaiters.append(c)
                    return false
                }
                if now { c.resume() }
            }
        }
    }

    /// Async so a test can configure the engine (its scan gate) before the search captures it.
    private let makeEngine: @Sendable (URL) async -> SearchEngine
    private var running: [UInt64: Running] = [:]
    private var order: [UInt64] = []  // oldest first
    private var nextSearchID: UInt64 = 0

    init(makeEngine: @escaping @Sendable (URL) async -> SearchEngine) { self.makeEngine = makeEngine }

    /// The daemon's service. `ALLOY_HOST_SEARCH_SCAN_PROBE=<file>` (TEST ONLY) installs a scan gate on every engine that writes
    /// the number of scans currently entered into `<file>` and parks each scan on a cancellable sleep, so a test can observe that
    /// a search is running and that `search.cancel` really stopped its scans.
    static func live() -> SearchService {
        let probe = ProcessInfo.processInfo.environment["ALLOY_HOST_SEARCH_SCAN_PROBE"].flatMap { $0.isEmpty ? nil : $0 }
        let counter = ScanProbe(path: probe)
        return SearchService { root in
            let engine = SearchEngine(root: root, fs: LocalFileSystem())
            if probe != nil {
                await engine.setScanGate { _ in
                    counter.enter()
                    defer { counter.exit() }
                    try? await Task.sleep(for: .seconds(600))
                }
            }
            return engine
        }
    }

    private final class ScanProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private let path: String?
        init(path: String?) { self.path = path }
        func enter() { change(1) }
        func exit() { change(-1) }
        private func change(_ delta: Int) {
            lock.withLock {
                count += delta
                if let path { try? String(count).write(toFile: path, atomically: true, encoding: .utf8) }
            }
        }
    }

    var activeCount: Int { running.count }

    func start(_ params: HostRPC.SearchStartParams, connection: UInt64, blobs: BlobStore, notify: @escaping HostNotify,
               deferBegin: Bool = false) async throws
        -> HostRPC.SearchStartResult {
        let paths = try await params.paths.decode(blobs: blobs)
        let exclude = try await params.exclude.decode(blobs: blobs)
        let engine = await makeEngine(URL(fileURLWithPath: params.root))
        // No await from here to the table update, so the per-connection count cannot be raced.
        let mine = order.filter { running[$0]?.connection == connection && running[$0]?.evicted == false }
        if mine.count >= Self.maxPerConnection, let oldest = mine.first { evict(oldest) }

        nextSearchID += 1
        let id = nextSearchID
        let latch = Latch(open: !deferBegin)
        let task = Task {
            await latch.wait()  // the reply to search.start goes out before the first batch
            if Task.isCancelled { await self.finish(id, notify: notify, latch: latch); return }
            let stream = await engine.run(params.query, paths: paths, indexTruncated: params.indexTruncated, overlays: [:],
                                          extraExclude: exclude, maxResults: min(max(params.maxResults, 0), AlloySettings.searchResultRange.upperBound))
            for await batch in stream {
                if Task.isCancelled { break }
                do { try await notify(.searchBatch, HostRPC.SearchBatchMessage(searchID: id, batch: batch)) } catch { break }
            }
            await self.finish(id, notify: notify, latch: latch)
        }
        running[id] = Running(connection: connection, latch: latch, task: task)
        order.append(id)
        return .init(searchID: id)
    }

    /// Lets the search's batches flow (the daemon calls it once the reply to `search.start` is queued).
    func begin(searchID: UInt64) { running[searchID]?.latch.open() }

    /// Stops the caller's search (its engine's scans are cancelled) and sends nothing. A search another connection started is
    /// `notAttached`; an unknown search is ignored.
    func cancel(_ params: HostRPC.SearchCancelParams, connection: UInt64) throws {
        guard let entry = running[params.searchID] else { return }
        guard entry.connection == connection else { throw HostRPCError.notAttached }
        remove(params.searchID)
    }

    /// The connection ended: its searches stop.
    func detach(connection: UInt64) {
        for id in order where running[id]?.connection == connection { remove(id) }
    }

    private func remove(_ id: UInt64) {
        guard let entry = running.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        entry.task.cancel()
        entry.latch.open()  // a search stopped before `begin` must not stay parked
    }

    private func evict(_ id: UInt64) {
        guard var entry = running[id] else { return }
        entry.evicted = true
        running[id] = entry
        entry.task.cancel()
    }

    /// A search's task ended: forget it, and tell the client when it was evicted (a cancelled one asked to stop). An evicted
    /// search that never began waits until its `search.start` reply is queued first (`begin` always follows the reply), so the
    /// notice cannot overtake the reply it belongs to.
    private func finish(_ id: UInt64, notify: HostNotify, latch: Latch) async {
        guard let entry = running[id] else { return }
        if entry.evicted { await latch.waitUntilOpen() }
        guard running.removeValue(forKey: id) != nil else { return }  // cancelled meanwhile
        order.removeAll { $0 == id }
        if entry.evicted {
            try? await notify(.searchBatch, HostRPC.SearchBatchMessage(searchID: id, batch: SearchBatch(files: [], finished: SearchSummaryFacts())))
        }
    }
}

/// `search.start` and `search.cancel` on the daemon's router. The reply to `search.start` is queued before the first
/// `search.batch` (batches wait for `RequestContext.afterReply`); a closing connection cancels its searches.
struct SearchEndpoint: HostService {
    let service: SearchService
    private let hooked = Locked<Set<UInt64>>([])

    init(service: SearchService = .live()) { self.service = service }

    /// Both handlers need a `hello` first; `search.cancel` on a search another connection started is `notAttached`.
    func register(on router: RPCRouter) {
        let service = service
        router.register(.search) { (connection, p: HostRPC.SearchStartParams) -> HostRPC.SearchStartResult in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            let token = connection.token
            if hooked.withLock({ $0.insert(token).inserted }) {
                connection.onClose { [hooked] in
                    hooked.withLock { _ = $0.remove(token) }
                    Task { await service.detach(connection: token) }
                }
            }
            let result = try await service.start(p, connection: token, blobs: connection.blobs,
                                                 notify: { n, v in try await connection.notify(n, v) }, deferBegin: true)
            // A close hook that ran before the search existed found nothing to cancel.
            if connection.isClosed { await service.detach(connection: token) }
            RequestContext.afterReply { Task { await service.begin(searchID: result.searchID) } }
            return result
        }
        router.register(.searchCancel) { (connection, p: HostRPC.SearchCancelParams) -> HostRPC.Empty in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            try await service.cancel(p, connection: connection.token)
            return HostRPC.Empty()
        }
    }
}
