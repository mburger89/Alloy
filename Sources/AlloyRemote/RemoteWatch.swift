import AlloyCore
import Foundation

/// `changes(root:)`: each `changes()` call opens a watch on the host.
///
/// The stream is pulled (`AsyncStream(unfolding:)`): the consumer takes everything pending at once, so nothing piles up
/// between the host and a slow consumer. It ends only when the consumer goes away (its task is cancelled, or the stream is
/// released because the consumer left its loop or was deallocated), and the watch then stops here and on the host. A watch
/// the host cannot start or resume is parked and retried (`RemoteHost.runWatch`), never ended: the workspace's watcher loops
/// do not restart a stream that ends.
struct RemoteChanges: FileChangeSource {
    let host: RemoteHost
    let root: String

    func changes() -> AsyncStream<[String]> {
        let watch = RemoteWatch(root: root, host: host)
        host.register(watch)
        let start = Task { [weak host] in await host?.runWatch(watch) }
        let lease = WatchLease { [weak host] in
            start.cancel()
            watch.finish()
            host?.stop(watch)
        }
        return Self.stream(of: watch, lease: lease)
    }

    /// The consumer's stream over `watch`; `lease` ends when it is cancelled or released.
    static func stream(of watch: RemoteWatch, lease: WatchLease) -> AsyncStream<[String]> {
        AsyncStream(unfolding: {
            withExtendedLifetime(lease) {}
            return await watch.next()
        }, onCancel: {
            // Not inline: the runtime calls this while it holds the consumer task's status lock, and ending the lease takes the
            // host's lock, which `notified` holds while it resumes this very task (resuming needs the status lock): waiting
            // for it here is a deadlock. The watch still stops at once from the consumer's view (`next` ends on cancellation).
            DispatchQueue.global().async { lease.end() }
        })
    }
}

/// Runs `end` once: on `end()` or when the last reference goes away (the stream that holds it was released).
final class WatchLease: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?

    init(_ action: @escaping @Sendable () -> Void) { self.action = action }

    func end() {
        let action = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { self.action = nil }
            return self.action
        }
        action?()
    }

    deinit { end() }
}

/// One watch: the host's watch id and cursor, and the paths waiting for the consumer, which takes them all at once.
///
/// Batch paths are under the host's resolved root (`WatchStartResult.root`); they are handed out under the root the caller
/// asked for. A batch of exactly `[resolvedRoot + "/"]` is a rescan, handed out as `[root + "/"]` (what FSEvents gives for
/// one). A batch at or below the cursor (a replay overlapping what arrived) is dropped. A batch past `cursor + 1` means
/// batches were lost (dropped notifications, an orphan buffer that overflowed): it collapses what is pending to a rescan. A
/// fresh watch (start, or a resume the host answered `resumed: false`) starts the cursor at 0, so its first batch (seq 1) is
/// taken.
final class RemoteWatch: @unchecked Sendable {
    let root: String
    private weak var host: RemoteHost?
    private let lock = NSLock()
    /// Set by the host's `register`, under its lock.
    var token: UInt64 = 0

    private var watchID: UInt64?
    private var epoch: UInt64 = 0
    private var resolvedRoot: String
    /// The connection generation the watch is routed on (0: none yet).
    private var routedGeneration: UInt64 = 0
    /// The generation a start/resume loop (`RemoteHost.runWatch`) is running on (0: none).
    private var runningGeneration: UInt64 = 0
    /// A start or resume failed: the consumer may have missed changes, and gets a rescan once the watch runs again.
    private var missed = false
    private var cursor: UInt64 = 0
    private var delivered: UInt64 = 0
    private var pendingThrough: UInt64 = 0
    private var pending: [String] = []
    private var pendingSet: Set<String> = []
    private var pendingBytes = 0
    private var rescanPending = false
    private var waiter: CheckedContinuation<[String]?, Never>?
    private var finished = false

    init(root: String, host: RemoteHost?) {
        self.root = root
        self.host = host
        resolvedRoot = root
    }

    /// The host watch to resume and the last seq the consumer took, nil when it never had one.
    var resumePoint: (UInt64, UInt64, UInt64)? {
        lock.withLock { watchID.map { ($0, epoch, delivered) } }
    }

    func currentID(generation: UInt64) -> UInt64? { lock.withLock { routedGeneration == generation ? watchID : nil } }

    /// Claims the start/resume loop on `generation`: false when one is already running there, or the watch is already routed
    /// there, or the stream has ended.
    func claimRun(generation: UInt64) -> Bool {
        lock.withLock {
            guard runningGeneration != generation, routedGeneration != generation, !finished else { return false }
            runningGeneration = generation
            return true
        }
    }

    /// The loop on `generation` is over (adopted, or given up because the link changed).
    func runEnded(generation: UInt64) {
        lock.withLock { if runningGeneration == generation { runningGeneration = 0 } }
    }

    /// A start or resume failed.
    func markMissed() { lock.withLock { missed = true } }

    /// Whether a start or resume failed since the watch last ran, clearing it.
    func takeMissed() -> Bool { lock.withLock { defer { missed = false }; return missed } }

    var isFinished: Bool { lock.withLock { finished } }

    func adopt(id: UInt64, epoch: UInt64, resolvedRoot: String?, fresh: Bool, generation: UInt64) {
        lock.withLock {
            watchID = id
            self.epoch = epoch
            if let resolvedRoot { self.resolvedRoot = resolvedRoot }
            routedGeneration = generation
            if runningGeneration == generation { runningGeneration = 0 }
            if fresh { cursor = 0; delivered = 0; pendingThrough = 0 }
        }
    }

    func deliver(_ batch: HostRPC.WatchBatch) {
        let ready = lock.withLock { () -> (CheckedContinuation<[String]?, Never>, [String])? in
            guard !finished, batch.watchID == watchID, batch.seq > cursor else { return nil }
            // Batches between the cursor and this one never arrived: what they named is unknown.
            if batch.seq > cursor + 1 { collapse() }
            cursor = batch.seq
            pendingThrough = batch.seq
            let marker = resolvedRoot + "/"
            if batch.paths.contains(marker) { collapse() } else if !rescanPending {
                for path in batch.paths {
                    let mapped = path.hasPrefix(marker) ? root + "/" + String(path.dropFirst(marker.count)) : path
                    guard pendingSet.insert(mapped).inserted else { continue }
                    pending.append(mapped)
                    pendingBytes += mapped.utf8.count
                    if pendingBytes > RemoteHost.pendingByteCap { collapse(); break }
                }
            }
            return wakeWaiter()
        }
        // `next` acknowledges what it hands out.
        guard let (waiter, paths) = ready else { return }
        waiter.resume(returning: paths)
    }

    /// What the watch is missing is unknown (its early batches overflowed, or its root failed to re-attach): the consumer gets
    /// a rescan. `through` is the newest seq known to be covered by it.
    func collapseToRescan(through seq: UInt64?) {
        let ready = lock.withLock { () -> (CheckedContinuation<[String]?, Never>, [String])? in
            guard !finished else { return nil }
            collapse()
            if let seq, seq > cursor { cursor = seq; pendingThrough = seq }
            return wakeWaiter()
        }
        guard let (waiter, paths) = ready else { return }
        waiter.resume(returning: paths)
    }

    /// The next batch for the consumer: everything pending, or the next to arrive. nil once the stream is finished.
    func next() async -> [String]? {
        let taken = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[String]?, Never>) in
                let now = lock.withLock { () -> [String]?? in
                    if finished || Task.isCancelled { finished = true; return .some(nil) }
                    if rescanPending || !pending.isEmpty { return .some(take()) }
                    waiter = continuation
                    return nil
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: { finish() }
        if taken != nil, let (id, through, generation) = lock.withLock({ watchID.map { ($0, delivered, routedGeneration) } }) {
            host?.acknowledge(id: id, through: through, generation: generation)
        }
        return taken
    }

    func finish() {
        let waiter = lock.withLock { () -> CheckedContinuation<[String]?, Never>? in
            finished = true
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume(returning: nil)
    }

    /// Under the lock: the waiting consumer and what it gets, when one waits.
    private func wakeWaiter() -> (CheckedContinuation<[String]?, Never>, [String])? {
        guard let waiter else { return nil }
        self.waiter = nil
        return (waiter, take())
    }

    /// Under the lock.
    private func collapse() {
        rescanPending = true
        pending = []
        pendingSet = []
        pendingBytes = 0
    }

    /// Under the lock: hands out everything pending and records how far that goes.
    private func take() -> [String] {
        defer { pending = []; pendingSet = []; pendingBytes = 0; rescanPending = false }
        delivered = pendingThrough
        return rescanPending ? [root + "/"] : pending
    }
}

/// Notifications for a watch or search whose start (or resume) reply has not been processed yet, held per id and bounded by
/// bytes (the caller's estimate of each item). Each id holds at most `perIDBytes` (the daemon's replay ring, so a full replay
/// right after a resume fits); past that it keeps only that it overflowed and its newest seq, and its owner rescans (a watch)
/// or ends (a search) when it adopts the id. All ids together hold at most `totalBytes`; the oldest ids are dropped to make
/// room, and remembered as overflowed (the newest `maxOverflowed` such ids).
struct OrphanStore<Item> {
    static var perIDBytes: Int { HostRPC.watchRingCap }
    static var totalBytes: Int { 4 << 20 }
    static var maxOverflowed: Int { 1024 }

    enum Held {
        case items([Item])
        /// Items were dropped; `lastSeq` is the newest seq seen for the id (0 when the items carry none).
        case overflowed(lastSeq: UInt64)
    }

    private struct Entry {
        var items: [Item] = []
        var bytes = 0
        var lastSeq: UInt64 = 0
    }

    private var held: [UInt64: Entry] = [:]
    private var order: [UInt64] = []
    private var bytes = 0
    private var overflowed: [UInt64: UInt64] = [:]
    private var overflowOrder: [UInt64] = []

    mutating func add(_ item: Item, id: UInt64, seq: UInt64 = 0, bytes size: Int) {
        if let mark = overflowed[id] {
            overflowed[id] = max(mark, seq)
            return
        }
        var entry = held[id] ?? Entry()
        if held[id] == nil { order.append(id) }
        entry.lastSeq = max(entry.lastSeq, seq)
        if entry.bytes + size > Self.perIDBytes {
            bytes -= entry.bytes
            held[id] = nil
            order.removeAll { $0 == id }
            markOverflowed(id, entry.lastSeq)
            return
        }
        entry.items.append(item)
        entry.bytes += size
        bytes += size
        held[id] = entry
        // Room for everyone: the oldest other ids go first.
        while bytes > Self.totalBytes, let oldest = order.first(where: { $0 != id }) {
            evict(oldest)
        }
    }

    /// What was held for `id` (nil: nothing), and forgets it.
    mutating func take(_ id: UInt64) -> Held? {
        if let last = overflowed.removeValue(forKey: id) {
            overflowOrder.removeAll { $0 == id }
            return .overflowed(lastSeq: last)
        }
        guard let entry = held.removeValue(forKey: id) else { return nil }
        order.removeAll { $0 == id }
        bytes -= entry.bytes
        return .items(entry.items)
    }

    mutating func removeAll() {
        held = [:]; order = []; bytes = 0; overflowed = [:]; overflowOrder = []
    }

    private mutating func evict(_ id: UInt64) {
        guard let entry = held.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        bytes -= entry.bytes
        markOverflowed(id, entry.lastSeq)
    }

    private mutating func markOverflowed(_ id: UInt64, _ last: UInt64) {
        overflowed[id] = last
        overflowOrder.append(id)
        if overflowOrder.count > Self.maxOverflowed { overflowed[overflowOrder.removeFirst()] = nil }
    }

    /// Ids holding items, and the bytes they hold, for tests.
    var heldIDs: Int { held.count }
    var heldBytes: Int { bytes }
}

extension HostRPC.WatchBatch {
    /// What an orphaned batch costs to hold: what the daemon's ring charged for it (`ringCost`), so a full ring's replay fits.
    var orphanBytes: Int { ringCost }
}

extension SearchBatch {
    /// What an orphaned batch costs to hold, roughly.
    var orphanBytes: Int {
        files.reduce(32) { total, file in
            total + file.path.utf8.count + 32 + file.matches.reduce(0) { $0 + $1.preview.utf8.count + 64 }
        }
    }
}

/// One `watch.start` or `watch.resume` request of a watch (`RemoteHost.send`), shared by every attempt that waits for it: an
/// attempt that gives up after `RemoteHost.watchTimeout` leaves it in flight, and the next attempt waits for the same one
/// instead of sending another, so its answer (however late) is always adopted or stopped.
final class WatchCall: @unchecked Sendable {
    enum Outcome: Sendable, Equatable { case adopted, failed }

    let generation: UInt64
    private let lock = NSLock()
    private var sent = false
    private var outcome: Outcome?
    private var waiters: [UInt64: CheckedContinuation<Outcome?, Never>] = [:]
    /// Waits resolved before they were queued (their timer or cancellation came first).
    private var resolved: Set<UInt64> = []
    private var nextWaiter: UInt64 = 0

    init(generation: UInt64) { self.generation = generation }

    /// True for the one caller that sends the request.
    func claimSend() -> Bool {
        lock.withLock {
            defer { sent = true }
            return !sent
        }
    }

    func finish(_ value: Outcome) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Outcome?, Never>] in
            outcome = value
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        for waiter in waiting { waiter.resume(returning: value) }
    }

    /// The outcome, or nil when `limit` passes first, the connection is retired, or the waiting task is cancelled.
    func wait(upTo limit: Duration, on connection: RemoteHost.Connection) async -> Outcome? {
        let id = lock.withLock { () -> UInt64 in nextWaiter += 1; return nextWaiter }
        let timer = Task { [weak self] in
            _ = await connection.sleep(for: limit)
            self?.resolve(id, with: nil)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome?, Never>) in
                let now = lock.withLock { () -> Outcome?? in
                    if let outcome { return .some(outcome) }
                    if Task.isCancelled || resolved.remove(id) != nil { return .some(nil) }
                    waiters[id] = continuation
                    return nil
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: { resolve(id, with: nil) }
    }

    private func resolve(_ id: UInt64, with value: Outcome?) {
        let waiter = lock.withLock { () -> CheckedContinuation<Outcome?, Never>? in
            if let waiter = waiters.removeValue(forKey: id) { return waiter }
            if outcome == nil { resolved.insert(id) }
            return nil
        }
        waiter?.resume(returning: value)
    }
}
