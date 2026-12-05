import Foundation

/// Processes on this Mac. `git` is `GitProcess.run`; `locate` wraps `ClaudeLocator` and `CommandLocator` unchanged.
public struct LocalProcesses: HostProcesses {
    public init() {}

    public var isLocal: Bool { true }

    public var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    public func loginPATH() async -> String? { loginPATHBlocking() }
    /// Runs a login shell the first time (blocking, up to 5 s): for a caller on a thread of its own.
    public func loginPATHBlocking() -> String? { ClaudeLocator.loginShell().path }

    public func locate(_ name: String, override: String?, extraDirectories: [URL]) async -> URL? {
        locateBlocking(name, override: override, extraDirectories: extraDirectories)
    }

    public func locateBlocking(_ name: String, override: String?, extraDirectories: [URL]) -> URL? {
        let executable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
        let home = NSHomeDirectory()
        if name == "claude" {
            if let found = try? ClaudeLocator.locate(override: override, loginShellLookup: ClaudeLocator.loginShellLookup,
                                                     isExecutable: executable, home: home) { return found }
        } else {
            if let override, !override.isEmpty, executable(override) { return URL(fileURLWithPath: override) }
            let lookup = { CommandLocator.loginShellLookup(names: [name])[name] }
            if let found = CommandLocator.locate(name: name, loginShellLookup: lookup, isExecutable: executable, home: home) {
                return found
            }
        }
        for dir in extraDirectories {
            let candidate = dir.appendingPathComponent(name)
            if executable(candidate.path) { return candidate }
        }
        return nil
    }

    public func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
                    terminateAfter: Double, killAfter: Double) async -> HostRun {
        await run(executable, args, cwd: cwd, stdin: stdin, environment: environment, terminateAfter: terminateAfter,
                  killAfter: killAfter, cancel: nil)
    }

    /// `run`, where cancelling the calling task (or `cancel.cancel()`) sends the child SIGTERM; the kill deadline still applies.
    public func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
                    terminateAfter: Double, killAfter: Double, cancel: ProcessCancel?) async -> HostRun {
        let r = await ProcessRunner.run(executable, args, cwd: cwd, environment: environment, stdin: stdin,
                                        terminateAfter: terminateAfter, killAfter: killAfter, cancel: cancel)
        return HostRun(status: r.status, stdout: r.stdout, stderr: r.stderr, timedOut: r.timedOut)
    }

    public func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool,
                    terminateAfter: Double, killAfter: Double) async -> HostRun {
        await git(args, in: root, stdin: stdin, readOnly: readOnly, terminateAfter: terminateAfter, killAfter: killAfter, cancel: nil)
    }

    public func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool,
                    terminateAfter: Double, killAfter: Double, cancel: ProcessCancel?) async -> HostRun {
        let r = await GitProcess.run(args, in: root, stdin: stdin, readOnly: readOnly,
                                     terminateAfter: terminateAfter, killAfter: killAfter, cancel: cancel)
        return HostRun(status: r.status, stdout: r.stdout, stderr: r.stderr, timedOut: r.timedOut)
    }
}
