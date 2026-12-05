import AlloyCore
import AlloyRemote
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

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
            shutdown(fd, SHUT_WR)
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

    /// Tries the socket; if nothing listens, starts the daemon (through launchd when it can, else detached) and retries for up to 5 s.
    static func connectStartingDaemon() -> Int32? {
        do {
            let socket = try HostPaths.socket()
            if let fd = try UnixSocket.connect(socket) { return fd }
            pointCurrentAtThisBuild()
            if !LaunchAgent.start(home: HostPaths.home()) {
                // launchd was not used, or its start failed and the job is gone: the daemon may still have come up meanwhile.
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

    /// Spawns `alloy-host daemon` in its own session (setsid), with stdio on /dev/null.
    private static func startDaemon() -> Bool {
        guard let exe = Bundle.main.executablePath else { return false }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd in 0...2 { posix_spawn_file_actions_addopen(&actions, Int32(fd), "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Nothing but 0-2 may reach the daemon: an inherited ssh pipe would keep the SSH session from closing.
        #if canImport(Darwin)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        #else
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
        posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        #endif
        var pid: pid_t = 0
        let args = [exe, "daemon"]
        var argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        defer { for p in argv { free(p) } }
        guard posix_spawn(&pid, exe, &actions, &attr, &argv, environ) == 0 else { return false }
        // Reap it if it exits at once (it lost the start-up lock race), so it is not left a zombie. A daemon that keeps
        // running just keeps this thread waiting until the bridge exits.
        let reaper = Thread { var status: Int32 = 0; waitpid(pid, &status, 0) }
        reaper.stackSize = 64 * 1024
        reaper.start()
        return true
    }
}
