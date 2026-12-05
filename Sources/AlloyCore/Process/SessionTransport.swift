import Foundation

public enum ProcessEvent: Sendable, Equatable {
    case message(InboundMessage)
    case exited(status: Int32, stderrTail: String)
}

public protocol SessionTransport: Sendable {
    /// Starts the underlying session and returns its event stream. The stream ends after `.exited`.
    func start() async throws -> AsyncStream<ProcessEvent>
    func send(_ message: OutboundMessage) async throws
    /// SIGINT, then SIGTERM after 2 s if still running.
    func terminate() async
    /// SIGINT, then SIGTERM, then SIGKILL, all inside this awaited call; returns once the process has
    /// exited, or after about `timeout` at the latest. Safe to call on a process that is not running.
    func stopAndWait(timeout: Duration) async
}

extension SessionTransport {
    /// For transports with no process of their own.
    public func stopAndWait(timeout: Duration) async { await terminate() }
}

/// A transport whose session lives on another host and outlives this window. Closing the window or quitting Alloy calls
/// `detach()`: the stream closes, the session keeps running there. An explicit stop of the session still calls `terminate()`.
public protocol DetachingTransport: SessionTransport {
    /// Stops listening without ending the session.
    func detach() async
    /// Why the last `terminate()` could not stop the session on its host (it is then still running there); nil when it was stopped.
    func terminationFailure() async -> String?
    /// Whether `start()` attached to a session the host was already running (rather than starting one for this launch): such a
    /// session is initialised already, and what it did before is in its transcript, which the workspace reloads.
    func attachedToRunningSession() async -> Bool
}

extension DetachingTransport {
    public func terminationFailure() async -> String? { nil }
    public func attachedToRunningSession() async -> Bool { false }
}

/// What a transport of a session on another host tells the workspace beyond the agent's own events.
public enum RemoteReplay {
    /// An `InboundMessage.ignored(type:)` the transport inserts where its stream skipped events (the host's replay ring no
    /// longer reached back to what this Mac had seen): the workspace reloads the session's transcript, then goes on live.
    public static let gapMarker = "alloy.replay-gap"
}

/// A transport that runs its agent as a child process of this Mac. It cannot serve a project on another host: the agent
/// would start here, in a folder that is not the project's. `Workspace` refuses such a launch for a remote project.
public protocol LocalProcessTransport: SessionTransport {}

extension Workspace {
    /// The loud failure for an agent launch on a remote project that would have started on this Mac.
    static let remoteAgentsUnavailable = "Agents aren't available for remote projects yet."
}
