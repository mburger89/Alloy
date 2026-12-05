import AlloyCore
import AlloyRemote
import Foundation

/// The per-session launch files of an agent that runs in the daemon: `<home>/Alloy/session-launch/<session id>/` holding
///
///  - `token`: 32 random bytes as hex, the session's secret for `alloy-host mcp` and `alloy-host hook`;
///  - `mcp.json` (Claude's `--mcp-config`): a stdio server, `<daemon binary> mcp --session <id>`;
///  - `settings.json` (Claude's `--settings`): command hooks, `<daemon binary> hook --session <id>`.
///
/// The directory is 0700 and the files 0600 (`SessionLaunchFiles`). The token is in neither JSON file, in no argument and in no
/// environment variable: the two subcommands read it from the file. Nothing here is logged. The directory is removed when the
/// session ends, and every directory is removed once when the daemon starts (a crashed run's leftovers).
struct HostLaunchFiles: Sendable {
    private let files: SessionLaunchFiles
    /// The `alloy-host` binary the CLI runs for `mcp` and `hook`.
    let binary: String

    init(home: URL = HostPaths.home(), binary: String = HostLaunchFiles.daemonBinary) {
        files = SessionLaunchFiles(supportDirectory: home)
        self.binary = binary
    }

    /// This daemon's own binary.
    static var daemonBinary: String {
        Bundle.main.executablePath ?? HostPaths.versionDir().appendingPathComponent("alloy-host").path
    }

    /// Where a session's files are.
    func directory(for sessionID: UUID) -> URL { files.directoryURL(for: sessionID) }

    /// Writes the token and, as asked, the MCP config (`mcp`) and the hook settings (`hooks`). Returns the paths for Claude's
    /// `--mcp-config` and `--settings`. Replaces what an earlier run of this session left.
    func write(sessionID: UUID, mcp: Bool, hooks: Bool) throws -> SessionLaunchFiles.Paths {
        let id = sessionID.uuidString.lowercased()
        let mcpConfig = mcp ? Self.json(["mcpServers": ["alloy": ["type": "stdio", "command": binary,
                                                                   "args": ["mcp", "--session", id]] as [String: Any]]]) : nil
        let settings = hooks ? Hooks.settingsJSON(command: Self.shellWord(binary) + " hook --session " + id) : nil
        let paths = try files.write(sessionID: sessionID, mcpConfig: mcpConfig, settings: settings)
        do { _ = try files.addFile(named: "token", text: Self.newToken(), sessionID: sessionID) } catch {
            files.remove(sessionID: sessionID)
            throw error
        }
        return paths
    }

    func remove(sessionID: UUID) { files.remove(sessionID: sessionID) }

    /// Removes every session's files: at daemon start, when no session of this run exists yet.
    func sweepAll() { files.removeAll() }

    static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0 ..< 32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    private static func json(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// `word` as one shell word: unchanged when it is made of plain characters, else single-quoted.
    static func shellWord(_ word: String) -> String {
        let plain = word.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0" ... "9").contains($0) || "/._-+".unicodeScalars.contains($0)) }
        return plain && !word.isEmpty ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
