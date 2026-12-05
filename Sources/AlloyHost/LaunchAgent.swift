import AlloyCore
import AlloyRemote
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The launchd user agent that keeps `alloy-host daemon` running on a macOS server.
///
/// The label is version-independent; the plist points at `<home>/current/alloy-host`, so switching `current` to a new version
/// needs no new plist. Environment (all optional, for tests and packaging):
/// - `ALLOY_HOST_LAUNCHD=0` disables launchd entirely (the bridge then starts the daemon with setsid).
/// - `ALLOY_LAUNCHCTL` replaces `/bin/launchctl` (a fake that records its arguments).
/// - `ALLOY_LAUNCH_AGENTS_DIR` replaces `~/Library/LaunchAgents`.
enum LaunchAgent {
    static let label = "dev.alloy.host"

    /// The exit code with which a daemon asks launchd for a restart (EX_TEMPFAIL). The plist's KeepAlive restarts only after an
    /// unsuccessful exit, so a clean exit 0 (`stop`, or losing the start-up lock) stays down. Used by `host.upgrade` (later).
    static let restartExitCode: Int32 = 75

    /// The agent's property list. Built with `PropertyListSerialization`, never by string templating. `home` is made absolute.
    /// `ALLOY_HOST_HOME` is passed on because launchd starts jobs with a bare environment. No `ProcessType`: Background would
    /// throttle CPU and I/O, and the daemon answers an editor waiting on it. No log paths yet (logging is undecided).
    static func plist(home: URL) -> Data {
        let home = home.standardizedFileURL
        let dictionary: [String: Any] = [
            "Label": label,
            "ProgramArguments": [home.appendingPathComponent("current/alloy-host").path, "daemon"],
            "EnvironmentVariables": ["ALLOY_HOST_HOME": home.path],
            "KeepAlive": ["SuccessfulExit": false],
            "RunAtLoad": true,
        ]
        // A dictionary of plain property-list types always serializes.
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0) else {
            preconditionFailure("a dictionary of plain property-list types always serializes")
        }
        return data
    }

    /// True when this process is the job launchd started for `label`. launchd sets `XPC_SERVICE_NAME` to the job's label for
    /// every process it starts (a login shell or an ssh session gets `0` or nothing), and children inherit it, so a daemon
    /// that a bridge spawned with setsid is not mistaken for one. Reads one environment variable: no side effects.
    static func isRunningUnderLaunchd(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["XPC_SERVICE_NAME"] == label
    }

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["ALLOY_HOST_LAUNCHD"] != "0"
    }

    static func agentsDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["ALLOY_LAUNCH_AGENTS_DIR"], !override.isEmpty { return URL(fileURLWithPath: override, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }

    static func plistURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        agentsDirectory(environment: environment).appendingPathComponent("\(label).plist")
    }

    private static var guiDomain: String { "gui/\(getuid())" }

    /// Runs launchctl with stdio on /dev/null; its exit status, or nil when it cannot be run or does not finish within 4 s.
    private static func launchctl(_ arguments: [String]) -> Int32? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ALLOY_LAUNCHCTL"] ?? "/bin/launchctl")
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { return nil }
        if exited.wait(timeout: .now() + 4) == .timedOut {
            p.terminate()
            return nil
        }
        return p.terminationStatus
    }

    /// Whether `dev.alloy.host` is loaded in this user's GUI domain.
    static func isLoaded() -> Bool { launchctl(["print", "\(guiDomain)/\(label)"]) == 0 }

    /// Starts the daemon through launchd, once. Returns false (the caller falls back to setsid) when launchd is disabled, there
    /// is no GUI session (`launchctl print gui/<uid>` fails, e.g. nobody is logged in), `<home>/current/alloy-host` is not an
    /// executable yet, or launchctl fails. Loaded label (but no socket, so the job is down or still starting): `kickstart` it
    /// rather than bootstrap again; it does nothing to a job that is already running. The plist is written back first if it is
    /// gone (Stop Server deletes it but launchd keeps the job loaded until logout), so a reconnect after a stop starts the
    /// daemon at the next login again. Not loaded: write the plist and bootstrap.
    static func start(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard isEnabled(environment: environment) else { return false }
        let program = home.standardizedFileURL.appendingPathComponent("current/alloy-host").path
        guard FileManager.default.isExecutableFile(atPath: program) else { return false }
        guard launchctl(["print", guiDomain]) == 0 else { return false }
        let file = plistURL(environment: environment)
        if isLoaded() {
            if !FileManager.default.fileExists(atPath: file.path) { _ = writePlist(home: home, to: file) }
            return launchctl(["kickstart", "\(guiDomain)/\(label)"]) == 0 || settleFailedStart()
        }
        guard writePlist(home: home, to: file) else { return false }
        return launchctl(["bootstrap", guiDomain, file.path]) == 0 || settleFailedStart()
    }

    /// Writes the agent's plist to `file`; false (logged) when it can't.
    private static func writePlist(home: URL, to file: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try plist(home: home).write(to: file, options: .atomic)
            return true
        } catch {
            AlloyLog.logger(.host).error("cannot write the launchd plist: \(String(describing: error), privacy: .private)")
            return false
        }
    }

    /// After a failed or timed-out bootstrap/kickstart the job may still be loaded or about to start. If it is, the caller waits
    /// on it (true): a setsid daemon beside it could win the lock and leave launchd's copy to be restarted again and again.
    /// If not, boot it out (in case the call finishes late) and report false, so the caller may fall back.
    private static func settleFailedStart() -> Bool {
        if isLoaded() { return true }
        _ = launchctl(["bootout", "\(guiDomain)/\(label)"])
        return false
    }

    /// Deletes `~/Library/LaunchAgents/dev.alloy.host.plist` (or the injected directory's), so launchd does not start the daemon
    /// at the next login. A missing file is fine.
    static func removePlist(environment: [String: String] = ProcessInfo.processInfo.environment) {
        unlink(plistURL(environment: environment).path)
    }

    /// Unloads the agent when it is loaded, so KeepAlive cannot restart the daemon. True when it is not loaded afterwards.
    @discardableResult
    static func bootOut(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard isEnabled(environment: environment), isLoaded() else { return true }
        return launchctl(["bootout", "\(guiDomain)/\(label)"]) == 0
    }
}
