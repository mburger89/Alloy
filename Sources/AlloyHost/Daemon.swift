import AlloyCore
import AlloyRemote
import AlloyRPC
import Foundation

/// The persistent per-user daemon. It never exits on its own; only `stop` ends it. A client that closes control channel 1
/// ends its connection (the daemon tears it down and the client sees EOF).
///
/// One daemon per `ALLOY_HOST_HOME`, whatever its version: a flock on `<home>/daemon.lock` makes a second start-up exit quietly,
/// so two bridges that race to start it end up with one daemon. The socket (`<home>/host.sock`) and `daemon.pid` do not depend on
/// the version, so a bridge of any version reaches whichever daemon is running.
nonisolated(unsafe) private var termPipeWriteFD: Int32 = -1

enum Daemon {
    nonisolated(unsafe) private static var lockFD: Int32 = -1

    /// The threads blocking file-system and login-shell work runs on: at most 8 at once, none while idle.
    static let workers = WorkerPool(width: 8)
    /// Bytes of file contents the daemon holds in memory for answers on their way to clients, across all connections.
    static let payloadBudget = AsyncBudget(capacity: 64 << 20)
    static let projects = Projects()
    /// Daemon-owned resumable streams (ptys, agent sessions); they outlive connections and drop their ended ones on idle.
    static let streams = StreamRegistry(registerIdle: { Idle.register($0) })
    /// Who runs sessions (agents, ptys): what `host.sessions` counts and `host.stopSessions` ends.
    static let sessionOwners = SessionOwners()
    /// `alloy-host mcp` and `alloy-host hook` connections: the tunnel of an agent's Alloy tools to the laptop.
    static let tools: ToolService = {
        let tools = ToolService(projects: projects)
        Idle.register { tools.pruneToolLists() }  // an ended session's remembered tool list is not kept through idle
        return tools
    }()
    /// The method table every connection dispatches into (see `RPCRouter`).
    static let router: RPCRouter = {
        let router = RPCRouter()
        HostServices.register(on: router, projects: projects, streams: streams, owners: sessionOwners, tools: tools)
        return router
    }()
    /// Writes to a vanished peer fail with EPIPE instead of killing the process. On Linux this is a no-op handler, not SIG_IGN: an
    /// ignored signal is inherited by every program the daemon starts, a handled one is reset to the default by exec.
    static func ignoreSIGPIPEForThisProcessOnly() {
        #if canImport(Darwin)
        signal(SIGPIPE, SIG_IGN)
        #else
        signal(SIGPIPE) { _ in }
        #endif
    }

    /// The first line of a connection (the handshake) must be complete within this many seconds of the connection, in total
    /// (a client that drips bytes does not extend it).
    static let handshakeTimeout = 10

    static func run() -> Never {
        ignoreSIGPIPEForThisProcessOnly()
        // Detach hygiene: make the home absolute, then leave whatever directory the bridge (or ssh) started us in.
        setenv("ALLOY_HOST_HOME", HostPaths.home().path, 1)
        chdir("/")
        let home = HostPaths.home()
        let dir = HostPaths.versionDir()
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            chmod(home.path, 0o700)
            chmod(dir.path, 0o700)
        } catch { fail("cannot create the version directory", error) }

        lockFD = open(HostPaths.lockFile().path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {  // another daemon owns this directory
            logger.debug("daemon start skipped: another daemon owns the lock")
            exit(0)
        }

        // Launch files of agent sessions that a crashed daemon left (no session of this run exists yet).
        HostLaunchFiles().sweepAll()

        let socketURL: URL
        do { socketURL = try HostPaths.socket() } catch { fail("cannot compute the socket path", error) }
        unlink(socketURL.path)  // stale: we hold the lock, so nobody is serving it
        let listener: Int32
        do { listener = try UnixSocket.listen(socketURL) } catch { fail("cannot listen on the socket", error) }
        writePID()
        installTermHandler()
        Idle.enter()
        MemoryProbe.startIfRequested()
        logger.notice("daemon started: version \(HostPaths.version, privacy: .public), pid \(getpid(), privacy: .public), supervisor \(HostInfoService.supervisor(), privacy: .public)")

        // Connections are accepted from a dispatch read source, not a thread parked in `accept`: an idle daemon then owns no
        // thread for it (libdispatch runs the handler on a worker only when a client connects). The listener is non-blocking so
        // the handler never parks a worker, and the accepted descriptors are made blocking again (they inherit the flag).
        let flags = fcntl(listener, F_GETFL)
        _ = fcntl(listener, F_SETFL, flags | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: DispatchQueue(label: "alloy-host.accept"))
        var failures = AcceptFailureLog()
        source.setEventHandler {
            while true {
                #if canImport(Musl)
                let client = accept4(listener, nil, nil, SOCK_CLOEXEC)  // no window in which a concurrent spawn inherits it
                #else
                let client = accept(listener, nil, nil)  // (the glibc build is for tests only; the fcntl below closes it on exec)
                #endif
                if client < 0 {
                    // The daemon is persistent: no accept error ends it. A peer that reset before accept (ECONNABORTED, EPROTO)
                    // or a signal (EINTR) is just retried; an empty queue (EAGAIN) waits for the next event. Any other failure
                    // (running out of descriptors, say) leaves the listener readable, so the source pauses for 100 ms.
                    let code = errno
                    switch code {
                    case EINTR, ECONNABORTED, EPROTO: continue
                    case EAGAIN: return
                    default:
                        switch failures.failed(code) {
                        case .error: logger.error("accept failed: errno \(code, privacy: .public)")
                        case .debug: logger.debug("accept failed again: errno \(code, privacy: .public)")
                        }
                        source.suspend()
                        nonisolated(unsafe) let paused = source  // a DispatchSource is thread-safe; swift-corelibs does not say so
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { paused.resume() }
                        return
                    }
                }
                if failures.recovered() { logger.notice("accept recovered") }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
                #if canImport(Darwin)
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                #endif
                serve(client)
            }
        }
        source.resume()
        acceptSource = source
        dispatchMain()
    }

    /// The `stop` request: removes the socket and PID file and exits 0. A daemon that launchd started also deletes its plist, and
    /// one that systemd started disables and removes its unit (without stopping it: that would signal this process), so
    /// "stopped" holds across logins (the next bridge writes it again). Exit 0 is final for `Restart=on-failure`.
    static func stopProcess() -> Never {
        #if os(Linux)
        if SystemdUnit.isRunningUnderSystemd() { SystemdUnit.retireFromInside() }
        #else
        if LaunchAgent.isRunningUnderLaunchd() { LaunchAgent.removePlist() }
        #endif
        cleanUpAndExit(reason: "stop requested")
    }

    /// Removes the socket, PID and idle files and exits 0. SIGTERM (`launchctl bootout`, logout, `systemctl stop`) ends here and keeps the plist or unit.
    /// `host.upgrade` ends here with `LaunchAgent.restartExitCode`, which makes launchd start `<home>/current`.
    static func cleanUpAndExit(code: Int32 = 0, reason: String) -> Never {
        logger.notice("daemon stopping: \(reason, privacy: .public), exit code \(code, privacy: .public)")
        // From here no new shell or agent is admitted (the snapshots below would miss it), and no new connection is accepted.
        markStopping()
        PtySession.hangUpAll()
        endAgentsAndSweepLaunchFiles()
        if let socket = try? HostPaths.socket() { unlink(socket.path) }
        unlink(HostPaths.pidFile().path)
        unlink(HostPaths.versionDir().appendingPathComponent("idle").path)
        exit(code)
    }

    /// Ends every agent process (SIGINT, SIGTERM, SIGKILL over 2 s each, in parallel) and removes the launch files, so neither an
    /// agent nor a session token outlives the daemon. Waits for the agents at most 5 s: this runs on the way out.
    private static func endAgentsAndSweepLaunchFiles() {
        let done = DispatchSemaphore(value: 0)
        Task {
            _ = await sessionOwners.stopAll()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
        HostLaunchFiles().sweepAll()
    }

    private static let stoppingFlag = Locked(false)

    /// True once the daemon has begun to stop (`cleanUpAndExit`): `pty.start` and `agent.start` refuse from then on.
    static var isStopping: Bool { stoppingFlag.withLock { $0 } }

    /// Throws when the daemon is stopping: what the start paths check before and after they create a session.
    static func requireNotStopping() throws {
        if isStopping { throw JSONRPCError(code: RPCErrors.serverError, message: "the server is stopping") }
    }

    /// Sets the stopping flag and stops accepting connections.
    static func markStopping() {
        stoppingFlag.withLock { $0 = true }
        acceptSource?.cancel()
    }

    #if DEBUG
    /// TEST ONLY: clears the stopping flag an in-process test set.
    static func resetStoppingForTests() { stoppingFlag.withLock { $0 = false } }
    #endif

    nonisolated(unsafe) private static var termSource: (any DispatchSourceProtocol)?
    nonisolated(unsafe) private static var acceptSource: DispatchSourceRead?

    /// SIGTERM runs the graceful cleanup from a dispatch source (never from an async-unsafe signal handler).
    private static func installTermHandler() {
        #if canImport(Darwin)
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        source.setEventHandler { cleanUpAndExit(reason: "SIGTERM") }
        #else
        // Linux: an ignored signal stays ignored across exec (Foundation's Process does not reset it, as it does on macOS), and
        // every agent and tool the daemon starts would then ignore SIGTERM. A handled signal is reset to the default by exec, so a
        // plain handler writes to a self-pipe that a dispatch read source watches.
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            // SIGTERM then ends the daemon at once, without removing its socket and pid file: say so.
            logger.error("SIGTERM handler not installed: pipe failed (errno \(errno, privacy: .public))")
            signal(SIGTERM, SIG_DFL)
            return
        }
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        // A handler must never block on a full pipe: a signal that finds it full has already left one byte for the source.
        _ = fcntl(fds[1], F_SETFL, fcntl(fds[1], F_GETFL) | O_NONBLOCK)
        termPipeWriteFD = fds[1]
        signal(SIGTERM) { _ in
            // The handler runs on any thread, between a syscall and the errno read after it: leave errno as it was found.
            let saved = errno
            var byte: UInt8 = 1
            _ = write(termPipeWriteFD, &byte, 1)
            errno = saved
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fds[0], queue: .global())
        source.setEventHandler { cleanUpAndExit(reason: "SIGTERM") }
        #endif
        source.resume()
        termSource = source
    }

    /// Exits with `restartExitCode` after every connection's queued output has been written (bounded wait), so launchd (or the next
    /// bridge) starts `<home>/current`. For `host.upgrade`, once `current` has been switched.
    static func restart() {
        Task.detached {
            await drainConnections()
            // `cleanUpAndExit` blocks (it waits for the agents): on a dispatch thread, never on a cooperative one.
            DispatchQueue.global().async { cleanUpAndExit(code: LaunchAgent.restartExitCode, reason: "upgrade restart") }
        }
    }

    /// Waits until each live connection's write queue is empty, but not longer than 5 s in all (a client that does not read
    /// must not hold the restart, however many there are). The drains are not cancellable, so they run unstructured and the
    /// first of "all drained" and "5 s passed" ends the wait.
    static func drainConnections() async {
        let live = connections.withLock { Array($0.values) }
        guard !live.isEmpty else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let state = Locked((remaining: live.count, resumed: false))
            @Sendable func finish() {
                if state.withLock({ s -> Bool in defer { s.resumed = true }; return !s.resumed }) { continuation.resume() }
            }
            for connection in live {
                Task {
                    await connection.drainWrites()
                    if state.withLock({ s -> Bool in s.remaining -= 1; return s.remaining == 0 }) { finish() }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(5)) { finish() }
        }
    }

    /// The daemon's log (category `host`). Its stderr goes to /dev/null, so this is the only place its messages are read.
    static let logger = AlloyLog.logger(.host)

    /// `message` is a fixed text (an error's description is added private, below), so nothing user-owned reaches the public log.
    private static func fail(_ message: String, _ error: (any Error)? = nil) -> Never {
        logger.error("daemon cannot start: \(message, privacy: .public) \(error.map { String(describing: $0) } ?? "", privacy: .private)")
        exit(1)
    }

    private static func writePID() {
        let url = HostPaths.pidFile()
        let tmp = url.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: Data("\(getpid())\n".utf8), attributes: [.posixPermissions: 0o600])
        rename(tmp.path, url.path)
    }

    /// Handshake on a thread of its own (the first line is a blocking read), then the mux and control RPC.
    private static func serve(_ fd: Int32) {
        let reader = FDReader(fd: fd)
        let thread = Thread {
            // A client that connects and does not finish its first line must not hold this thread: after the deadline the
            // socket is shut down, which ends the blocked read. Cancelled (and a no-op) once the line is in.
            let finished = Locked(false)
            let deadline = DispatchWorkItem { if !finished.withLock({ $0 }) { shutdown(fd, LibC.shutRDWR) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(handshakeTimeout), execute: deadline)
            let first = reader.readLine()
            finished.withLock { $0 = true }
            deadline.cancel()
            guard let line = first else { close(fd); return }
            // A tool connection (`alloy-host mcp` / `hook`) says so instead of handshaking, and is never answered with one.
            // One that names a tool but is not a good hello is closed on without a word, like a wrong token.
            if ToolHello.isToolLine(line) {
                if let hello = ToolHello.decode(line) { tools.serve(hello, fd: fd, reader: reader) } else { close(fd) }
                return
            }
            let reply = HandshakeReply.answer(to: line)
            try? fdWriteAll(fd, reply.line())
            guard let daemon = reply.handshake, let client = Handshake.decode(line) else { close(fd); return }
            Idle.clientConnected()
            let connection = Connection(fd: fd, reader: reader, localWindow: daemon.window, peerWindow: client.window)
            connections.withLock { $0[connection.token] = connection }  // before the mux starts reading
            logger.notice("connection \(connection.token, privacy: .public) opened")
            connection.start()
        }
        thread.stackSize = 256 * 1024
        thread.start()
    }

    /// Live connections by token (never by descriptor: numbers are reused). The JSON-RPC connection holds itself only weakly,
    /// so this table, through `Connection.rpc`, is what keeps it alive.
    private static let connections = Locked<[UInt64: Connection]>([:])
    private static let nextToken = Locked<UInt64>(0)

    /// Owns one client's descriptor. The descriptor is closed exactly once, after the mux, RPC and writer thread have shut down,
    /// so a late reply can never land on a closed (or reused) descriptor number.
    private final class Connection: @unchecked Sendable {
        let token: UInt64
        private let fd: Int32
        private let reader: FDReader
        private let localWindow: Handshake.Windows
        private let peerWindow: Handshake.Windows
        private let lock = NSLock()
        private var mux: Mux?
        private var rpc: JSONRPCConnection?
        private var host: HostConnection?
        private var tornDown = false
        /// Why the mux ended (set by its `onClose`, which runs before `mux.close()` returns).
        private var closeReason: MuxCloseReason?
        /// The only writer of the descriptor: the mux's `send` enqueues here (bounded), the writer thread does the blocking
        /// writes. A failed write shuts the socket down, so the client sees EOF and our reader ends and tears down.
        private let writer: ConnectionWriter

        init(fd: Int32, reader: FDReader, localWindow: Handshake.Windows, peerWindow: Handshake.Windows) {
            self.fd = fd
            self.reader = reader
            self.localWindow = localWindow
            self.peerWindow = peerWindow
            token = Daemon.nextToken.withLock { $0 += 1; return $0 }
            writer = ConnectionWriter(fd: fd, onFailure: { shutdown(fd, LibC.shutRDWR) })
        }

        func drainWrites() async { await writer.drain() }

        func start() {
            let writer = writer
            let mux = Mux(
                send: { data in try await writer.send(data) },
                incoming: reader.stream(onEnd: { [weak self] in Task { await self?.teardown() } }),
                role: .daemon, localWindow: localWindow, peerWindow: peerWindow,
                // The read loop can end without EOF (bad frame, protocol violation): the reader thread would then wait for
                // demand forever, so release the connection here too.
                onClose: { [weak self] reason in
                    self?.lock.withLock { self?.closeReason = reason }
                    Task { await self?.teardown() }
                })
            lock.withLock { self.mux = mux }
            Task { await openChannels(mux: mux) }
        }

        /// Opens every channel we serve before the peer can use it (the mux caps unopened ids). When the control channel ends
        /// (the client closed it), the whole connection is torn down so the client sees EOF instead of an unserved channel 1.
        private func openChannels(mux: Mux) async {
            let writer = writer
            let control = ControlChannel(await mux.open(Handshake.controlChannel), onEnd: { [weak self] in
                Task { await self?.teardown() }
            })
            let blobChannel = await mux.open(HostRPC.blobChannel)
            // A peer that breaks the blob protocol ends the whole connection. Receiving starts before any claim and closes
            // the channel after the peer's end (the mux holds a half-closed channel until we do).
            let blobs = BlobStore(onViolation: { Task { await mux.close() } })
            await blobs.receive(from: blobChannel)
            let host = HostConnection(token: token, blobs: blobs, blobChannel: blobChannel, mux: mux)
            let rpc = JSONRPCConnection(channel: control)
            host.bind(rpc: rpc, drain: { await writer.drain() })
            // At most `maxOutstanding` requests are taken off the wire at a time (`maxExecuting` of them running, the rest waiting
            // in their own task for a turn): past that the read loop stops reading channel 1 and the mux window holds the client
            // back. Notifications (`$/cancelRequest`) never take a permit, so they are served while fewer than `maxOutstanding`
            // requests are outstanding. The permit comes back when the request's handling ends.
            await rpc.setRequestGate { _ = try? await host.outstanding.acquire(1) }
            await rpc.onRawRequest { request in
                defer { host.outstanding.release(1) }
                return await Daemon.router.dispatch(host, request)
            }
            await rpc.onNotification { method, params in
                if method == "$/cancelRequest", let id = params?["id"]?.intValue { host.cancelRequest(id) }
            }
            let alive = lock.withLock { () -> Bool in
                if tornDown { return false }
                self.rpc = rpc
                self.host = host
                return true
            }
            if alive { await rpc.start() } else { await rpc.close(); host.closed() }
        }

        func teardown() async {
            let (tornDownNow, mux, rpc, host) = lock.withLock { () -> (Bool, Mux?, JSONRPCConnection?, HostConnection?) in
                guard !tornDown else { return (false, nil, nil, nil) }
                tornDown = true
                return (true, self.mux, self.rpc, self.host)
            }
            guard tornDownNow else { return }
            shutdown(fd, LibC.shutRD)
            reader.stop()
            await mux?.close()
            await rpc?.close()
            host?.closed()
            // The reader thread must be gone before the descriptor is closed: a `read` after the close could hit a reused
            // descriptor number. (It ends on the shutdown and `stop()` above.) Then stop the writer, wake a write still
            // blocked on a full socket, wait for the writer thread to leave, and close for good.
            await reader.waitUntilEnded()
            writer.stop()
            shutdown(fd, LibC.shutRDWR)
            await writer.waitUntilExited()
            close(fd)
            Daemon.connections.withLock { _ = $0.removeValue(forKey: token) }
            let reason = lock.withLock { closeReason } ?? .clean
            Daemon.logger.notice("connection \(self.token, privacy: .public) closed: \(String(describing: reason), privacy: .public)")
            Idle.clientDisconnected()
        }
    }
}

/// The control RPC's byte channel: the mux channel, plus a callback when its incoming side ends (pull-based, so the mux's
/// flow control still applies).
private final class ControlChannel: RPCByteChannel, @unchecked Sendable {
    private let inner: MuxChannel
    let incoming: AsyncStream<Data>

    private final class IteratorBox: @unchecked Sendable {
        var iterator: AsyncStream<Data>.Iterator
        init(_ iterator: AsyncStream<Data>.Iterator) { self.iterator = iterator }
        func next() async -> Data? { await iterator.next() }
    }

    init(_ inner: MuxChannel, onEnd: @escaping @Sendable () -> Void) {
        self.inner = inner
        let box = IteratorBox(inner.incoming.makeAsyncIterator())
        incoming = AsyncStream(unfolding: {
            let next = await box.next()
            if next == nil { onEnd() }
            return next
        })
    }

    func send(_ data: Data) async throws { try await inner.send(data) }
    func close() async { await inner.close() }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T { try lock.withLock { try body(&value) } }
}

/// What the accept loop logs for a persistent failure (it retries every 100 ms): one error when the errno is new, repeats at
/// debug, and one notice when an accept succeeds again.
struct AcceptFailureLog {
    enum Level: Equatable { case error, debug }
    private var last: Int32?

    mutating func failed(_ code: Int32) -> Level {
        defer { last = code }
        return last == code ? .debug : .error
    }

    /// True once, on the first success after a failure.
    mutating func recovered() -> Bool {
        defer { last = nil }
        return last != nil
    }
}
