import Foundation

/// What a Linux server's login shell has told us, for the daemon's life (a daemon there runs for weeks). A shell run that
/// failed (spawn error, non-zero status, time limit) is a different outcome from a shell that answered without a `claude`:
/// - a good answer is replaced only by another good answer, never by a failure;
/// - a failure is remembered for `failureMemory` seconds (so a shell that always hangs is not run on every lookup), then asked again;
/// - an answer without `claude` keeps its PATH, and a later `claude` lookup asks the shell again.
/// The shell run and the clock are injected, so the policy is tested without a shell or real time.
final class LoginShellCache: @unchecked Sendable {
    enum Outcome { case answered(ClaudeLocator.LoginShellInfo), failed }

    /// The outcome of one probe run: no output (the run failed) or output without the PATH line (a login file ended the shell
    /// before the probe ran, e.g. `exec fish`) is a failure; a PATH without `claude` is a valid answer.
    static func outcome(output: String?) -> Outcome {
        guard let output else { return .failed }
        let info = ClaudeLocator.parseLoginShellOutput(output)
        return info.path == nil ? .failed : .answered(info)
    }

    private let lock = NSLock()
    private var good: ClaudeLocator.LoginShellInfo?
    private var failedAt: Double?
    private let failureMemory: Double
    private let now: () -> Double
    private let run: () -> Outcome

    /// `now` is a monotonic clock in seconds.
    init(failureMemory: Double = 60, now: @escaping () -> Double, run: @escaping () -> Outcome) {
        self.failureMemory = failureMemory; self.now = now; self.run = run
    }

    /// The answers so far; asks the shell (holding the lock) when `needClaude` and no `claude` is known, or when nothing good is
    /// known, unless a failure is still remembered. Both fields are nil when there is no good answer.
    func lookup(needClaude: Bool) -> ClaudeLocator.LoginShellInfo {
        lock.lock(); defer { lock.unlock() }
        if let good, !(needClaude && good.claude == nil) { return good }
        let fallback = good ?? ClaudeLocator.LoginShellInfo(claude: nil, path: nil)
        if let failedAt, now() - failedAt < failureMemory { return fallback }
        switch run() {
        case .answered(let info): good = info; failedAt = nil; return info
        case .failed: failedAt = now(); return fallback
        }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        good = nil; failedAt = nil
    }
}
