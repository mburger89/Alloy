import CHostSupport
import Foundation

#if os(Linux)
/// The child process type the host's own process runs use: `Process` elsewhere, `ChildProcess` on Linux.
///
/// swift-corelibs-foundation's `Process` starts one thread, the first time any process is run, that sits in a run loop for the
/// rest of the program's life and cannot be stopped. A daemon that has run a command (a git call, an agent, a login shell) would
/// then keep that thread forever; `ChildProcess` runs the same jobs with `posix_spawn` and a `pidfd` dispatch source and keeps no
/// thread of its own.
public typealias ManagedProcess = ChildProcess

/// Descriptors a spawned child must not inherit. Foundation's `Pipe` is not close-on-exec in the static SDK, so every pipe end
/// open in this process would otherwise stay open in each child (a stdin that never sees EOF, a read that waits for an unrelated
/// child). Every open descriptor above 2 that is not close-on-exec already (those go at exec anyway) is listed from /proc/self/fd;
/// without /proc, the numbers up to the open-file limit (at most `maxSweep`) that are open. (`posix_spawn_file_actions_addclosefrom_np`
/// is not in musl 1.2.5, so each gets a close action.) The program's own image is left alone: under a translation layer (Rosetta)
/// the layer keeps it open, and the child, still running translated code until its exec, needs it.
enum SpawnDescriptors {
    static let maxSweep: Int32 = 1 << 16

    static func toClose(openMax limit: Int = Int(sysconf(Int32(_SC_OPEN_MAX))), procPath: String = "/proc/self/fd") -> [Int32] {
        let image = Set(["/proc/self/exe", CommandLine.arguments.first ?? ""].compactMap { path -> String? in
            // host-local: the daemon's own program image on the machine it runs on, to keep it open across a spawn
            guard !path.isEmpty, let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            return String(cString: real)
        })
        func keep(_ fd: Int32) -> Bool {
            let flags = fcntl(fd, F_GETFD)
            if flags < 0 || flags & FD_CLOEXEC != 0 { return true }
            var buffer = [CChar](repeating: 0, count: 4097)
            let n = readlink("/proc/self/fd/\(fd)", &buffer, 4096)
            return n > 0 && image.contains(String(cString: buffer))
        }
        guard let dir = opendir(procPath) else { return sweep(openMax: limit).filter { !keep($0) } }
        defer { closedir(dir) }
        let dirFD = dirfd(dir)
        var fds: [Int32] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
            }
            if let fd = Int32(name), fd > 2, fd != dirFD { fds.append(fd) }
        }
        return fds.filter { !keep($0) }
    }

    static func sweep(openMax limit: Int) -> [Int32] {
        let top = limit > 0 ? Int32(min(limit, Int(maxSweep))) : maxSweep
        guard top > 3 else { return [] }
        return (3 ..< top).filter { fcntl($0, F_GETFD) >= 0 }
    }
}

/// The part of `Process` the host's callers use, on `posix_spawn`: a read source on a `pidfd` (Linux 5.3 and later; a 20 ms timer
/// on an older kernel) notices the exit and reaps the child, so nothing waits in a thread. Like `Process` it closes the parent's
/// copies of the child's end of every `Pipe` it was given, and it leaves the signal mask empty for the child.
public final class ChildProcess: @unchecked Sendable {
    public var executableURL: URL?
    public var arguments: [String]?
    /// nil: the child inherits this process's environment.
    public var environment: [String: String]?
    public var currentDirectoryURL: URL?
    /// `Pipe`, `FileHandle` or nil (inherit), as on `Process`.
    public var standardInput: Any?
    public var standardOutput: Any?
    public var standardError: Any?
    /// Called once, on a background queue, after the child has been reaped.
    public var terminationHandler: (@Sendable (ChildProcess) -> Void)?

    private let lock = NSLock()
    private var pid: Int32 = 0
    private var launched = false
    private var exited = false
    private var status: Int32 = 0
    private var reason: Process.TerminationReason = .exit
    private var watch: DispatchSourceProtocol?

    public init() {}

    public var processIdentifier: Int32 { lock.withLock { pid } }
    public var isRunning: Bool { lock.withLock { launched && !exited } }
    /// The exit code, or the signal number when the child died from a signal. Meaningful once it has ended.
    public var terminationStatus: Int32 { lock.withLock { status } }
    public var terminationReason: Process.TerminationReason { lock.withLock { reason } }

    public func run() throws {
        guard let executable = executableURL else { throw POSIXError(.ENOENT) }
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }

        // The child starts with an empty signal mask (libdispatch's workers block nearly every signal, and a child would inherit
        // that) and SIGPIPE at its default (this process ignores it).
        var none = sigset_t(), pipeSignal = sigset_t()
        sigemptyset(&none)
        sigemptyset(&pipeSignal)
        sigaddset(&pipeSignal, SIGPIPE)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &pipeSignal)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))

        // The child's descriptors 0 to 2, then every pipe end of ours closed in the child (the parent's end of a pipe must not
        // stay open there, or the child never sees EOF on its stdin).
        var pipeEnds: [Int32] = [], closeInParent: [FileHandle] = []
        func connect(_ target: Int32, _ endpoint: Any?, childEnd: (Pipe) -> FileHandle) {
            switch endpoint {
            case let pipe as Pipe:
                let end = childEnd(pipe)
                posix_spawn_file_actions_adddup2(&actions, end.fileDescriptor, target)
                pipeEnds.append(pipe.fileHandleForReading.fileDescriptor)
                pipeEnds.append(pipe.fileHandleForWriting.fileDescriptor)
                closeInParent.append(end)
            case let handle as FileHandle:
                posix_spawn_file_actions_adddup2(&actions, handle.fileDescriptor, target)
            default: break
            }
        }
        connect(0, standardInput) { $0.fileHandleForReading }
        connect(1, standardOutput) { $0.fileHandleForWriting }
        connect(2, standardError) { $0.fileHandleForWriting }
        // Then every other open descriptor above 2 (after the dup2s, so a dup2 source goes too): the child keeps its stdio only.
        for fd in Set(pipeEnds).union(SpawnDescriptors.toClose()).sorted() where fd > 2 { posix_spawn_file_actions_addclose(&actions, fd) }
        if let cwd = currentDirectoryURL { posix_spawn_file_actions_addchdir_np(&actions, cwd.path) }

        let argv = ([executable.path] + (arguments ?? [])).map { strdup($0) } + [nil]
        let env = (environment ?? ProcessInfo.processInfo.environment).map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for p in argv { free(p) }; for p in env { free(p) } }
        var child: pid_t = 0
        // host-local: the one place the daemon starts a child on the machine it runs on; every caller carries its own marker
        let rc = posix_spawn(&child, executable.path, &actions, &attributes, argv, env)
        // The parent's copies of the child's ends go, once each (a Pipe given for both stdout and stderr is closed once), and
        // also when the spawn failed: nothing is left to hold the pipe open.
        var closed = Set<Int32>()
        for handle in closeInParent where closed.insert(handle.fileDescriptor).inserted { try? handle.close() }
        guard rc == 0 else { throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO) }
        lock.withLock { pid = child; launched = true }
        watchForExit(child)
    }

    /// SIGTERM, when the child is running.
    public func terminate() { sendSignal(SIGTERM) }
    /// SIGINT, when the child is running.
    public func interrupt() { sendSignal(SIGINT) }

    private func sendSignal(_ number: Int32) {
        let target = lock.withLock { launched && !exited ? pid : 0 }
        if target > 0 { kill(target, number) }
    }

    private func watchForExit(_ child: pid_t) {
        let queue = DispatchQueue.global()
        let pidfd = alloy_pidfd_open(child)
        let source: DispatchSourceProtocol
        if pidfd >= 0 {
            let read = DispatchSource.makeReadSource(fileDescriptor: pidfd, queue: queue)
            read.setEventHandler { [self] in reapIfExited() }
            read.setCancelHandler { close(pidfd) }
            source = read
        } else {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
            timer.setEventHandler { [self] in reapIfExited() }
            source = timer
        }
        lock.withLock { watch = source }
        source.resume()
        // A child that ended before the source existed is seen by the pidfd at once (it is level-triggered); the timer finds it
        // on its first tick.
    }

    private func reapIfExited() {
        var raw: Int32 = 0
        let child = lock.withLock { pid }
        let result = waitpid(child, &raw, WNOHANG)
        if result == 0 { return }
        let handler: (@Sendable (ChildProcess) -> Void)? = lock.withLock {
            if exited { return nil }
            if result == child {
                if raw & 0x7f == 0 { status = (raw >> 8) & 0xff; reason = .exit } else { status = raw & 0x7f; reason = .uncaughtSignal }
            } else {
                status = -1  // somebody else reaped it (SIGCHLD ignored): no status to read
            }
            exited = true
            watch?.cancel()
            watch = nil
            return terminationHandler
        }
        handler?(self)
    }
}

extension ChildProcess {
    /// As `Process.waitUntilExit(timeout:)`: true once the child has ended; on timeout it is terminated, then killed after a
    /// short wait, and false is returned.
    @discardableResult
    public func waitUntilExit(timeout: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        if !isRunning { return true }
        terminate()
        let killAt = Date().addingTimeInterval(1)
        while isRunning, Date() < killAt { Thread.sleep(forTimeInterval: 0.01) }
        if isRunning {
            let target = processIdentifier
            if target > 0 { kill(target, SIGKILL) }
            let reapAt = Date().addingTimeInterval(1)
            while isRunning, Date() < reapAt { Thread.sleep(forTimeInterval: 0.01) }
        }
        return false
    }
}
#else
public typealias ManagedProcess = Process
#endif
