#if !os(Windows)

import MetalUITerminal

/// A spawner that may serve a project on another host: one whose shells start on that host, or a test double that starts
/// no process at all. The terminal panel refuses every other spawner for a remote project (it fails closed): a shell
/// would start on this Mac, in a folder that is not the project's, as `Workspace` refuses a `LocalProcessTransport`.
/// `LivePtySpawner` is not one.
public protocol HostRoutedPtySpawning: PtySpawner {}

/// Spawns real child processes on a `PseudoTerminal`, on this Mac.
public struct LivePtySpawner: PtySpawner {
    public init() {}

    public func spawn(_ request: PtySpawnRequest) throws(PseudoTerminalError) -> any PtyHandle {
        try PseudoTerminal.spawn(executable: request.executable, argv: request.argv, env: request.env,
                                 cwd: request.cwd, size: request.size)
    }
}

#endif
