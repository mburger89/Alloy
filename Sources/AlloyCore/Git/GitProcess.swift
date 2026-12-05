import Foundation

/// The outcome of one git run. `status` is -1 when git is unusable, failed to launch, or was abandoned after SIGKILL; a SIGTERMed git reports its
/// signal number. Rely on `timedOut` to detect a kill.
public struct GitResult: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool
    /// The run never reached a remote host: its link is down (see `HostRun.unreachable`).
    public var unreachable = false
    /// The host refused the run: another Mac has the project (see `HostRun.refusal`).
    public var refusal: HostAccessError?

    public init(status: Int32, stdout: Data = Data(), stderr: Data = Data(), timedOut: Bool = false) {
        self.status = status; self.stdout = stdout; self.stderr = stderr; self.timedOut = timedOut
    }
}

public enum GitProcess {
    /// stderr is kept up to this many bytes.
    static let stderrCap = ProcessRunner.stderrCap

    /// Runs git in `root`. The wait does not occupy a thread of the cooperative pool: output is read by readability
    /// handlers and the exit arrives through the termination handler. A hung git gets SIGTERM after `terminateAfter`
    /// seconds and SIGKILL after `killAfter`, when the run also gives up whatever the process does; only the process
    /// started here is ever signalled. Read runs set `GIT_OPTIONAL_LOCKS=0`; write runs leave it unset.
    public static func run(_ args: [String], in root: URL, stdin: Data? = nil, readOnly: Bool,
                           terminateAfter: Double = 10, killAfter: Double = 12, cancel: ProcessCancel? = nil) async -> GitResult {
        await run(args, in: root, stdin: stdin, readOnly: readOnly, terminateAfter: terminateAfter, killAfter: killAfter,
                  resolution: GitExecutable.current, cancel: cancel)
    }

    /// `run` over a given resolution; only a `.usable` one ever starts a process. Tests inject the others.
    static func run(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool, terminateAfter: Double, killAfter: Double,
                    resolution: GitExecutable.Resolution, cancel: ProcessCancel? = nil) async -> GitResult {
        guard case .usable(let path, _) = resolution else { return GitResult(status: -1) }
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GIT_LITERAL_PATHSPECS"] = "1"
        if readOnly { env["GIT_OPTIONAL_LOCKS"] = "0" } else { env.removeValue(forKey: "GIT_OPTIONAL_LOCKS") }
        // host-local: the resolved git executable runs on this Mac
        let result = await ProcessRunner.run(URL(fileURLWithPath: path), args, cwd: root, environment: env, stdin: stdin,
                                             terminateAfter: terminateAfter, killAfter: killAfter, cancel: cancel)
        noteOutcome(args, result)
        return result
    }

    static let knownSubcommands: Set<String> = [
        "status", "diff", "show", "log", "ls-files", "cat-file", "add", "commit", "checkout", "fetch", "clone", "rev-parse",
        "blame", "branch", "reset", "restore", "stash", "apply", "merge", "pull", "push", "rev-list", "for-each-ref", "config",
        "init", "remote", "tag", "switch", "update-index", "diff-index", "ls-tree", "symbolic-ref", "worktree", "check-ignore",
    ]

    /// The git subcommand of `args`, for logging: global options and their values (`-C <dir>`, `-c <k=v>`, `--git-dir <d>`,
    /// `--work-tree <d>`, `--opt=value`) are skipped, and anything outside the known list is "other", so a path never
    /// becomes the "verb".
    static func subcommand(_ args: [String]) -> String {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "-C" || a == "-c" || a == "--git-dir" || a == "--work-tree" || a == "--namespace" { i += 2; continue }
            if a.hasPrefix("-") { i += 1; continue }
            return knownSubcommands.contains(a) ? a : "other"
        }
        return "other"
    }

    /// Process-wide: one line per failing-to-ok transition across all repos, not per repo.
    nonisolated(unsafe) private static var lastRunFailed = false
    private static let failureLock = NSLock()

    /// Logs a git that timed out or could not start: once when it begins failing, again only after a run worked, so a
    /// poller against a hung repository does not log every cycle. A nonzero exit is git's normal answer, not logged.
    static func noteOutcome(_ args: [String], _ result: GitResult) {
        let failed = result.timedOut || result.status == -1
        let transition = failureLock.withLock { () -> Bool in
            defer { lastRunFailed = failed }
            return failed && !lastRunFailed
        }
        guard transition else { return }
        let verb = subcommand(args)
        let log = AlloyLog.logger(.git)
        if result.timedOut { log.error("git \(verb, privacy: .public) timed out") }
        else { log.error("git \(verb, privacy: .public) failed to run") }
    }
}
