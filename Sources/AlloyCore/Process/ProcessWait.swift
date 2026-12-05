import Foundation

extension Process {
    /// Waits up to `timeout` seconds for the child to exit, and returns true once it has (so `terminationStatus` is safe to read).
    /// Foundation's `waitUntilExit()` has been seen never returning for a child that had already exited, so production code
    /// waits through this instead. Polls `isRunning`, and `kill(pid, 0)` to notice a child that is gone while Foundation still
    /// reports it running (it then gets a short grace to catch up). On timeout the child is terminated, then killed after a
    /// short wait, and false is returned.
    @discardableResult
    public func waitUntilExit(timeout: Double) -> Bool {
        let pid = processIdentifier
        guard pid > 0 else { return !isRunning }
        let deadline = Date().addingTimeInterval(timeout)
        var goneSince: Date?
        while true {
            if !isRunning { return true }
            if kill(pid, 0) == -1, errno == ESRCH {
                let since = goneSince ?? Date()
                goneSince = since
                // Gone, but Foundation never caught up: `terminationStatus` would raise, so this is a failed wait (false)
                // and no signal is sent, since the pid may be reused by now.
                if Date().timeIntervalSince(since) > 0.5 { return !isRunning }
            }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // Never signal a pid that is verifiably gone (it may belong to someone else by now).
        if kill(pid, 0) == -1, errno == ESRCH { return !isRunning }
        terminate()
        let killAt = Date().addingTimeInterval(1)
        while isRunning, Date() < killAt { Thread.sleep(forTimeInterval: 0.01) }
        if isRunning, kill(pid, 0) == 0 {
            kill(pid, SIGKILL)  // our own child, still there
            let reapAt = Date().addingTimeInterval(1)
            while isRunning, Date() < reapAt { Thread.sleep(forTimeInterval: 0.01) }
        }
        return false
    }
}
