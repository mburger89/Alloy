import AlloyRemote
import CHostSupport
import Foundation

/// The daemon's low-memory state. It is entered at start-up and whenever the last client leaves while nothing is running.
/// Event-driven only: no timers, no polling.
///
/// Entering it (under the lock: drop handlers must not call back into `Idle`) drops every registered cache and asks the allocator to return free pages to the OS. A marker file
/// (`<version>/idle`) records the state for tests and `alloy-host` tooling; it is removed when a client connects.
enum Idle {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var drops: [@Sendable () -> Void] = []
    nonisolated(unsafe) private static var clients = 0
    nonisolated(unsafe) private static var work = 0
    /// Runs once, when `work` next reaches 0 (the deferred `host.upgrade`).
    nonisolated(unsafe) private static var whenNoWork: (@Sendable () -> Void)?

    /// Running work items (requests in flight, live streams); for tests.
    static var workCount: Int { lock.withLock { work } }

    #if DEBUG
    /// TEST ONLY: where the idle marker goes instead of the version directory, so an in-process test never touches the real home.
    nonisolated(unsafe) static var markerOverride: URL?
    private static var markerOverrideValue: URL? { markerOverride }
    #else
    private static var markerOverrideValue: URL? { nil }
    #endif

    /// Registers a cache to drop on idle entry.
    static func register(_ drop: @escaping @Sendable () -> Void) {
        lock.withLock { drops.append(drop) }
    }

    /// The marker and the counts change under one lock, so a client that connects while the daemon enters idle can never
    /// leave a stale marker behind.
    static func clientConnected() {
        lock.withLock {
            clients += 1
            try? FileManager.default.removeItem(at: marker)
            #if DEBUG
            try? FileManager.default.removeItem(at: clientsGoneMarker)
            #endif
        }
    }

    static func clientDisconnected() {
        lock.withLock {
            clients -= 1
            if clients == 0 && work == 0 { enterLocked() }
            #if DEBUG
            // After the idle decision (and its marker, if it was idle): a test that waits for this marker has seen the daemon decide.
            if clients == 0, ProcessInfo.processInfo.environment["ALLOY_HOST_TEST_HOOKS"] == "1" {
                FileManager.default.createFile(atPath: clientsGoneMarker.path, contents: nil)
            }
            #endif
        }
    }

    #if DEBUG
    /// TEST ONLY (with `ALLOY_HOST_TEST_HOOKS=1`): created beside the idle marker once the last client's disconnect has been handled.
    private static var clientsGoneMarker: URL { marker.deletingLastPathComponent().appendingPathComponent("clients-gone") }
    #endif

    /// Long-running server-side work (requests in flight, processes, watchers) brackets itself with these; idle needs both
    /// counts at zero. The marker goes while work runs, so a busy daemon never reads as idle.
    static func workStarted() { lock.withLock { work += 1 } }

    static func workFinished() {
        let pending: (@Sendable () -> Void)? = lock.withLock {
            work -= 1
            guard work == 0 else { return nil }
            if let action = whenNoWork {
                whenNoWork = nil
                return action
            }
            if clients == 0 { enterLocked() }
            return nil
        }
        pending?()
    }

    /// Runs `now` at once (on the caller) when no work is running; otherwise stores `later` to run when the work count next
    /// reaches 0 (on the thread that finishes the last work). A later call replaces a pending `later`. Returns whether `now` ran.
    @discardableResult
    static func afterWork(now: @Sendable () -> Void, later: @escaping @Sendable () -> Void) -> Bool {
        let immediate = lock.withLock { () -> Bool in
            if work == 0 { return true }
            whenNoWork = later
            return false
        }
        if immediate { now() }
        return immediate
    }

    /// Drops a pending `afterWork` action that has not run yet.
    static func cancelAfterWork() { lock.withLock { whenNoWork = nil } }

    private static var marker: URL { markerOverrideValue ?? HostPaths.versionDir().appendingPathComponent("idle") }

    static func enter() { lock.withLock { enterLocked() } }

    private static func enterLocked() {
        for drop in drops { drop() }
        #if canImport(Darwin)
        malloc_zone_pressure_relief(nil, 0)
        #else
        // Linux counterpart: the static musl SDK links mimalloc, which keeps freed pages until its purge delay passes; collect
        // with force hands them all back now. A no-op where there is no mimalloc (the glibc test build).
        _ = alloy_allocator_collect()
        #endif
        FileManager.default.createFile(atPath: marker.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
}
