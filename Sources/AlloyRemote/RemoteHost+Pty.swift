import Foundation

/// The pty calls the app's terminal spawner makes. Thin: each is one daemon RPC on the current link.
extension RemoteHost {
    /// What the daemon on this host can do ("pty", "agents"); empty for a daemon that sends none.
    public var features: [String] { currentHello.features }

    /// The server user's login shell, for a terminal's default shell on this host.
    public var loginShell: String? { currentHello.loginShell }

    /// `pty.start`: a shell on a pty inside the daemon, for the project `root` this Mac attached.
    public func ptyStart(_ params: HostRPC.PtyStartParams) async throws -> HostRPC.PtyStartResult {
        try await call(.ptyStart, params, timeout: .seconds(30))
    }

    /// `pty.list`: the ptys of `root`, running or ended and not yet acknowledged.
    public func ptyList(root: URL) async throws -> [HostRPC.PtyInfo] {
        try await call(.ptyList, HostRPC.PtyListParams(root: Self.plain(root.path)), timeout: .seconds(10))
    }

    public func ptyResize(streamID: UUID, cols: Int, rows: Int) async throws {
        let _: HostRPC.Empty = try await call(.ptyResize, HostRPC.PtyResizeParams(streamID: streamID, cols: cols, rows: rows),
                                              timeout: .seconds(10))
    }

    /// `pty.signal`: to the shell's own process group.
    public func ptySignal(streamID: UUID, signal: HostRPC.PtySignalName) async throws {
        let _: HostRPC.Empty = try await call(.ptySignal, HostRPC.PtySignalParams(streamID: streamID, signal: signal),
                                              timeout: .seconds(10))
    }
}
