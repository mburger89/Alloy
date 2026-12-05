import AlloyRemote
import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The one thread that writes a connection's socket. The mux's `send` closure enqueues here and never blocks on the socket,
/// so a client that stops reading stalls only its own connection: the blocked `write` sits on this thread, not on a thread of
/// the cooperative pool.
///
/// The queue holds at most `capacity` bytes (16 MiB). `send` waits asynchronously, and cancellably, while it is full, so the
/// memory a slow client can pin is bounded. A piece larger than the capacity is accepted into an empty queue, so every send
/// can make progress.
final class ConnectionWriter: @unchecked Sendable {
    static let capacity = 16 << 20

    private enum Item {
        case bytes(Data)
        case barrier(CheckedContinuation<Void, Never>)
        /// A slot already taken by the thread: holds nothing, so a written frame is freed at once, not when the queue next
        /// drains (under steady load it may never drain, and the written frames would pile up behind `head`).
        case taken
    }

    private struct Waiter {
        var token: UInt64
        var continuation: CheckedContinuation<Void, Error>
    }

    private let fd: Int32
    private let capacity: Int
    private let onFailure: @Sendable () -> Void
    private let condition = NSCondition()
    private var queue: [Item] = []
    private var head = 0
    private var queuedBytes = 0
    private var waiters: [Waiter] = []
    private var nextToken: UInt64 = 0
    private var stopped = false
    private var threadExited = false
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []
    private var started = false

    /// `onFailure` runs (on the writer thread) when a write fails: the owner shuts the connection down.
    init(fd: Int32, capacity: Int = ConnectionWriter.capacity, onFailure: @escaping @Sendable () -> Void) {
        self.fd = fd
        self.capacity = capacity
        self.onFailure = onFailure
    }

    /// Starts the thread on first use, so a connection that never sends costs none.
    private func startIfNeeded() {
        guard !started else { return }
        started = true
        let thread = Thread { [self] in run() }
        thread.stackSize = 256 * 1024
        thread.name = "alloy-host.writer"
        thread.start()
    }

    func send(_ data: Data) async throws {
        while true {
            let result: Bool? = condition.withLock {
                if stopped { return nil }
                if queuedBytes > 0 && queuedBytes + data.count > capacity { return false }
                startIfNeeded()
                queue.append(.bytes(data))
                queuedBytes += data.count
                condition.signal()
                return true
            }
            switch result {
            case nil: throw MuxError.closed
            case true?: return
            case false?: try await waitForRoom()
            }
        }
    }

    /// Returns once everything queued before this call has been written, or the writer has stopped.
    func drain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = condition.withLock { () -> Bool in
                if stopped || queue.count == head { return true }
                startIfNeeded()
                queue.append(.barrier(continuation))
                condition.signal()
                return false
            }
            if now { continuation.resume() }
        }
    }

    /// Ends the writer: pending and later sends fail with `.closed`, queued bytes are dropped. Does not touch the descriptor;
    /// the owner shuts it down (to wake a blocked `write`) and awaits `waitUntilExited()` before it closes it.
    func stop() {
        let (waiting, barriers) = condition.withLock { () -> ([Waiter], [CheckedContinuation<Void, Never>]) in
            stopped = true
            let barriers = queue[head...].compactMap { item -> CheckedContinuation<Void, Never>? in
                if case .barrier(let c) = item { return c }
                return nil
            }
            queue = []
            head = 0
            queuedBytes = 0
            let waiting = waiters
            waiters = []
            condition.broadcast()
            return (waiting, barriers)
        }
        for waiter in waiting { waiter.continuation.resume(throwing: MuxError.closed) }
        for barrier in barriers { barrier.resume() }
    }

    /// Returns once the thread has left its loop (at once when it never started). After `stop()`.
    func waitUntilExited() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = condition.withLock { () -> Bool in
                if threadExited || !started { return true }
                exitWaiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    private func waitForRoom() async throws {
        let token: UInt64 = condition.withLock { nextToken += 1; return nextToken }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome: Result<Void, any Error>? = condition.withLock {
                    if stopped { return .failure(MuxError.closed) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    // The queue may have drained between the check and here.
                    if queuedBytes == 0 { return .success(()) }
                    waiters.append(Waiter(token: token, continuation: continuation))
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            let waiter = condition.withLock { () -> Waiter? in
                guard let index = waiters.firstIndex(where: { $0.token == token }) else { return nil }
                return waiters.remove(at: index)
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Bytes written since the allocator was last asked to give free pages back. This is the daemon's only relief point: the
    /// frames of an answer are freed as they are written, so the moment a queue that carried a transfer (128 KiB or more, which
    /// covers every big read) drains to empty is when there is something to give back. One pass per drain, none while idle; a
    /// pass with nothing to free costs ~5 ns. Measured on macOS 27.2: the call returns 0 and frees nothing there (the
    /// allocator keeps freed blocks for reuse whatever their size), so the daemon's footprint is the allocator's high-water
    /// mark of its live bytes, which is why a written frame must be freed at once (`Item.taken`).
    private var writtenSinceRelief = 0
    private static let reliefEvery = 128 << 10

    private func run() {
        while true {
            // The queue has drained after a transfer: the frames just written are freed, but the allocator keeps their pages
            // resident. Hand them back (a no-op, a few nanoseconds, when there is nothing to free).
            if writtenSinceRelief >= Self.reliefEvery, condition.withLock({ head == queue.count }) {
                writtenSinceRelief = 0
                #if canImport(Darwin)
                malloc_zone_pressure_relief(nil, 0)
                #endif
            }
            let item: Item? = condition.withLock {
                while head == queue.count && !stopped { condition.wait() }
                if stopped { return nil }
                let item = queue[head]
                queue[head] = .taken
                head += 1
                if head == queue.count {
                    queue.removeAll(keepingCapacity: true)
                    head = 0
                } else if head >= 1024, head * 2 >= queue.count {
                    // Never drained: drop the taken slots now and then (amortized O(1)), so the array stays bounded too.
                    queue.removeFirst(head)
                    head = 0
                }
                return item
            }
            guard let item else { break }
            switch item {
            case .barrier(let continuation):
                continuation.resume()
            case .taken:
                break
            case .bytes(let data):
                do { try fdWriteAll(fd, data) } catch {
                    stop()
                    onFailure()
                    break
                }
                writtenSinceRelief += data.count
                let waiting = condition.withLock { () -> [Waiter] in
                    queuedBytes -= data.count
                    let waiting = waiters
                    waiters = []
                    return waiting
                }
                for waiter in waiting { waiter.continuation.resume() }
            }
            if condition.withLock({ stopped }) { break }
        }
        let exiting = condition.withLock { () -> [CheckedContinuation<Void, Never>] in
            threadExited = true
            let exiting = exitWaiters
            exitWaiters = []
            return exiting
        }
        for waiter in exiting { waiter.resume() }
    }
}
