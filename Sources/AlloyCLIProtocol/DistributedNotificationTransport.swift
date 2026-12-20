import Foundation

/// Thin wrapper over `DistributedNotificationCenter`. It listens to the given names from init on and
/// buffers their payloads, so a pong or ack that arrives before `wait` is called is not lost.
public final class DistributedNotificationTransport: CLITransport, @unchecked Sendable {
    private let center = DistributedNotificationCenter.default()
    private let lock = NSLock()
    private var buffer: [String: [String]] = [:]
    private var tokens: [NSObjectProtocol] = []

    public init(listening names: [String]) {
        for name in names {
            let token = center.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { [weak self] note in
                guard let self, let payload = note.userInfo?[CLIChannel.payloadKey] as? String else { return }
                self.lock.lock(); self.buffer[name, default: []].append(payload); self.lock.unlock()
            }
            tokens.append(token)
        }
    }

    deinit { tokens.forEach { center.removeObserver($0) } }

    public func post(name: String, payload: String) {
        center.postNotificationName(
            Notification.Name(name), object: nil,
            userInfo: [CLIChannel.payloadKey: payload], deliverImmediately: true)
    }

    private func firstBuffered(_ name: String, _ matching: @Sendable (String) -> Bool) -> String? {
        lock.lock(); defer { lock.unlock() }
        return buffer[name]?.first(where: matching)
    }

    public func wait(name: String, timeout: Duration, matching: @Sendable (String) -> Bool) async -> String? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            if let hit = firstBuffered(name, matching) { return hit }
            if clock.now >= deadline { return nil }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
