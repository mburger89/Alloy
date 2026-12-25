import AlloyCore
import Foundation

/// The agent calls a remote window makes. Thin: each is one daemon RPC on the current link.
extension RemoteHost {
    /// Whether the daemon runs agents (a GUI session on the server). A daemon that says nothing about features has none.
    public var supportsAgents: Bool { features.contains("agents") }

    /// What the daemon's hello said about a login session on the server: false means one login there turns agents on; true with no
    /// "agents" feature is an older daemon.
    public var hostAgentsAvailable: Bool { currentHello.agentsAvailable }

    /// What the daemon's hello said of the server: its OS ("macOS", "Linux"), what keeps the daemon running ("launchd",
    /// "systemd", "none"; nil from an older daemon) and, on Linux, whether the user's systemd outlives the last login (nil
    /// elsewhere and from an older daemon).
    public var serverOS: String { currentHello.os }
    public var serverSupervisor: String? { currentHello.supervisor }
    public var serverLinger: Bool? { currentHello.linger }

    /// `host.sessions`: how many ptys and agent sessions run in the daemon, for every project of this user.
    public func sessionCount(timeout: Duration = .seconds(10)) async throws -> Int {
        let result: HostRPC.SessionsResult = try await call(.hostSessions, HostRPC.Empty(), timeout: timeout)
        return result.count
    }

    /// `host.stopSessions`: ends every pty and agent session of this user. The server keeps running. Returns how many were running.
    @discardableResult
    public func stopSessions() async throws -> Int {
        let result: HostRPC.StopSessionsResult = try await call(.hostStopSessions, HostRPC.Empty(), timeout: .seconds(30))
        return result.stopped
    }

    /// `host.enableLinger`: the server runs `loginctl enable-linger` for its own user, so sessions outlive the last login. Returns
    /// when linger reads back on; throws the server's own words (loginctl's stderr, e.g. polkit refusing) when it does not, or
    /// "method not found" from a daemon without it. Only ever called after the user chose "Keep running".
    public func enableLinger() async throws {
        let _: HostRPC.Empty = try await call(.hostEnableLinger, HostRPC.Empty(), timeout: .seconds(15))
    }

    /// `agent.list`: the agent sessions of `root`, running or ended and not yet acknowledged.
    public func agentList(root: URL) async throws -> [HostRPC.AgentInfo] {
        try await call(.agentList, HostRPC.AgentListParams(root: Self.plain(root.path)), timeout: .seconds(10))
    }

    /// `agent.start`: the host starts the session for `root`, which this Mac owns.
    public func agentStart(root: URL, sessionID: UUID, backend: HostRPC.AgentLaunch) async throws -> HostRPC.AgentStartResult {
        try await call(.agentStart, HostRPC.AgentStartParams(root: Self.plain(root.path), sessionID: sessionID, backend: backend),
                       timeout: .seconds(60))
    }

    /// `agent.attach`: the session's stream and the permission prompts it still waits on.
    public func agentAttach(sessionID: UUID) async throws -> HostRPC.AgentAttachResult {
        try await call(.agentAttach, HostRPC.AgentSessionParams(sessionID: sessionID), timeout: .seconds(10))
    }

    public func agentSend(sessionID: UUID, message: OutboundMessage) async throws {
        let _: HostRPC.Empty = try await call(.agentSend, HostRPC.AgentSendParams(sessionID: sessionID, message: message), timeout: .seconds(30))
    }

    /// `agent.stop`: ends the session on the host.
    public func agentStop(sessionID: UUID) async throws {
        let _: HostRPC.Empty = try await call(.agentStop, HostRPC.AgentSessionParams(sessionID: sessionID), timeout: .seconds(15))
    }

    /// Whether the daemon pages the while-away log past entries the client took but has not cleared (`agent.whileAway`'s `after`).
    /// Asked of the current link's daemon each time (a reconnect can land on an older daemon): never keep the answer.
    public var supportsWhileAwayCursor: Bool {
        #if DEBUG
        if let forced = whileAwayCursorOverride { return forced }
        #endif
        return features.contains("whileAwayCursor")
    }

    /// `agent.whileAway`: one batch (at most 8 MiB) of what agents wrote on the server while no Mac was attached, past the first `after`
    /// entries (nil: from the start; only a daemon that `supportsWhileAwayCursor` honours it).
    public func agentWhileAway(root: URL, after: Int? = nil) async throws -> [WhileAwayEntry] {
        let result: HostRPC.WhileAwayResult = try await call(.agentWhileAway, HostRPC.WhileAwayParams(root: Self.plain(root.path), after: after),
                                                             timeout: .seconds(60))
        return result.entries
    }

    /// `agent.whileAwayClear`: drops the first `through` entries of the log (the ones the caller imported).
    public func agentWhileAwayClear(root: URL, through: Int) async throws {
        let _: HostRPC.Empty = try await call(.agentWhileAwayClear, HostRPC.WhileAwayClearParams(root: Self.plain(root.path), through: through),
                                              timeout: .seconds(30))
    }
}
