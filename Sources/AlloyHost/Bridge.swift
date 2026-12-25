import AlloyCore
import AlloyRemote
import Foundation

/// `alloy-host bridge`: what `ssh <host> alloy-host bridge` runs. Connects to the daemon's socket (starting the daemon,
/// detached, if it is not running), then pipes stdin/stdout to it. Exits 0 when the connection ends, 1 if the daemon refused
/// the handshake or could not be reached.
enum Bridge {
    static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        guard let fd = connectStartingDaemon() else {
            // stderr-ok: relayed by ssh to the laptop, whose SSHLink classifies it (the text is part of that contract)
            FileHandle.standardError.write(Data("alloy-host: cannot reach the daemon\n".utf8))
            AlloyLog.logger(.host).error("bridge: cannot reach the daemon")
            exit(1)
        }
        // stdin -> socket. On EOF, half-close so the daemon sees the end and closes its side.
        let upstream = Thread {
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = read(STDIN_FILENO, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                if (try? fdWriteAll(fd, Data(chunk[0..<n]))) == nil { break }
            }
            shutdown(fd, LibC.shutWR)
        }
        upstream.stackSize = 256 * 1024
        upstream.start()

        // socket -> stdout. The first line is the daemon's handshake reply; a refusal ends the bridge with status 1.
        let reader = FDReader(fd: fd)
        guard let first = reader.readLine() else { exit(1) }
        try? fdWriteAll(STDOUT_FILENO, first + Data([0x0A]))
        if HandshakeReply.decode(first)?.handshake == nil { exit(1) }
        let done = DispatchSemaphore(value: 0)
        let stream = reader.stream()
        Task {
            for await chunk in stream { try? fdWriteAll(STDOUT_FILENO, chunk) }
            done.signal()  // only after everything the daemon sent has been written
        }
        done.wait()
        exit(0)
    }

    /// Tries the socket; if nothing listens, starts the daemon (through launchd or the systemd user service when it can, else
    /// detached) and retries for up to 5 s.
    static func connectStartingDaemon() -> Int32? {
        do {
            let socket = try HostPaths.socket()
            if let fd = try UnixSocket.connect(socket) { return fd }
            pointCurrentAtThisBuild()
            if !startSupervised(home: HostPaths.home()) {
                // No supervisor was used, or its start failed and the job is gone: the daemon may still have come up meanwhile.
                if let fd = try UnixSocket.connect(socket) { return fd }
                guard startDaemon() else { return nil }
            }
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if let fd = try UnixSocket.connect(socket) { return fd }
                usleep(20_000)
            }
        } catch {
            // stderr-ok: relayed by ssh to the laptop, whose SSHLink classifies it (the text is part of that contract)
            FileHandle.standardError.write(Data("alloy-host: \(error)\n".utf8))
            AlloyLog.logger(.host).error("bridge: \(String(describing: error), privacy: .private)")
        }
        return nil
    }

    /// Starts the daemon through the platform's supervisor: launchd on macOS, the systemd user service on Linux.
    private static func startSupervised(home: URL) -> Bool {
        #if os(Linux)
        return SystemdUnit.start(home: home)
        #else
        return LaunchAgent.start(home: home)
        #endif
    }

    /// No daemon is listening and one is about to start (through launchd, which runs `<home>/current/alloy-host`, or detached):
    /// make `current` this bridge's own version, so a stopped server comes back on the newest build the app installed. Only
    /// when this binary's version directory holds it (a bridge run from elsewhere leaves `current` alone), and only while no
    /// daemon owns `daemon.lock`: a daemon that is up (or starting) keeps the build it runs. The lock is released before the
    /// start. Accepted: two bridges of different builds that both find no daemon at once race, and the later write wins; the
    /// daemon that starts then is one of the two builds, both installed and valid.
    static func pointCurrentAtThisBuild() {
        let home = HostPaths.home()
        let version = HostPaths.version
        let installed = HostPaths.versionDir(home: home, version: version).appendingPathComponent("alloy-host").path
        guard FileManager.default.isExecutableFile(atPath: installed), HostPaths.current(home: home) != version else { return }
        let fd = open(HostPaths.lockFile(home: home).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }  // closing also releases the lock
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        try? HostPaths.setCurrent(version: version, home: home)
        flock(fd, LOCK_UN)
    }

    /// Spawns `alloy-host daemon` in its own session (setsid), with stdio on /dev/null. On Linux its stderr goes to
    /// `<home>/daemon.log` instead (appended to; there is no journal for a daemon outside a unit). A log over 1 MB is emptied first.
    private static func startDaemon() -> Bool {
        guard let exe = Bundle.main.executablePath else { return false }
        #if os(Linux)
        let log = HostPaths.home().appendingPathComponent("daemon.log").path
        truncateLogIfOver(log, limit: maxLogBytes)
        chmod(log, 0o600)  // a log from an older run keeps owner-only access too (ENOENT: the spawn creates it with 0600)
        return spawnDetached(executable: exe, arguments: ["daemon"], stderrPath: log) != nil
        #else
        return spawnDetached(executable: exe, arguments: ["daemon"]) != nil
        #endif
    }

    static let maxLogBytes = 1_048_576

    /// Empties the file at `path` when it is larger than `limit` bytes. No file, or a file within the limit, is left alone.
    static func truncateLogIfOver(_ path: String, limit: Int) {
        var info = stat()
        guard stat(path, &info) == 0, Int(info.st_size) > limit else { return }
        _ = truncate(path, 0)
    }

    /// Spawns `executable` in its own session (setsid) with stdin on /dev/null, stdout on `stdoutPath` and stderr on `stderrPath` (both /dev/null by default), and
    /// nothing but 0-2 open in it: an inherited ssh pipe would keep the SSH session from closing. Returns the pid; the child
    /// is reaped by a background thread, so it is never left a zombie.
    static func spawnDetached(executable exe: String, arguments: [String], stdoutPath: String = "/dev/null",
                              stderrPath: String = "/dev/null") -> pid_t? {
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t? = nil
        var attr: posix_spawnattr_t? = nil
        #else
        var actions = posix_spawn_file_actions_t()
        var attr = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, stdoutPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if stderrPath == "/dev/null" {
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        } else {
            posix_spawn_file_actions_addopen(&actions, 2, stderrPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        }
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        #if canImport(Darwin)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        #else
        // Linux has no close-everything-else spawn flag (musl lacks addclosefrom_np). Every descriptor this program opens
        // is close-on-exec from creation; this sweep also covers the ones it merely inherited (an ssh pipe, say).
        markAllDescriptorsCloseOnExec()
        posix_spawnattr_setflags(&attr, Int16(LibC.spawnSetsid))
        #endif
        var pid: pid_t = 0
        var argv: [UnsafeMutablePointer<CChar>?] = ([exe] + arguments).map { strdup($0) } + [nil]
        defer { for p in argv { free(p) } }
        #if canImport(Darwin)
        let rc = withDefaultSignalMask { posix_spawn(&pid, exe, &actions, &attr, &argv, environ) }
        #else
        // Swift 6 rejects reading the C `environ` global; the process environment is what it holds.
        var envStrings: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for p in envStrings { free(p) } }
        let rc = withDefaultSignalMask { posix_spawn(&pid, exe, &actions, &attr, &argv, &envStrings) }
        #endif
        guard rc == 0 else { return nil }
        // Reap it if it exits at once (it lost the start-up lock race), so it is not left a zombie. A daemon that keeps
        // running just keeps this thread waiting until the bridge exits.
        let child = pid
        let reaper = Thread { var status: Int32 = 0; waitpid(child, &status, 0) }
        reaper.stackSize = 64 * 1024
        reaper.start()
        return pid
    }

    #if !canImport(Darwin)
    /// Sets FD_CLOEXEC on every open descriptor above 2 (from /proc/self/fd). Without /proc (a chroot, some containers) it does
    /// the same another way rather than leave an inherited descriptor, an ssh pipe say, open in the daemon.
    private static func markAllDescriptorsCloseOnExec() {
        guard let dir = opendir("/proc/self/fd") else { markDescriptorsWithoutProc(); return }
        defer { closedir(dir) }
        let dirFD = dirfd(dir)
        var fds: [Int32] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
            }
            if let fd = Int32(name), fd > 2, fd != dirFD { fds.append(fd) }
        }
        for fd in fds { _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC) }
    }

    /// The fallback of `markAllDescriptorsCloseOnExec`: a loop over the descriptor numbers up to the open-file limit, at most
    /// `maxSweep`. (`close_range(3, ~0, CLOSE_RANGE_CLOEXEC)` would do it in one call, but musl 1.2.5 has no wrapper and glibc's
    /// is not imported into Swift.)
    static let maxSweep: Int32 = 1 << 16
    static func markDescriptorsWithoutProc(openMax limit: Int = Int(sysconf(Int32(_SC_OPEN_MAX)))) {
        let top = limit > 0 ? Int32(min(Int(limit), Int(maxSweep))) : maxSweep
        guard top > 3 else { return }
        for fd in 3 ..< top {
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
        }
    }
    #endif
}
