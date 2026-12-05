import AlloyRemote
import AlloyRPC
import Foundation

/// A daemon-to-Mac request for a project's owner, with a short retry while the Mac is attached but busy.
///
/// The Mac serves at most `RemoteHost.maxClientRequests` daemon requests at once and answers the rest `clientBusy` (and the
/// daemon's own cap, `HostConnection.maxClientRequests`, is the same number, so it never sends more than the Mac accepts). A busy
/// answer is not the link failing: the Mac is there and will have room in a moment. So while it is still the owner, the request
/// is sent again with a growing pause, until `busyBudget` (and, always, `timeout`) has passed. Only then is it a failure the
/// caller may serve itself (from disk, with the detached answer).
///
/// A request cancelled because the root was taken over (`HostConnection.isTakeoverCancel`) is not a failure either: the root has a new
/// owner, so the request is sent there (at most `maxReroutes` times), and only with nobody attached is it served locally.
enum ForwardRequest {
    enum Outcome<R: Sendable>: Sendable {
        case value(R)
        /// Nobody owns the root (now, or any more). `attempted` says whether a request was sent to an owner that may have run it (one that
        /// was cancelled by a takeover, mid-flight); a busy answer is not that, the Mac did nothing.
        case noOwner(attempted: Bool)
    }

    static let firstPause: Duration = .milliseconds(20)
    static let longestPause: Duration = .milliseconds(250)
    /// How many times a request cancelled by a takeover is sent to the root's new owner (each takeover is one).
    static let maxReroutes = 3

    /// Whether `error` says the Mac refused only for want of room (or the write queue was full): worth sending again.
    static func isBusy(_ error: JSONRPCError) -> Bool {
        error == .queueFull || error.code == HostRPC.ErrorCode.clientBusy.rawValue
    }

    /// Sends `method` to `owner()`'s connection (looked up again on each attempt). Throws the Mac's own error, a link failure, or
    /// the last busy answer once the retry budget is spent. `mayHaveRun` is called when a request that a takeover cancelled mid-flight is
    /// sent again: whatever the end of the call, that earlier request may have run on the Mac that lost the root.
    static func send<P: Encodable & Sendable, R: Decodable & Sendable>(
        _ method: HostRPC.ClientMethod, _ params: P, owner: () -> HostConnection?, root: String? = nil, timeout: Duration, busyBudget: Duration,
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        mayHaveRun: (@Sendable () -> Void)? = nil
    ) async throws -> Outcome<R> {
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = start.advanced(by: timeout)
        let retryUntil = start.advanced(by: min(busyBudget, timeout))
        var pause = firstPause
        var attempted = false
        var reroutes = 0
        while true {
            guard let connection = owner() else { return .noOwner(attempted: attempted) }
            do {
                let reply: R = try await connection.request(method, params, timeout: max(.milliseconds(1), deadline - clock.now), root: root)
                return .value(reply)
            } catch let error as JSONRPCError where HostConnection.isTakeoverCancel(error) && reroutes < maxReroutes {
                // The root changed hands while this was in flight: ask whoever owns it now (`owner()` is looked up again), if anyone. The
                // cancelled request may have run on the Mac that lost the root.
                // One cancelled before it was queued never reached that Mac.
                if !HostConnection.isUnsentTakeoverCancel(error) {
                    attempted = true
                    mayHaveRun?()  // also when a later attempt throws: the caller learns the earlier one may have run
                }
                reroutes += 1
            } catch let error as JSONRPCError where isBusy(error) {
                guard clock.now.advanced(by: pause) < retryUntil else { throw error }
                try await sleep(pause)
                pause = min(pause * 2, longestPause)
            }
        }
    }
}
