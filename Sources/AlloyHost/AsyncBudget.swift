import Foundation

/// A counting budget with async, cancellable, first-come-first-served waiting: a semaphore (capacity N, `acquire(1)`) or a byte
/// budget (`acquire(size)`).
///
/// A request larger than the capacity is granted the whole capacity (`acquire` returns what it granted, to hand back to
/// `release`), so it runs alone instead of waiting forever. Waiting is first come, first served, except that a small request
/// may pass a larger one at the head that does not fit yet, so one big waiter does not hold everyone up; a head that has been
/// passed `maxPasses` times blocks the queue until it is served, so it is not starved.
final class AsyncBudget: @unchecked Sendable {
    let capacity: Int
    private struct Waiter {
        var token: UInt64
        var want: Int
        var passed = 0
        var continuation: CheckedContinuation<Int, Error>
    }

    static let maxPasses = 16
    private let lock = NSLock()
    private var available: Int
    private var waiters: [Waiter] = []
    private var nextToken: UInt64 = 0
    private var closed = false

    init(capacity: Int) {
        self.capacity = capacity
        available = capacity
    }

    /// Waits for `n` units (at most `capacity`) and returns the amount granted. Throws when cancelled or the budget is closed.
    func acquire(_ n: Int) async throws -> Int {
        let want = min(max(n, 0), capacity)
        let immediate: Result<Int, any Error>? = lock.withLock {
            if closed { return .failure(CancellationError()) }
            if (waiters.isEmpty || (waiters[0].passed < Self.maxPasses && waiters[0].want > available)) && available >= want {
                if !waiters.isEmpty { waiters[0].passed += 1 }
                available -= want
                return .success(want)
            }
            return nil
        }
        if let immediate { return try immediate.get() }
        let token: UInt64 = lock.withLock { nextToken += 1; return nextToken }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
                let outcome: Result<Int, any Error>? = lock.withLock {
                    if closed { return .failure(CancellationError()) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters.append(Waiter(token: token, want: want, continuation: continuation))
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            let (removed, served) = lock.withLock { () -> (Waiter?, [(CheckedContinuation<Int, Error>, Int)]) in
                guard let index = waiters.firstIndex(where: { $0.token == token }) else { return (nil, []) }
                let removed = waiters.remove(at: index)
                return (removed, serveLocked())
            }
            removed?.continuation.resume(throwing: CancellationError())
            for (continuation, granted) in served { continuation.resume(returning: granted) }
        }
    }

    func release(_ n: Int) {
        guard n > 0 else { return }
        let served = lock.withLock { () -> [(CheckedContinuation<Int, Error>, Int)] in
            available = min(capacity, available + n)
            return serveLocked()
        }
        for (continuation, granted) in served { continuation.resume(returning: granted) }
    }

    /// Fails every waiter and every later `acquire` (the connection that owns a budget ended).
    func close() {
        let waiting = lock.withLock { () -> [Waiter] in
            closed = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in waiting { waiter.continuation.resume(throwing: CancellationError()) }
    }

    private func serveLocked() -> [(CheckedContinuation<Int, Error>, Int)] {
        var served: [(CheckedContinuation<Int, Error>, Int)] = []
        while let first = waiters.first, first.want <= available {
            available -= first.want
            waiters.removeFirst()
            served.append((first.continuation, first.want))
        }
        // The head does not fit: later waiters that do may go ahead of it, a limited number of times.
        while let head = waiters.first, head.passed < Self.maxPasses,
              let i = waiters.indices.dropFirst().first(where: { waiters[$0].want <= available }) {
            waiters[0].passed += 1
            let next = waiters.remove(at: i)
            available -= next.want
            served.append((next.continuation, next.want))
        }
        return served
    }

    /// Units not granted, for tests.
    var free: Int { lock.withLock { available } }
}
