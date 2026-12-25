import AlloyCore
import AlloyRemote
import Foundation

/// The `proc.*` methods: `LocalProcesses` on the server. Output of `run` and `git` goes back as one blob (`RunResult`).
/// Locating a command runs a login shell (blocking, up to 5 s), so it runs on the daemon's worker pool; a run that is waiting
/// holds no thread. Cancelling the request (`$/cancelRequest`, or the client's connection ending) sends the child SIGTERM.
///
/// Guard: `proc.run`, and `proc.git` with `readOnly: false`, fail with `takenOver` when the working directory is under a root
/// that another client owns (`Projects.checkProcess`; checked at start only).
///
/// Children start with default signal dispositions and an empty signal mask, so the deadline kill in `ProcessRunner` works
/// (`daemonChildrenGetDefaultSigterm`). macOS: `Foundation.Process` resets what the daemon ignores (SIGTERM, for its
/// dispatch-source handler). Linux: Foundation resets neither, so the daemon handles SIGTERM instead of ignoring it (a handler is
/// reset by exec; `Daemon.installTermHandler`) and spawns with the mask cleared (`withDefaultSignalMask`; dispatch workers block
/// nearly every signal).
struct ProcService: HostService {
    let projects: Projects
    let processes = LocalProcesses()

    func register(on router: RPCRouter) {
        typealias R = HostRPC
        let processes = processes, projects = projects, pool = Daemon.workers

        router.register(.loginPATH) { (_, _: R.Empty) -> R.LoginPATHResult in
            R.LoginPATHResult(path: try await pool.run { processes.loginPATHBlocking() })
        }
        router.register(.locate) { (_, p: R.LocateParams) -> R.LocateResult in
            let found = try await pool.run {
                processes.locateBlocking(p.name, override: p.override, extraDirectories: p.extraDirectories.map { URL(fileURLWithPath: $0) })
            }
            return R.LocateResult(path: found?.path)
        }
        router.register(.run) { (connection, p: R.RunParams) -> R.RunResult in
            let args = try await p.args.decode(blobs: connection.blobs)
            let stdin = try await p.stdin.asyncMap { try await connection.blobs.claim($0) }
            try projects.checkProcess(cwd: p.cwd, from: connection)
            let run = await processes.run(URL(fileURLWithPath: p.executable), args, cwd: URL(fileURLWithPath: p.cwd), stdin: stdin,
                                          environment: p.environment, terminateAfter: p.terminateAfter, killAfter: p.killAfter,
                                          cancel: ProcessCancel())
            return try await R.RunResult.make(run, blobs: connection.blobs, over: connection.blobChannel)
        }
        router.register(.git) { (connection, p: R.GitParams) -> R.GitResult in
            let args = try await p.args.decode(blobs: connection.blobs)
            let stdin = try await p.stdin.asyncMap { try await connection.blobs.claim($0) }
            if !p.readOnly { try projects.checkProcess(cwd: p.root, from: connection) }
            // The first use probes git (blocking): keep that on the pool.
            try await pool.run { _ = GitExecutable.current }
            let run = await processes.git(args, in: URL(fileURLWithPath: p.root), stdin: stdin, readOnly: p.readOnly,
                                          terminateAfter: p.terminateAfter, killAfter: p.killAfter, cancel: ProcessCancel())
            return try await R.GitResult.make(run, blobs: connection.blobs, over: connection.blobChannel)
        }
    }
}

extension Optional {
    fileprivate func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        if let value = self { return try await transform(value) }
        return nil
    }
}
