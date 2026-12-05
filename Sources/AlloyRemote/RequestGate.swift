import Foundation

/// A counting semaphore for requests in flight on one link. `acquire` waits in order and throws `CancellationError` when the
/// waiting task is cancelled.
final class RequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var available: Int
    private var waiters: [(token: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
    private var nextToken: UInt64 = 0
    private var highWater = 0

    init(capacity: Int) {
        self.capacity = capacity
        available = capacity
    }

    func acquire() async throws {
        try Task.checkCancellation()
        let token: UInt64? = lock.withLock {
            if available > 0, waiters.isEmpty { take(); return nil }
            nextToken += 1
            return nextToken
        }
        guard let token else { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome = lock.withLock { () -> Bool? in
                    if Task.isCancelled { return false }
                    if available > 0, waiters.isEmpty { take(); return true }
                    waiters.append((token, continuation))
                    return nil
                }
                switch outcome {
                case true?: continuation.resume()
                case false?: continuation.resume(throwing: CancellationError())
                case nil: break
                }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                guard let index = waiters.firstIndex(where: { $0.token == token }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    /// Frees a slot, or hands it straight to the oldest waiter (which then holds it: the count in use does not change).
    func release() {
        let next = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
            if waiters.isEmpty { available += 1; return nil }
            return waiters.removeFirst().continuation
        }
        next?.resume()
    }

    /// Under the lock.
    private func take() {
        available -= 1
        highWater = max(highWater, capacity - available)
    }

    /// Slots free right now, for tests.
    var free: Int { lock.withLock { available } }
    /// The most slots ever held at once, for tests.
    var peak: Int { lock.withLock { highWater } }
}
