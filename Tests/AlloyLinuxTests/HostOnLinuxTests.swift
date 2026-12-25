#if os(Linux)
import AlloyCore
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing
@testable import AlloyHost
@testable import AlloyRemote

/// The host daemon on Linux (static musl): the facts that differ from macOS.
@Suite(.serialized) struct HostOnLinuxTests {
    /// The `alloy-host` that `scripts/linux-test.sh` copies beside the .xctest (or the SwiftPM debug build).
    static func hostBinary() -> URL {
        let beside = TestProducts.directory
            .map { $0.appendingPathComponent("alloy-host") }
        if let beside, FileManager.default.isExecutableFile(atPath: beside.path) { return beside }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/alloy-host")
    }

    /// A daemon on a temp home; `stop()` kills only our own child.
    final class Daemon: @unchecked Sendable {
        let home = TempDir("lin-host")
        let process = Process()
        /// With `controllingTerminal` the daemon runs under util-linux `script`, on a pty that is its controlling terminal.
        let terminalHolder = Pipe()
        let usesScript: Bool
        init(extraEnv: [String: String] = [:], controllingTerminal: Bool = false) throws {
            var env = ProcessInfo.processInfo.environment
            usesScript = controllingTerminal
            for (key, value) in extraEnv { env[key] = value }
            env["ALLOY_HOST_HOME"] = home.url.path
            env.removeValue(forKey: "ALLOY_HOST_APP_VERSION")
            env["ALLOY_HOST_LAUNCHD"] = "0"
            if controllingTerminal {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
                process.arguments = ["-qfec", "exec '\(HostOnLinuxTests.hostBinary().path)' daemon", "/dev/null"]
                process.standardInput = terminalHolder   // script ends when its input does
            } else {
                process.executableURL = HostOnLinuxTests.hostBinary()
                process.arguments = ["daemon"]
                process.standardInput = FileHandle.nullDevice
            }
            process.environment = env
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        }
        /// The daemon's pid: the process itself, or the child of `script`.
        func daemonPID() -> pid_t? {
            let me = process.processIdentifier
            for _ in 0..<100 {
                if let text = try? String(contentsOfFile: "/proc/\(me)/task/\(me)/children", encoding: .utf8),
                   let first = text.split(separator: " ").first, let pid = pid_t(first) { return pid }
                usleep(50_000)
            }
            return nil
        }
        func stop() {
            if process.isRunning, let child = daemonPID(), child != process.processIdentifier, usesScript { kill(child, SIGKILL) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        /// A connected descriptor, retrying until the daemon listens.
        func connectFD() async throws -> Int32 {
            let socket = try HostPaths.socket(home: home.url)
            for _ in 0..<200 {
                if let fd = try UnixSocket.connect(socket) { return fd }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw HostSocketError(what: "daemon never listened", code: 0)
        }
        /// Handshakes and opens the control and blob channels.
        func connect() async throws -> (fd: Int32, rpc: JSONRPCConnection) {
            let c = try await connectWithBlobs()
            return (c.fd, c.rpc)
        }
        private let clients = Locked<[Int32: StreamedSocket]>([:])
        /// Closes a descriptor that `connect()` or `connectWithBlobs()` returned, after its reader thread has ended.
        func closeClient(_ fd: Int32) {
            if let client = clients.withLock({ $0.removeValue(forKey: fd) }) { client.close() } else { close(fd) }
        }
        func connectWithBlobs() async throws -> (fd: Int32, rpc: JSONRPCConnection, blobs: BlobStore) {
            let fd = try await connectFD()
            let hello = Handshake(appVersion: HostPaths.version, role: .client)
            try fdWriteAll(fd, hello.line())
            let client = StreamedSocket(fd: fd)
            clients.withLock { $0[fd] = client }
            let reply = try #require(client.reader.readLine().flatMap(HandshakeReply.decode))
            let daemon = try #require(reply.handshake)
            let mux = Mux(send: { try fdWriteAll(fd, $0) }, incoming: client.stream(), role: .client,
                          localWindow: hello.window, peerWindow: daemon.window)
            let rpc = JSONRPCConnection(channel: await mux.open(Handshake.controlChannel), requestTimeout: .seconds(30))
            let blobs = BlobStore()
            await blobs.receive(from: await mux.open(HostRPC.blobChannel))
            await rpc.start()
            return (fd, rpc, blobs)
        }
    }

    /// The trimmed ICU data that `scripts/build-linux-host.sh` links must load and answer, whatever language the server runs
    /// in: the smoke binary is linked with the same data as `alloy-host` (`scripts/linux-test.sh` stages it beside the bundle).
    @Test(arguments: [nil, "en_US.UTF-8", "de_DE.UTF-8", "ja_JP.UTF-8", "C"] as [String?])
    func trimmedIcuDataAnswersUnderEveryLanguage(lang: String?) throws {
        let smoke = try #require(TestProducts.directory?.appendingPathComponent("AlloyLinuxSmoke"), "no test products directory")
        #expect(FileManager.default.isExecutableFile(atPath: smoke.path), "\(smoke.path) is not staged: run scripts/linux-test.sh")
        var env = ProcessInfo.processInfo.environment
        for key in ["LANG", "LANGUAGE", "LC_ALL", "LC_CTYPE", "LC_COLLATE", "LC_TIME", "LC_NUMERIC", "LC_MESSAGES"] { env.removeValue(forKey: key) }
        if let lang { env["LANG"] = lang }
        env["TZ"] = "America/New_York"
        let process = Process()
        process.executableURL = smoke
        process.environment = env
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errors = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationReason == .exit && process.terminationStatus == 0, "LANG=\(lang ?? "(unset)"): \(process.terminationReason) \(process.terminationStatus) \(errors)")
        #expect(text.contains("alloy-linux-smoke icu ok"), "LANG=\(lang ?? "(unset)"): \(text) \(errors)")
        // The calls the host makes without a locale (ImageEncoding's number text, ScratchFolder's calendar, TimeZone.current), with
        // the TZ set above: the same under every LANG. Foundation on Linux reports en_001 as the current locale whatever LANG says.
        let lines = Set(text.split(separator: "\n").map(String.init))
        for want in ["alloy-linux-smoke current number=1,234.6",
                     "alloy-linux-smoke current calendar=2023-11-14 hour 17 weekday 3",
                     "alloy-linux-smoke current timezone=America/New_York offset -18000"] {
            #expect(lines.contains(want), "LANG=\(lang ?? "(unset)"): missing '\(want)' in \(text)")
        }
        // Locales the trimmed data lacks come out in the root form, with no grouping separator when the process has no usable
        // LANG (unset or C: ICU's default is then en_US_POSIX), and with the English separators otherwise. The SDK's full data
        // would give "1.234,6" for de_DE; nothing here crashes or comes out empty.
        let plain = lang == nil || lang == "C"
        let want = "alloy-linux-smoke current locale=en_001 de_DE number=\(plain ? "1234.6" : "1,234.6") ja_JP number=\(plain ? "1234.6" : "1,234.6")"
        #expect(lines.contains(want), "LANG=\(lang ?? "(unset)"): missing '\(want)' in \(text)")
    }

    @Test func versionIsFirst16HexOfOwnBinary() throws {
        let binary = Self.hostBinary()
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--version"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(text.count == 16)
        #expect(text == String(SHA256Digest.hex(try Data(contentsOf: binary)).prefix(16)))
    }

    @Test func helloReportsLinux() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let (fd, rpc) = try await daemon.connect()
        defer { daemon.closeClient(fd) }
        let hello: HostRPC.HelloResult = try await HostRPC.call(
            .hello, HostRPC.HelloParams(clientID: UUID(), clientName: "linux-test"), on: rpc)
        #expect(hello.os == "Linux")
        #expect(["aarch64", "x86_64"].contains(hello.arch))
        #expect(hello.home == daemon.home.url.path)
        #expect(hello.agentsAvailable == true)
    }

    /// The login-shell lookup inside the real daemon (the musl binary), which has no terminal: this run is started over ssh without one,
    /// and the daemon is also a session of its own. The user's shell sets up the PATH from a `.profile` and `.bashrc` of a temp HOME.
    @Test func loginShellLookupAnswersInADaemonWithoutATerminal() async throws {
        let fakeHome = TempDir("lin-login-home")
        try Data("if [ -n \"$BASH_VERSION\" ]; then . \"$HOME/.bashrc\"; fi\n".utf8).write(to: fakeHome.file(".profile"))
        try Data("case $- in *i*) ;; *) return;; esac\nexport PATH=$HOME/fakebin:$PATH\n".utf8).write(to: fakeHome.file(".bashrc"))
        try FileManager.default.createDirectory(at: fakeHome.file("fakebin"), withIntermediateDirectories: true)
        let tool = fakeHome.file("fakebin/alloy-fake-agent")
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let daemon = try Daemon(extraEnv: ["HOME": fakeHome.url.path])
        defer { daemon.stop() }
        // No controlling terminal: tty_nr (the fifth field after the command in /proc/<pid>/stat) is 0.
        let stat = try String(contentsOfFile: "/proc/\(daemon.process.processIdentifier)/stat", encoding: .utf8)
        let fields = try #require(stat.range(of: ") ", options: .backwards)).upperBound
        #expect(stat[fields...].split(separator: " ").dropFirst(4).first == "0", "the daemon has a controlling terminal: \(stat)")
        let (fd, rpc) = try await daemon.connect()
        defer { daemon.closeClient(fd) }
        let started = ContinuousClock.now
        let git: HostRPC.LocateResult = try await HostRPC.call(.locate, HostRPC.LocateParams(name: "git"), on: rpc)
        #expect(git.path == "/usr/bin/git")
        let agent: HostRPC.LocateResult = try await HostRPC.call(.locate, HostRPC.LocateParams(name: "alloy-fake-agent"), on: rpc)
        #expect(agent.path == tool.path)
        let path: HostRPC.LoginPATHResult = try await HostRPC.call(.loginPATH, HostRPC.Empty(), on: rpc)
        #expect(path.path?.hasPrefix("\(fakeHome.url.path)/fakebin:") == true, "\(path.path ?? "nil")")
        #expect(path.path?.split(separator: ":").contains("/usr/bin") == true)
        #expect(started.duration(to: .now) < .seconds(6))
        #expect(kill(daemon.process.processIdentifier, 0) == 0)
    }

    /// The shell the daemon starts has no controlling terminal, even when the daemon itself has one (a daemon started from a login
    /// session): it is spawned in a session of its own. An rc file records the shell's own tty_nr; the caller's must not be 0, so
    /// this cannot become trivially true.
    @Test func theShellHasNoTerminalEvenWhenTheDaemonHasOne() async throws {
        let fakeHome = TempDir("lin-tty-home")
        try Data("if [ -n \"$BASH_VERSION\" ]; then . \"$HOME/.bashrc\"; fi\n".utf8).write(to: fakeHome.file(".profile"))
        // tty_nr is the fifth field after the command name's closing parenthesis.
        try Data("case $- in *i*) ;; *) return;; esac\nsed 's/.*) //' /proc/$$/stat | cut -d' ' -f5 > \"$HOME/shell.tty\"\n".utf8).write(to: fakeHome.file(".bashrc"))
        let daemon = try Daemon(extraEnv: ["HOME": fakeHome.url.path], controllingTerminal: true)
        defer { daemon.stop() }
        let pid = try #require(daemon.daemonPID())
        func tty(_ stat: String) -> Int? {
            stat.range(of: ") ", options: .backwards).flatMap { Int(stat[$0.upperBound...].split(separator: " ").dropFirst(4).first ?? "") }
        }
        let own = try String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8)
        #expect(try #require(tty(own)) != 0, "the daemon should have a controlling terminal here: \(own)")
        let (fd, rpc) = try await daemon.connect()
        defer { daemon.closeClient(fd) }
        let _: HostRPC.LocateResult = try await HostRPC.call(.locate, HostRPC.LocateParams(name: "git"), on: rpc)
        let recorded = try String(contentsOf: fakeHome.file("shell.tty"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(recorded == "0", "the login shell has controlling terminal \(recorded)")
    }

    /// Agents run with the server user's own logins: no GUI session is needed, so the feature is on without launchd.
    @Test func agentsFeatureOnLinux() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let (fd, rpc) = try await daemon.connect()
        defer { daemon.closeClient(fd) }
        let hello: HostRPC.HelloResult = try await HostRPC.call(
            .hello, HostRPC.HelloParams(clientID: UUID(), clientName: "linux-test"), on: rpc)
        #expect(hello.agentsAvailable)
        #expect(hello.features.contains("agents"))
        #expect(HostInfoService.features(agentsAvailable: true).contains("agents"))
    }

    /// What the daemon ignores or blocks for itself must not reach the programs it runs: an ignored or blocked SIGTERM would make
    /// every agent and tool unstoppable. (macOS's Foundation resets these; swift-corelibs on Linux does not.)
    @Test func childrenOfTheDaemonStartWithDefaultSignals() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let (fd, rpc, blobs) = try await daemon.connectWithBlobs()
        defer { daemon.closeClient(fd) }
        let _: HostRPC.HelloResult = try await HostRPC.call(
            .hello, HostRPC.HelloParams(clientID: UUID(), clientName: "signals"), on: rpc)
        let started = ContinuousClock.now
        let reply: HostRPC.RunResult = try await HostRPC.call(.run, HostRPC.RunParams(
            executable: "/bin/sh", args: .init(inline: ["-c", "grep -E '^Sig(Blk|Ign)' /proc/self/status; exec sleep 30"]), cwd: "/",
            terminateAfter: 1, killAfter: 20), on: rpc)
        let run = try await reply.hostRun(blobs: blobs)
        let text = String(decoding: run.stdout, as: UTF8.self)
        func mask(_ name: String) -> UInt64? {
            text.split(separator: "\n").first { $0.hasPrefix(name) }
                .flatMap { UInt64($0.split(whereSeparator: { $0 == " " || $0 == "\t" }).last ?? "", radix: 16) }
        }
        let term: UInt64 = 1 << 14, pipe: UInt64 = 1 << 12  // SIGTERM 15, SIGPIPE 13
        #expect(started.duration(to: .now) < .seconds(10), "SIGTERM ended the child (else it ran until the 20 s kill): \(text)")
        let blocked = try #require(mask("SigBlk"), "\(text)"), ignored = try #require(mask("SigIgn"), "\(text)")
        #expect(blocked & (term | pipe) == 0, "SigBlk \(String(blocked, radix: 16))")
        #expect(ignored & (term | pipe) == 0, "SigIgn \(String(ignored, radix: 16))")
    }

    /// libdispatch's worker threads block nearly every signal, and a child inherits the mask of the thread that spawns it: the
    /// spawn helper must give the child an empty mask (else SIGTERM never ends it) and leave the worker's own mask as it was.
    @Test func spawnHelperClearsTheMaskOfADispatchWorkerOnlyWhileSpawning() async throws {
        struct Seen: Sendable { var before: Bool, during: Bool, after: Bool, childMask: String }
        let seen = await withCheckedContinuation { (c: CheckedContinuation<Seen, Never>) in
            DispatchQueue.global().async {
                func termBlocked() -> Bool {
                    var mask = sigset_t()
                    pthread_sigmask(SIG_BLOCK, nil, &mask)
                    return sigismember(&mask, SIGTERM) == 1
                }
                let before = termBlocked()
                var during = true, childMask = ""
                withDefaultSignalMask {
                    during = termBlocked()
                    let p = Process(), out = Pipe()
                    p.executableURL = URL(fileURLWithPath: "/bin/sh")
                    p.arguments = ["-c", "grep '^SigBlk' /proc/self/status"]
                    p.standardOutput = out
                    try? p.run()
                    childMask = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    p.waitUntilExit()
                }
                c.resume(returning: Seen(before: before, during: during, after: termBlocked(), childMask: childMask))
            }
        }
        #expect(seen.before, "the premise: a libdispatch worker blocks SIGTERM")
        #expect(!seen.during)
        #expect(seen.childMask.contains("SigBlk:\t0000000000000000"), "\(seen.childMask)")
        #expect(seen.after, "the worker's own mask is restored")
    }

    /// A client that stops reading, lets the daemon block in `write` on a full socket, and then vanishes: the daemon's write
    /// meets a closed peer (EPIPE, and SIGPIPE unless the daemon handles it). The daemon must survive and keep serving.
    @Test func daemonSurvivesClientEPIPE() async throws {
        let daemon = try Daemon()
        defer { daemon.stop() }
        let big = daemon.home.file("big.bin")
        try Data(repeating: 0x5A, count: 4 << 20).write(to: big)
        let fd = try await daemon.connectFD()
        var closed = false
        defer { if !closed { close(fd) } }
        // The raw handshake and request, with no reader on the client side at all. The client's receive window for the blob
        // channel (16 MiB) is above the 4 MiB reply, so flow control never holds the daemon back: only a full socket does.
        let hello = Handshake(appVersion: HostPaths.version, role: .client, window: .init(blob: 16 << 20))
        try fdWriteAll(fd, hello.line())
        let reader = FDReader(fd: fd)
        let reply = try #require(reader.readLine().flatMap(HandshakeReply.decode))  // one line, read synchronously
        let peer = try #require(reply.handshake)
        let (silence, _) = AsyncStream<Data>.makeStream()  // never yields: nothing reads the mux
        let mux = Mux(send: { try fdWriteAll(fd, $0) }, incoming: silence, role: .client,
                      localWindow: hello.window, peerWindow: peer.window)
        let rpc = JSONRPCConnection(channel: await mux.open(Handshake.controlChannel), requestTimeout: .seconds(120))
        _ = await mux.open(HostRPC.blobChannel)
        await rpc.start()
        let read = Task { () -> Void in
            let _: HostRPC.ReadResult? = try? await HostRPC.call(.read, HostRPC.ReadParams(path: big.path), on: rpc)
        }
        // Wait for the daemon's output to back up: bytes queued in our receive buffer stop growing, well short of the 4 MiB
        // reply, which means the daemon is blocked in write(2).
        func queued() -> Int {
            var n: Int32 = 0
            return ioctl(fd, UInt(FIONREAD), &n) == 0 ? Int(n) : -1
        }
        var last = -1, steady = 0
        for _ in 0..<400 where steady < 5 {  // at most ~8 s; stops as soon as the queue has been the same for 5 samples
            try await Task.sleep(for: .milliseconds(20))
            let now = queued()
            steady = (now > 64 << 10 && now == last) ? steady + 1 : 0
            last = now
        }
        #expect(steady >= 5 && last < 4 << 20, "the daemon never blocked on a full socket (queued \(last) bytes)")
        // Gone, with the reply unread: the daemon's blocked write now fails with EPIPE.
        shutdown(fd, LibC.shutRDWR)
        close(fd)
        closed = true
        read.cancel()
        for _ in 0..<10 {  // up to 500 ms for a SIGPIPE death to show
            try await Task.sleep(for: .milliseconds(50))
            if !daemon.process.isRunning { break }
        }
        #expect(daemon.process.isRunning, "a client that vanishes mid-reply must not kill the daemon (SIGPIPE)")
        let (fd2, rpc2) = try await daemon.connect()
        defer { daemon.closeClient(fd2) }
        let pong: String = try await HostRPC.call(.ping, HostRPC.Empty(), on: rpc2)
        #expect(pong == "pong")
    }

    /// A child started the way the bridge starts the daemon sees only 0-2 (plus the one `ls` opens to list them), even when
    /// the parent holds a listening socket and a stray descriptor that was opened without close-on-exec.
    @Test func spawnedChildInheritsNoDaemonFds() throws {
        // Fill the low numbers (close-on-exec, so none reaches the child) so the two descriptors below are far above `ls`'s own.
        let padding = (0..<8).map { _ in open("/dev/null", O_RDONLY | O_CLOEXEC) }
        defer { for fd in padding { close(fd) } }
        let dir = TempDir("lin-spawn")
        let listener = try UnixSocket.listen(try HostPaths.socket(home: dir.url))
        defer { close(listener) }
        let stray = open("/dev/null", O_RDONLY)  // no O_CLOEXEC: only the sweep keeps this out of the child
        defer { close(stray) }
        #expect(listener > 9 && stray > 9)
        #expect(fcntl(listener, F_GETFD) & FD_CLOEXEC != 0, "the listening socket is close-on-exec from creation")
        let out = dir.file("fds.txt")
        let pid = try #require(Bridge.spawnDetached(executable: "/bin/sh", arguments: ["-c", "ls /proc/self/fd"],
                                                    stdoutPath: out.path))
        // The bridge's reaper thread waits on the pid, so poll for the output and the child's end instead.
        var text = ""
        for _ in 0..<200 {
            text = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
            if !text.isEmpty, kill(pid, 0) != 0 { break }
            usleep(25_000)
        }
        let listed = Set(text.split(separator: "\n").compactMap { Int($0) })
        #expect(!listed.isEmpty, "ls printed nothing")
        // 0, 1, 2 and the descriptor `ls` opens on the directory it lists (3: everything else was closed on exec).
        #expect(listed.isSubset(of: [0, 1, 2, 3]), "the child saw descriptors \(listed.sorted())")
    }

    /// Without /proc the descriptor sweep must still keep an inherited descriptor out of the daemon (it used to do nothing).
    @Test func descriptorSweepWithoutProcStillMarksCloseOnExec() {
        let stray = open("/dev/null", O_RDONLY)  // no O_CLOEXEC
        defer { close(stray) }
        #expect(stray > 2 && fcntl(stray, F_GETFD) & FD_CLOEXEC == 0)
        Bridge.markDescriptorsWithoutProc()
        #expect(fcntl(stray, F_GETFD) & FD_CLOEXEC != 0)
    }

    /// A limit of fewer than four descriptors (or none reported) leaves nothing above 2 to sweep; it used to trap on `3 ..< top`.
    @Test func descriptorSweepWithATinyLimitDoesNotTrap() {
        for limit in [-1, 0, 1, 2, 3] { Bridge.markDescriptorsWithoutProc(openMax: limit) }
    }
}
#endif
