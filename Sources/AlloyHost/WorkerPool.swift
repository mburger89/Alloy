import Foundation

/// A bounded pool of threads for the daemon's blocking work (file I/O, a login shell). It works on every macOS version, and
/// never uses the cooperative pool, so a fifo or a hung disk can hold at most `width` threads of its own.
///
/// - At most `width` jobs run at once; at most `queueLimit` more wait. `run` waits (async, cancellable) for a place, so a client
///   that pipelines requests cannot grow the queue: its requests wait in the connection's in-flight gate instead.
/// - Threads start on demand and retire after `idleTimeout` without work: an idle daemon owns none of them.
/// - A task cancelled while its job still waits in the queue skips it; one that has started runs to the end (blocking I/O
///   cannot be interrupted).
final class WorkerPool: @unchecked Sendable {
    let width: Int
    private let idleTimeout: TimeInterval
    private let places: AsyncBudget
    private let condition = NSCondition()
    private var jobs: [@Sendable () -> Void] = []
    private var head = 0
    private var threads = 0
    private var running = 0

    init(width: Int = 8, queueLimit: Int = 256, idleTimeout: TimeInterval = 2) {
        self.width = width
        self.idleTimeout = idleTimeout
        places = AsyncBudget(capacity: width + queueLimit)
    }

    /// Threads alive now, for tests.
    var threadCount: Int { condition.withLock { threads } }

    private final class State<T: Sendable>: @unchecked Sendable {
        let lock = NSLock()
        var continuation: CheckedContinuation<T, Error>?
        var cancelled = false
        var started = false
    }

    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        _ = try await places.acquire(1)
        let state = State<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                let early = state.lock.withLock { () -> Bool in
                    if state.cancelled { return true }
                    state.continuation = continuation
                    return false
                }
                if early {
                    continuation.resume(throwing: CancellationError())
                    places.release(1)
                    return
                }
                enqueue { [places] in
                    let skip = state.lock.withLock { () -> Bool in
                        if state.cancelled { return true }
                        state.started = true
                        return false
                    }
                    if !skip {
                        let result = Result { try work() }
                        let waiting = state.lock.withLock { () -> CheckedContinuation<T, Error>? in
                            defer { state.continuation = nil }
                            return state.continuation
                        }
                        waiting?.resume(with: result)
                    }
                    places.release(1)
                }
            }
        } onCancel: {
            let waiting = state.lock.withLock { () -> CheckedContinuation<T, Error>? in
                state.cancelled = true
                if state.started { return nil }
                defer { state.continuation = nil }
                return state.continuation
            }
            waiting?.resume(throwing: CancellationError())
        }
    }

    private func enqueue(_ job: @escaping @Sendable () -> Void) {
        let spawn = condition.withLock { () -> Bool in
            jobs.append(job)
            // Another thread only when every existing one is, or is about to be, busy.
            if jobs.count - head + running > threads && threads < width {
                threads += 1
                return true
            }
            condition.signal()
            return false
        }
        guard spawn else { return }
        let thread = Thread { [self] in work() }
        thread.stackSize = 512 * 1024
        thread.name = "alloy-host.worker"
        thread.start()
    }

    private func work() {
        while true {
            let job: (@Sendable () -> Void)? = condition.withLock {
                while head == jobs.count {
                    if !condition.wait(until: Date(timeIntervalSinceNow: idleTimeout)) && head == jobs.count {
                        threads -= 1  // idle for a while: retire
                        return nil
                    }
                }
                running += 1
                let job = jobs[head]
                head += 1
                if head == jobs.count { jobs.removeAll(keepingCapacity: true); head = 0 }
                return job
            }
            guard let job else { return }
            // A thread of our own has no autorelease pool: without one, buffers Foundation hands back autoreleased (a
            // `FileHandle` read) are never freed.
            #if canImport(ObjectiveC)
            autoreleasepool { job() }
            #else
            job()
            #endif
            condition.withLock { running -= 1 }
        }
    }
}
