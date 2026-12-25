import Foundation

/// Runs one child process to completion without occupying a thread of the cooperative pool: output is read by
/// readability handlers and the exit arrives through the termination handler. Shared by `GitProcess` and the local
/// host's `run`, so both keep the same timeout, output and cleanup behaviour.
/// Lets a caller end a run early: `cancel()` sends the child SIGTERM (the run's SIGKILL deadline still applies). Cancelling
/// before the child has started stops it as soon as it has.
public final class ProcessCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var action: (@Sendable () -> Void)?
    public init() {}

    public func cancel() {
        let run = lock.withLock { () -> (@Sendable () -> Void)? in cancelled = true; return action }
        run?()
    }

    func bind(_ terminate: @escaping @Sendable () -> Void) {
        let now = lock.withLock { () -> Bool in action = terminate; return cancelled }
        if now { terminate() }
    }
}

enum ProcessRunner {
    /// stderr is kept up to this many bytes.
    static let stderrCap = 64 * 1024

    /// A hung child gets SIGTERM after `terminateAfter` seconds and SIGKILL after `killAfter`, when the run also gives
    /// up whatever the process does; only the process started here is ever signalled. `environment` nil inherits.
    /// Test hook: runs after the finish hook is set and before the process starts (nil in production).
    nonisolated(unsafe) static var testHookBeforeRun: (@Sendable () -> Void)?

    static func run(_ executable: URL, _ args: [String], cwd: URL, environment: [String: String]?, stdin: Data?,
                    terminateAfter: Double, killAfter: Double, cancel: ProcessCancel? = nil) async -> GitResult {
        guard let cancel else {
            return await run(executable, args, cwd: cwd, environment: environment, stdin: stdin,
                             terminateAfter: terminateAfter, killAfter: killAfter, bindCancel: nil)
        }
        return await withTaskCancellationHandler {
            await run(executable, args, cwd: cwd, environment: environment, stdin: stdin,
                      terminateAfter: terminateAfter, killAfter: killAfter, bindCancel: cancel)
        } onCancel: { cancel.cancel() }
    }

    private static func run(_ executable: URL, _ args: [String], cwd: URL, environment: [String: String]?, stdin: Data?,
                            terminateAfter: Double, killAfter: Double, bindCancel: ProcessCancel?) async -> GitResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<GitResult, Never>) in
            // host-local: the local process runner behind GitProcess.run and LocalProcesses.run; a remote host runs through host.processes
            let process = ManagedProcess()
            process.executableURL = executable
            process.arguments = args
            process.currentDirectoryURL = cwd
            if let environment { process.environment = environment }
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            let inPipe: Pipe? = stdin == nil ? nil : Pipe()
            process.standardInput = inPipe ?? FileHandle.nullDevice
            #if canImport(Darwin)
            if let inPipe { _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) }
            #endif   // Linux: the daemon ignores SIGPIPE process-wide and writes see EPIPE
            let run = ProcessRun(continuation)
            out.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { handle.readabilityHandler = nil; run.outputEnded() } else { run.appendOut(chunk) }
            }
            err.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { handle.readabilityHandler = nil; run.errorEnded() } else { run.appendErr(chunk) }
            }
            process.terminationHandler = { run.exited($0.terminationStatus) }
            // The box and the finish hook exist before the process starts: a child that ends at once must still release them.
            let box = ProcessBox(process, run, out, err)
            run.setOnFinish { box.release() }
            defer { bindCancel?.bind { _ = box.terminateIfRunning() } }
            testHookBeforeRun?()
            do { try withDefaultSignalMask { try process.run() } } catch {
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                try? inPipe?.fileHandleForWriting.close()
                run.fail()
                return
            }
            if let inPipe, let stdin {
                // Off the caller's thread: a large write blocks until the child reads it.
                DispatchQueue.global().async {
                    try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
                    try? inPipe.fileHandleForWriting.close()
                }
            }
            // The deadlines hold only the box; finishing the run empties it and cancels both timers, so the process, its
            // pipes and the buffers are released at once rather than when the (possibly 600 s) kill deadline would fire.
            let terminateItem = DispatchWorkItem { if box.terminateIfRunning() { box.markTimedOut() } }
            let killItem = DispatchWorkItem { if box.killIfRunning() { box.markTimedOut() }; box.fail() }
            box.setTimers(terminateItem, killItem)
            DispatchQueue.global().asyncAfter(deadline: .now() + terminateAfter, execute: terminateItem)
            DispatchQueue.global().asyncAfter(deadline: .now() + killAfter, execute: killItem)
        }
    }
}

/// The state of one process run: output so far, whether it ended, how the process exited; resumes once.
private final class ProcessRun: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()
    private var outEnded = false
    private var errEnded = false
    private var status: Int32?
    private var timedOut = false
    private var done = false
    private let continuation: CheckedContinuation<GitResult, Never>
    /// Runs once when the run finishes, to cancel the deadlines and drop the process; set by `ProcessRunner.run`.
    private var onFinish: (@Sendable () -> Void)?

    /// Sets the finish hook under the lock; when the run is already done it runs at once.
    func setOnFinish(_ f: @escaping @Sendable () -> Void) {
        let now = lock.withLock { () -> Bool in
            if done { return true }
            onFinish = f
            return false
        }
        if now { f() }
    }

    init(_ c: CheckedContinuation<GitResult, Never>) { continuation = c }

    func appendOut(_ chunk: Data) { lock.withLock { out.append(chunk) } }
    func appendErr(_ chunk: Data) {
        lock.withLock {
            let room = ProcessRunner.stderrCap - err.count
            if room > 0 { err.append(chunk.prefix(room)) }
        }
    }
    func outputEnded() { lock.withLock { outEnded = true }; finishIfReady() }
    func errorEnded() { lock.withLock { errEnded = true }; finishIfReady() }
    func markTimedOut() { lock.withLock { timedOut = true } }
    func exited(_ code: Int32) {
        lock.withLock { status = code }
        finishIfReady()
        // A grandchild holding a pipe open must not hold the result back.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [self] in
            lock.withLock { outEnded = true; errEnded = true }
            finishIfReady()
        }
    }
    func fail() { resume(nil) }

    private func finishIfReady() {
        let ready: Bool = lock.withLock { outEnded && errEnded && status != nil && !done }
        if ready { resume(status) }
    }

    private func resume(_ code: Int32?) {
        let result: GitResult? = lock.withLock {
            guard !done else { return nil }
            done = true
            return GitResult(status: code ?? -1, stdout: out, stderr: err, timedOut: timedOut)
        }
        guard let result else { return }
        let finish = lock.withLock { () -> (@Sendable () -> Void)? in
            let f = onFinish
            onFinish = nil
            out = Data(); err = Data()
            return f
        }
        finish?()
        continuation.resume(returning: result)
    }
}

/// What the deadline timers touch: the process, its pipes and the run, all dropped (and the timers cancelled) when the
/// run finishes. `@unchecked Sendable`: every field is read and written under `lock`.
private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: ManagedProcess?
    private var run: ProcessRun?
    private var out: Pipe?
    private var err: Pipe?
    private var timers: [DispatchWorkItem] = []
    private var released = false
    init(_ p: ManagedProcess, _ r: ProcessRun, _ out: Pipe, _ err: Pipe) { process = p; run = r; self.out = out; self.err = err }
    func setTimers(_ a: DispatchWorkItem, _ b: DispatchWorkItem) {
        let already = lock.withLock { () -> Bool in
            if released { return true }
            timers = [a, b]
            return false
        }
        if already { a.cancel(); b.cancel() }
    }
    private func current() -> (ManagedProcess?, ProcessRun?) { lock.withLock { (process, run) } }
    func release() {
        let (p, o, e, t) = lock.withLock { () -> (ManagedProcess?, Pipe?, Pipe?, [DispatchWorkItem]) in
            defer { process = nil; run = nil; out = nil; err = nil; timers = []; released = true }
            return (process, out, err, timers)
        }
        t.forEach { $0.cancel() }
        o?.fileHandleForReading.readabilityHandler = nil
        e?.fileHandleForReading.readabilityHandler = nil
        p?.terminationHandler = nil
    }
    func markTimedOut() { current().1?.markTimedOut() }
    func fail() { current().1?.fail() }
    /// True when the process was still running.
    func terminateIfRunning() -> Bool {
        if let p = current().0, p.isRunning { p.terminate(); return true }
        return false
    }
    func killIfRunning() -> Bool {
        if let p = current().0, p.isRunning { kill(p.processIdentifier, SIGKILL); return true }
        return false
    }
}
