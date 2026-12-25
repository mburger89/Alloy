import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing

// MARK: - Harness

/// The built daemon, started directly (not through a bridge) so the test owns its process and sees its exit status. The
/// environment is the isolated one of `HostFixture`: temp `ALLOY_HOST_HOME`, launchd off, temp agents directory.
final class DaemonHandle: @unchecked Sendable {
    let fixture: HostFixture
    private let process = Process()
    private let exited = DispatchSemaphore(value: 0)
    private let status = Locked<Int32?>(nil)

    /// `sharing` starts another daemon on the same home (a restart: the first one must have exited).
    init(extraEnv: [String: String] = [:], sharing: DaemonHandle? = nil) throws {
        fixture = sharing?.fixture ?? HostFixture()
        fixture.extraEnv = extraEnv
        process.executableURL = hostBinary()
        process.arguments = ["daemon"]
        process.environment = fixture.env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [exited, status] p in
            status.withLock { $0 = p.terminationStatus }
            exited.signal()
        }
        try process.run()
    }

    var home: URL { fixture.home.url }
    var pid: pid_t { process.processIdentifier }

    /// The exit status, waiting up to `seconds`.
    func waitExit(seconds: Int = 10) -> Int32? {
        if status.withLock({ $0 }) == nil, exited.wait(timeout: .now() + .seconds(seconds)) == .timedOut { return nil }
        return status.withLock { $0 }
    }

    /// Stops the daemon (`alloy-host stop`), kills our own child if it is still alive, removes the temp home.
    func shutdown() {
        fixture.shutdown()
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    /// Connects and handshakes, retrying until the daemon listens.
    func connect(id: UUID = UUID(), name: String = "Test Mac", hello: Bool = true, incomingDelay: Duration? = nil,
                 tapWire: Bool = false) async throws -> TestClient {
        var fd: Int32?
        for _ in 0..<200 where fd == nil {
            fd = try UnixSocket.connect(fixture.socketURL)
            if fd == nil { try await Task.sleep(for: .milliseconds(25)) }
        }
        let client = try await TestClient(fd: try #require(fd), id: id, name: name, incomingDelay: incomingDelay, tapWire: tapWire)
        if hello { _ = try await client.hello() }
        return client
    }
}

final class TestClient: @unchecked Sendable {
    let fd: Int32
    let id: UUID
    let name: String
    let mux: Mux
    let rpc: JSONRPCConnection
    let blobs = BlobStore()
    let blobChannel: MuxChannel
    /// The socket's reader: its thread ends before the descriptor is closed (see `close`).
    let reader: FDReader
    private let notes = Locked<[(String, JSONValue?)]>([])

    /// Everything channel 1 received, as text, when the client was made with `tapWire` (for ordering assertions).
    let wire = Locked<String>("")

    init(fd: Int32, id: UUID, name: String, incomingDelay: Duration?, tapWire: Bool = false) async throws {
        self.fd = fd
        self.id = id
        self.name = name
        let hello = Handshake(appVersion: HostPaths.version, role: .client)
        try fdWriteAll(fd, hello.line())
        let reader = FDReader(fd: fd)
        self.reader = reader
        let reply = try #require(reader.readLine().flatMap(HandshakeReply.decode))
        let daemon = try #require(reply.handshake)
        var incoming = reader.stream()
        if let incomingDelay {  // a slow reader: one chunk per delay
            let box = IteratorBox(incoming.makeAsyncIterator())
            incoming = AsyncStream(unfolding: {
                try? await Task.sleep(for: incomingDelay)
                return await box.next()
            })
        }
        mux = Mux(send: { try fdWriteAll(fd, $0) }, incoming: incoming, role: .client,
                  localWindow: hello.window, peerWindow: daemon.window)
        let control = await mux.open(Handshake.controlChannel)
        let wire = wire
        rpc = JSONRPCConnection(channel: tapWire ? WireTap(control, log: wire) : control, requestTimeout: .seconds(120))
        blobChannel = await mux.open(HostRPC.blobChannel)
        await blobs.receive(from: blobChannel)
        await rpc.start()
        let notes = notes
        await rpc.onNotification { method, params in notes.withLock { $0.append((method, params)) } }
    }

    /// Records the bytes a channel delivers, in order, then passes them on.
    private struct WireTap: RPCByteChannel {
        let inner: MuxChannel
        let log: Locked<String>
        init(_ inner: MuxChannel, log: Locked<String>) { self.inner = inner; self.log = log }
        func send(_ data: Data) async throws { try await inner.send(data) }
        func close() async { await inner.close() }
        var incoming: AsyncStream<Data> {
            let source = inner.incoming, log = log
            return AsyncStream { continuation in
                let task = Task {
                    for await chunk in source {
                        log.withLock { $0 += String(decoding: chunk, as: UTF8.self) }
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    private final class IteratorBox: @unchecked Sendable {
        var iterator: AsyncStream<Data>.Iterator
        init(_ iterator: AsyncStream<Data>.Iterator) { self.iterator = iterator }
        func next() async -> Data? { await iterator.next() }
    }

    func close() async {
        await rpc.close()
        await mux.close()
        // The reader's contract (HostSocket.swift): wake its thread (`stop`, and `shutdown` if it is inside `read`), wait for it
        // to leave, only then close. Closing under it left a thread parked for the rest of the run, and a `read` in progress
        // keeps the socket open on Linux, so the daemon never saw this client go.
        reader.stop()
        shutdown(fd, LibC.shutRD)
        await reader.waitUntilEnded()
        libcClose(fd)
    }

    /// `HostRPC.call`: exact integers both ways, every error the host answers with as `HostRPCRemoteError`.
    func call<R: Decodable>(_ method: HostRPC.Method, _ params: some Encodable, as: R.Type = R.self) async throws -> R {
        try await HostRPC.call(method, params, on: rpc, timeout: .seconds(120))
    }

    /// The error a call fails with (host errors seen as JSON-RPC errors), nil when it succeeds.
    func failure(_ method: HostRPC.Method, _ params: some Encodable) async -> JSONRPCError? {
        do { let _: HostRPC.Empty = try await call(method, params); return nil } catch let error as HostRPCRemoteError {
            return JSONRPCError(code: error.code, message: error.message, data: error.data)
        } catch let error as JSONRPCError { return error } catch {
            return JSONRPCError(code: -1, message: "\(error)")
        }
    }

    func hello() async throws -> HostRPC.HelloResult {
        try await call(.hello, HostRPC.HelloParams(clientID: id, clientName: name))
    }

    func attach(_ root: String, takeOver: Bool = true) async throws -> HostRPC.AttachResult {
        try await call(.attach, HostRPC.AttachParams(root: root, takeOver: takeOver))
    }

    func blob(_ data: Data) async throws -> HostRPC.BlobRef { try await blobs.send(data, over: blobChannel) }

    /// The first notification named `method`, waiting up to `seconds`.
    func notification(_ method: String, seconds: Double = 5) async -> JSONValue? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let found = notes.withLock({ $0.first { $0.0 == method } }) { return found.1 }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    /// The first `count` notifications named `method`, in arrival order, waiting up to `seconds` for them.
    func notifications(_ method: String, count: Int, seconds: Double) async -> [JSONValue?] {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let found = notes.withLock { $0.filter { $0.0 == method }.map(\.1) }
            if found.count >= count { return Array(found.prefix(count)) }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return notes.withLock { $0.filter { $0.0 == method }.map(\.1) }
    }

    /// The JSON-RPC error code a call fails with, nil when it succeeds.
    func errorCode(_ method: HostRPC.Method, _ params: some Encodable) async -> Int? { await failure(method, params)?.code }
}

private func sameRead(_ a: EditorFileRead, _ b: EditorFileRead) -> Bool {
    switch (a, b) {
    case (.unreadable, .unreadable), (.binary, .binary): true
    case let (.text(x, sx, tx), .text(y, sy, ty)): x == y && sx == sy && tx == ty
    default: false
    }
}

/// A small project: text, binary, a symlink, an executable, nested folders and a hidden folder.
private func makeTree(_ dir: TempDir) throws {
    let fm = FileManager.default
    for sub in ["sub/deep", ".hidden"] { try fm.createDirectory(at: dir.file(sub), withIntermediateDirectories: true) }
    try Data("hello\nworld\n".utf8).write(to: dir.file("a.txt"))
    try Data([0x00, 0x01, 0x02, 0xFF]).write(to: dir.file("bin.dat"))
    try Data("let x = 1\n".utf8).write(to: dir.file("sub/b.swift"))
    try Data("deep\n".utf8).write(to: dir.file("sub/deep/c.txt"))
    try Data("skip\n".utf8).write(to: dir.file(".hidden/skip.txt"))
    try Data(repeating: 0x61, count: 5000).write(to: dir.file("long.txt"))
    try Data("#!/bin/sh\necho hi\n".utf8).write(to: dir.file("run.sh"))
    chmod(dir.file("run.sh").path, 0o755)
    try fm.createSymbolicLink(at: dir.file("link"), withDestinationURL: dir.file("a.txt"))
}

/// A process's `phys_footprint` and resident size, in bytes.
private func memory(_ pid: pid_t) -> (footprint: UInt64, resident: UInt64)? {
    #if canImport(Darwin)
    var usage = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return rc == 0 ? (usage.ri_phys_footprint, usage.ri_resident_size) : nil
    #else
    // No phys_footprint on Linux: the footprint is the resident set without `LazyFree` (pages the allocator freed with MADV_FREE,
    // which stay in the resident set until the kernel needs them); the resident size is `Rss` itself.
    guard let text = try? String(contentsOfFile: "/proc/\(pid)/smaps_rollup", encoding: .utf8) else { return nil }
    func kilobytes(_ key: String) -> UInt64? {
        text.split(separator: "\n").first { $0.hasPrefix(key + ":") }.flatMap { UInt64($0.split(separator: " ").dropFirst().first ?? "") }
    }
    guard let rss = kilobytes("Rss") else { return nil }
    let lazy = kilobytes("LazyFree") ?? 0
    return (rss > lazy ? (rss - lazy) << 10 : 0, rss << 10)
    #endif
}

private func mode(_ url: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1) & 0o7777 }

// MARK: - Tests

@Suite(.serialized) struct HostServicesTests {
    @Test func everyFSMethodMatchesLocalFileSystem() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        try makeTree(tree)
        // A fifo nobody writes and a socket: reads of either answer at once, the same through the daemon as locally.
        #expect(mkfifo(tree.file("pipe").path, 0o600) == 0)
        let socket = try UnixSocket.listen(tree.file("sock"))
        defer { close(socket) }
        let local = LocalFileSystem()
        let root = tree.url.path
        let client = try await daemon.connect()
        #expect(try await client.attach(root).takenOverFrom == nil)
        typealias R = HostRPC
        func url(_ rel: String) -> URL { tree.file(rel) }

        // readForEditing: text, binary, missing, truncated, a fifo, a socket, a directory.
        for (rel, limit) in [("a.txt", 100_000), ("bin.dat", 100_000), ("nope.txt", 100_000), ("long.txt", 100), ("pipe", 100), ("sock", 100), ("sub", 100)] {
            let reply: R.ReadForEditingResult = try await client.call(.readForEditing, R.ReadForEditingParams(path: url(rel).path, limit: limit))
            let remote = try await reply.editorFileRead(blobs: client.blobs)
            #expect(sameRead(remote, await local.readForEditing(url(rel), limit: limit)), "readForEditing \(rel)")
        }
        // read, with and without a limit; a missing file fails.
        for limit in [nil, 5] as [Int?] {
            let reply: R.ReadResult = try await client.call(.read, R.ReadParams(path: url("a.txt").path, limit: limit))
            #expect(try await client.blobs.claim(reply.data) == (try await local.read(url("a.txt"), limit: limit)))
        }
        // A missing file, a fifo, a socket and a directory fail with the error `LocalFileSystem` throws. The daemon always reads
        // with a limit (no limit is the blob cap plus one byte), so that is the local read it matches. A directory's code is
        // not compared: `FileHandle` builds it from a stale errno, so it differs between processes (4, 512, 513 seen).
        for rel in ["nope", "pipe", "sock", "sub"] {
            for limit in [nil, 5] as [Int?] {
                let remote = try #require(await client.failure(.read, R.ReadParams(path: url(rel).path, limit: limit)), "read \(rel)")
                var expected: NSError?
                do { _ = try await local.read(url(rel), limit: limit ?? FSService.blobCap + 1) } catch { expected = error as NSError }
                let want = try #require(expected, "local read \(rel)")
                #expect(remote.code == RPCErrors.serverError, "read \(rel)")
                let code: JSONValue = rel == "sub" ? (remote.data?["code"] ?? .null) : .number(Double(want.code))
                #expect(remote.data == .object(["domain": .string(want.domain), "code": code]), "read \(rel) \(String(describing: limit)): \(want)")
            }
        }
        // readBytes: a file, a directory (nil), over the limit (nil), missing, a fifo, a socket.
        for (rel, limit) in [("a.txt", 100), ("sub", 100), ("a.txt", 3), ("nope", 100), ("pipe", 100), ("sock", 100)] {
            let reply: R.ReadBytesResult = try await client.call(.readBytes, R.ReadBytesParams(path: url(rel).path, limit: limit))
            let expected = try await local.readBytes(url(rel), limit: limit)
            if let ref = reply.data { #expect([UInt8](try await client.blobs.claim(ref)) == expected, "readBytes \(rel)") } else { #expect(expected == nil, "readBytes \(rel)") }
        }
        // existingFiles, walkFiles
        let names = ["a.txt", "sub/b.swift", "gone.txt", "link", "sub"]
        let existing: R.ExistingFilesResult = try await client.call(
            .existingFiles, R.ExistingFilesParams(relative: .init(inline: names), root: root))
        #expect(try await existing.paths.decode(blobs: client.blobs) == (await local.existingFiles(names, under: tree.url)))
        let walked: R.WalkFilesResult = try await client.call(.walkFiles, R.WalkFilesParams(root: root, skipping: [".hidden"], maxPaths: 100))
        let expectedWalk = await local.walkFiles(under: tree.url, skipping: [".hidden"], maxPaths: 100)
        #expect(try await walked.paths.decode(blobs: client.blobs) == expectedWalk.paths)
        #expect(walked.truncated == expectedWalk.truncated)
        let cut: R.WalkFilesResult = try await client.call(.walkFiles, R.WalkFilesParams(root: root, skipping: [], maxPaths: 2))
        #expect(cut.truncated)
        // stamp, lstamp, kind, isExecutable, realpath, list
        for rel in ["a.txt", "link", "sub", "nope"] {
            let s: R.StampResult = try await client.call(.stamp, R.PathParams(path: url(rel).path))
            #expect(s.stamp == (await local.stamp(url(rel))), "stamp \(rel)")
            let l: R.StampResult = try await client.call(.lstamp, R.PathParams(path: url(rel).path))
            #expect(l.stamp == (await local.lstamp(url(rel))), "lstamp \(rel)")
            let k: R.KindResult = try await client.call(.kind, R.PathParams(path: url(rel).path))
            #expect(k.kind == (await local.kind(url(rel))), "kind \(rel)")
            let x: R.IsExecutableResult = try await client.call(.isExecutable, R.PathParams(path: url(rel).path))
            #expect(x.value == (await local.isExecutable(url(rel))), "isExecutable \(rel)")
            let r: R.RealpathResult = try await client.call(.realpath, R.PathParams(path: url(rel).path))
            #expect(r.path == (await local.realpath(url(rel))).path, "realpath \(rel)")
        }
        let listed: R.ListResult = try await client.call(.list, R.PathParams(path: root))
        #expect(try await listed.entries.decode(blobs: client.blobs) == (try await local.list(tree.url)))
        #expect(await client.errorCode(.list, R.PathParams(path: url("nope").path)) == RPCErrors.serverError)

        // A listing over the inline limit travels as a blob.
        let many = tree.file("many")
        try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
        for i in 0..<(R.Listing<String>.inlineLimit + 50) { FileManager.default.createFile(atPath: many.appendingPathComponent("f\(i)").path, contents: nil) }
        let big: R.ListResult = try await client.call(.list, R.PathParams(path: many.path))
        #expect(big.entries.blob != nil && big.entries.inline == nil)
        #expect(try await big.entries.decode(blobs: client.blobs) == (try await local.list(many)))

        // Writes: seen through LocalFileSystem afterwards.
        let _: R.Empty = try await client.call(.write, R.WriteParams(path: url("w.txt").path, data: try await client.blob(Data("one".utf8)), mode: 0o600))
        #expect(try await local.read(url("w.txt"), limit: nil) == Data("one".utf8))
        #expect(mode(url("w.txt")) == 0o600)
        let _: R.Empty = try await client.call(.append, R.AppendParams(path: url("log/x.log").path, data: try await client.blob(Data("a".utf8)), mode: 0o640))
        let _: R.Empty = try await client.call(.append, R.AppendParams(path: url("log/x.log").path, data: try await client.blob(Data("b".utf8)), mode: 0o640))
        #expect(try await local.read(url("log/x.log"), limit: nil) == Data("ab".utf8))
        let _: R.Empty = try await client.call(.createDirectory, R.PathParams(path: url("n1/n2").path))
        #expect(await local.kind(url("n1/n2")) == .directory)
        let _: R.Empty = try await client.call(.move, R.MoveParams(from: url("w.txt").path, to: url("n1/moved.txt").path))
        let oldKind = await local.kind(url("w.txt")), newKind = await local.kind(url("n1/moved.txt"))
        #expect(oldKind == .missing && newKind == .file)
        let _: R.Empty = try await client.call(.remove, R.PathParams(path: url("n1/moved.txt").path))
        #expect(await local.kind(url("n1/moved.txt")) == .missing)
        await client.close()
    }

    @Test func replaceAtomicallyThroughDaemonKeepsModeAndDetectsMove() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        try makeTree(tree)
        let client = try await daemon.connect()
        _ = try await client.attach(tree.url.path)
        typealias R = HostRPC
        let script = tree.file("run.sh")
        let before = try #require(await LocalFileSystem().stamp(script))

        let ok: R.ReplaceAtomicallyResult = try await client.call(
            .replaceAtomically, R.ReplaceAtomicallyParams(path: script.path, data: try await client.blob(Data("#!/bin/sh\necho new\n".utf8)), unlessMovedFrom: before))
        guard case .wrote(let stamp) = ok.outcome else { Issue.record("expected wrote, got \(ok.outcome)"); return }
        #expect(stamp == (await LocalFileSystem().stamp(script)))
        #expect(mode(script) == 0o755)
        #expect(try String(contentsOf: script, encoding: .utf8) == "#!/bin/sh\necho new\n")

        // Someone else changed it since `stamp`: the write is refused and reports the current stamp.
        try Data("changed elsewhere, longer\n".utf8).write(to: script)
        let moved: R.ReplaceAtomicallyResult = try await client.call(
            .replaceAtomically, R.ReplaceAtomicallyParams(path: script.path, data: try await client.blob(Data("mine\n".utf8)), unlessMovedFrom: stamp))
        guard case .moved(let current) = moved.outcome else { Issue.record("expected moved, got \(moved.outcome)"); return }
        #expect(current == (await LocalFileSystem().stamp(script)))
        #expect(try String(contentsOf: script, encoding: .utf8) == "changed elsewhere, longer\n")
        await client.close()
    }

    @Test func readOfFifoReturnsNilWithoutBlocking() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let fifo = tree.file("pipe")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let client = try await daemon.connect()
        let started = ContinuousClock.now
        let reply: HostRPC.ReadBytesResult = try await client.call(.readBytes, HostRPC.ReadBytesParams(path: fifo.path, limit: 1000))
        #expect(reply.data == nil)
        #expect(started.duration(to: .now) < .seconds(5))
        let kind: HostRPC.KindResult = try await client.call(.kind, HostRPC.PathParams(path: fifo.path))
        #expect(kind.kind == .other)
        await client.close()
    }

    @Test func gitThroughDaemon() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        try Data("x\n".utf8).write(to: tree.file("a.txt"))
        let client = try await daemon.connect()
        typealias R = HostRPC
        func git(_ args: [String], readOnly: Bool) async throws -> HostRun {
            let reply: R.GitResult = try await client.call(
                .git, R.GitParams(args: .init(inline: args), root: tree.url.path, readOnly: readOnly, terminateAfter: 20, killAfter: 25))
            return try await reply.hostRun(blobs: client.blobs)
        }
        let initRun = try await git(["init", "-q"], readOnly: false)
        #expect(initRun.status == 0)
        let status = try await git(["status", "--porcelain"], readOnly: true)
        #expect(status.status == 0)
        #expect(String(decoding: status.stdout, as: UTF8.self) == "?? a.txt\n")
        let bad = try await git(["definitely-not-a-command"], readOnly: true)
        #expect(bad.status != 0)
        #expect(!bad.stderr.isEmpty)
        // The same run through proc.run, with stdin.
        let cat: R.RunResult = try await client.call(.run, R.RunParams(
            executable: "/bin/cat", args: .init(inline: []), cwd: tree.url.path, stdin: try await client.blob(Data("piped".utf8)),
            terminateAfter: 10, killAfter: 12))
        let run = try await cat.hostRun(blobs: client.blobs)
        #expect(run.status == 0 && run.stdout == Data("piped".utf8) && run.stderr.isEmpty)
        // locate and loginPATH answer (the values depend on the machine).
        let located: R.LocateResult = try await client.call(.locate, R.LocateParams(name: "git"))
        #expect(located.path != nil)
        #if os(Linux)
        #expect(located.path == "/usr/bin/git")
        #endif
        let _: R.LoginPATHResult = try await client.call(.loginPATH, R.Empty())
        await client.close()
    }

    @Test func daemonChildrenGetDefaultSigterm() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect()
        let started = ContinuousClock.now
        let reply: HostRPC.RunResult = try await client.call(.run, HostRPC.RunParams(
            executable: "/bin/sleep", args: .init(inline: ["30"]), cwd: "/", terminateAfter: 0.5, killAfter: 20))
        let run = try await reply.hostRun(blobs: client.blobs)
        #expect(run.timedOut)
        // SIGTERM ended it (a child that ignored it would have run until the 20 s kill).
        #expect(started.duration(to: .now) < .seconds(10))
        await client.close()
    }

    @Test func helloReportsHomeStoreAndVersion() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect(hello: false)
        let hello = try await client.hello()
        #expect(hello.home == daemon.home.path)
        #expect(hello.storeRoot == daemon.home.appendingPathComponent("projects").path)
        #expect(hello.version == (try HostPaths.contentVersion(ofBinaryAt: hostBinary())))
        #expect(hello.release == HostBuild.release)
        #expect(hello.os == expectedHostOS)
        #expect(hello.arch == expectedHostArch)
        #if os(Linux)
        #expect(hello.agentsAvailable == true)  // agents use the server user's own logins
        #else
        #expect(hello.agentsAvailable == false)  // not started by launchd
        #endif
        await client.close()
    }

    @Test func helloReleaseHonoursOverride() async throws {
        let daemon = try DaemonHandle(extraEnv: ["ALLOY_HOST_RELEASE": "0.1.0"])
        defer { daemon.shutdown() }
        let client = try await daemon.connect(hello: false)
        #expect(try await client.hello().release == "0.1.0")
        await client.close()
    }

    @Test func secondClientAttachTakesOverAndNotifiesFirst() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let first = try await daemon.connect(name: "Alpha")
        let second = try await daemon.connect(name: "Beta")
        #expect(try await first.attach(tree.url.path).takenOverFrom == nil)
        // The same client attaching again is not a takeover.
        #expect(try await first.attach(tree.url.path).takenOverFrom == nil)
        #expect(try await second.attach(tree.url.path + "/").takenOverFrom == "Alpha")  // a trailing slash is the same root
        let note = try #require(await first.notification("project.takenOver"))
        let taken = try JSONDecoder().decode(HostRPC.TakenOver.self, from: try JSONEncoder().encode(note))
        #expect(taken.by == "Beta")
        #expect(taken.root == tree.url.path)
        #expect(await second.notification("project.takenOver", seconds: 0.3) == nil)
        // And back again.
        #expect(try await first.attach(tree.url.path).takenOverFrom == "Beta")
        await first.close()
        await second.close()
    }

    @Test func attachNeedsHello() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect(hello: false)
        do { _ = try await client.attach("/tmp"); Issue.record("attach without hello succeeded") } catch let error as HostRPCRemoteError {
            #expect(error.code == -32602)
        }
        await client.close()
    }

    @Test func writeFromTakenOverClientIsRefused() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        try makeTree(tree)
        let stale = try await daemon.connect(name: "Alpha")
        let owner = try await daemon.connect(name: "Beta")
        typealias R = HostRPC
        _ = try await stale.attach(tree.url.path)
        _ = try await owner.attach(tree.url.path)
        let target = tree.file("a.txt")
        let takenOver = HostRPCError.takenOver.code

        func writes(_ client: TestClient) async throws -> [Int?] {
            var codes: [Int?] = []
            codes.append(await client.errorCode(.write, R.WriteParams(path: target.path, data: try await client.blob(Data("w".utf8)))))
            codes.append(await client.errorCode(.append, R.AppendParams(path: target.path, data: try await client.blob(Data("w".utf8)), mode: 0o600)))
            codes.append(await client.errorCode(.createDirectory, R.PathParams(path: tree.file("newdir").path)))
            codes.append(await client.errorCode(.move, R.MoveParams(from: tree.file("sub/b.swift").path, to: tree.file("sub/b2.swift").path)))
            codes.append(await client.errorCode(.remove, R.PathParams(path: tree.file("sub/deep/c.txt").path)))
            let replace: R.ReplaceAtomicallyResult? = try? await client.call(
                .replaceAtomically, R.ReplaceAtomicallyParams(path: target.path, data: try await client.blob(Data("w".utf8))))
            codes.append(replace == nil ? takenOver : nil)
            return codes
        }
        #expect(try await writes(stale) == Array(repeating: takenOver, count: 6))
        #expect(try String(contentsOf: target, encoding: .utf8) == "hello\nworld\n", "nothing the stale client sent reached the disk")
        #expect(FileManager.default.fileExists(atPath: tree.file("sub/b.swift").path))
        #expect(!FileManager.default.fileExists(atPath: tree.file("newdir").path))
        // A move out of the guarded root is refused as well, whichever end is guarded.
        #expect(await stale.errorCode(.move, R.MoveParams(from: tree.file("sub/b.swift").path, to: "/tmp/elsewhere")) != nil)
        // The owner writes; reads were never guarded.
        #expect(try await writes(owner) == Array(repeating: nil, count: 6))
        let read: R.ReadResult = try await stale.call(.read, R.ReadParams(path: tree.file("sub/b2.swift").path))
        _ = try await stale.blobs.claim(read.data)

        // Paths under no attached root, including ones that only look inside it, are refused with notAttached.
        let outside = TempDir("hsvc-out")
        let notAttached = HostRPCError.notAttached.code
        #expect(await owner.errorCode(.createDirectory, R.PathParams(path: outside.file("x").path)) == notAttached)
        #expect(await owner.errorCode(.createDirectory, R.PathParams(path: tree.url.path + "/../" + outside.url.lastPathComponent + "/y")) == notAttached)
        #expect(await owner.errorCode(.createDirectory, R.PathParams(path: tree.url.path + "-sibling/z")) == notAttached)
        #expect(await owner.errorCode(.createDirectory, R.PathParams(path: "relative/path")) == notAttached)
        #expect(await owner.errorCode(.createDirectory, R.PathParams(path: tree.url.path + "/sub/../ok")) == nil)
        await stale.close()
        await owner.close()
    }

    @Test func idleMarkerReturnsAfterRequests() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let marker = daemon.fixture.versionDir.appendingPathComponent("idle")
        let client = try await daemon.connect()
        #expect(!FileManager.default.fileExists(atPath: marker.path), "a connected client ends idle")
        let run: HostRPC.RunResult = try await client.call(.run, HostRPC.RunParams(
            executable: "/bin/sleep", args: .init(inline: ["0.3"]), cwd: "/", terminateAfter: 10, killAfter: 12))
        _ = try await run.hostRun(blobs: client.blobs)
        for _ in 0..<20 { let _: HostRPC.KindResult = try await client.call(.kind, HostRPC.PathParams(path: "/")) }
        await client.close()
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(FileManager.default.fileExists(atPath: marker.path), "idle again once the client left and no request is in flight")
    }

    /// Installs `<home>/<version>/alloy-host` so an upgrade to `version` is allowed.
    private func install(_ version: String, in home: URL) throws {
        let dir = home.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let binary = dir.appendingPathComponent("alloy-host")
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        chmod(binary.path, 0o755)
    }

    @Test func upgradeWhenIdleSwitchesCurrentAndExits() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect()
        try install("v2", in: daemon.home)
        let same: HostRPC.UpgradeResult = try await client.call(.upgrade, HostRPC.UpgradeParams(version: try HostPaths.contentVersion(ofBinaryAt: hostBinary())))
        #expect(same.state == "same")
        #expect(HostFixture.alive(daemon.pid))
        let reply: HostRPC.UpgradeResult = try await client.call(.upgrade, HostRPC.UpgradeParams(version: "v2"))
        #expect(reply.state == "now", "the answer arrives before the daemon exits")
        #expect(HostPaths.current(home: daemon.home) == "v2")
        #expect(daemon.waitExit() == LaunchAgent.restartExitCode)
        #expect(!FileManager.default.fileExists(atPath: try daemon.fixture.socketURL.path))
        await client.close()
    }

    @Test func upgradeWhenBusyDefers() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect()
        try install("v2", in: daemon.home)
        let busy = Task {
            let reply: HostRPC.RunResult = try await client.call(.run, HostRPC.RunParams(
                executable: "/bin/sleep", args: .init(inline: ["1.5"]), cwd: "/", terminateAfter: 10, killAfter: 12))
            return try await reply.hostRun(blobs: client.blobs)
        }
        try await Task.sleep(for: .milliseconds(500))  // the run is in flight
        let reply: HostRPC.UpgradeResult = try await client.call(.upgrade, HostRPC.UpgradeParams(version: "v2"))
        #expect(reply.state == "deferred")
        #expect(HostPaths.current(home: daemon.home) == nil, "nothing switches while work runs")
        #expect(HostFixture.alive(daemon.pid))
        // The run itself finishes normally, then the switch happens.
        #expect(try await busy.value.status == 0)
        #expect(daemon.waitExit() == LaunchAgent.restartExitCode)
        #expect(HostPaths.current(home: daemon.home) == "v2")
        await client.close()
    }

    @Test func upgradeToMissingVersionRefused() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect()
        try FileManager.default.createDirectory(at: daemon.home.appendingPathComponent("nobinary"), withIntermediateDirectories: true)
        for version in ["missing", "nobinary", "../escape", "", ".", "a/b"] {
            #expect(await client.errorCode(.upgrade, HostRPC.UpgradeParams(version: version)) == -32602, "\(version)")
        }
        #expect(HostPaths.current(home: daemon.home) == nil)
        #expect(HostFixture.alive(daemon.pid))
        await client.close()
    }

    @Test func slowReaderDoesNotStallOtherConnections() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        try Data(repeating: 0x42, count: 24 << 20).write(to: tree.file("big.bin"))
        let slow = try await daemon.connect(name: "Slow", incomingDelay: .milliseconds(200))
        let other = try await daemon.connect(name: "Other")
        // The slow client asks for several 24 MB files and then barely reads them.
        let reads = (0..<4).map { _ in
            Task { () -> Int? in
                do {
                    let reply: HostRPC.ReadResult = try await slow.call(.read, HostRPC.ReadParams(path: tree.file("big.bin").path))
                    return try? await slow.blobs.claim(reply.data).count
                } catch { return nil }
            }
        }
        try await Task.sleep(for: .milliseconds(500))
        let started = ContinuousClock.now
        for _ in 0..<50 {
            let kind: HostRPC.KindResult = try await other.call(.kind, HostRPC.PathParams(path: tree.url.path))
            #expect(kind.kind == .directory)
        }
        let small: HostRPC.ReadResult = try await other.call(.read, HostRPC.ReadParams(path: tree.file("big.bin").path, limit: 1000))
        #expect(try await other.blobs.claim(small.data).count == 1000)
        #expect(started.duration(to: .now) < .seconds(5), "other connections are served while one reader crawls")
        #expect(HostFixture.alive(daemon.pid))
        for read in reads { read.cancel() }
        await slow.close()  // the daemon tears the stalled connection down
        await other.close()
        #expect(HostFixture.alive(daemon.pid))
    }


    /// What macOS's allocator keeps on top of the live bytes: freed blocks stay in the footprint as dirty, empty regions
    /// (`malloc_zone_pressure_relief` frees nothing on macOS 27), so the footprint is the allocator's high-water mark, not what
    /// is live. Measured: peak footprint 53 MB with a peak live heap of 45 MB. It does not grow with the work (the growth check
    /// below is the boundedness proof), so it is an allowance for the sanity ceiling only.
    private static let allocatorHighWaterAllowance: UInt64 = 64 << 20

    /// A closed client leaves no reader thread behind: its stream was started, and the thread ends only on `stop` (or EOF while
    /// it is reading). Ten parked threads per test class added up to dozens in a full run.
    @Test func aClosedTestClientEndsItsReaderThread() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        for _ in 0 ..< 5 {
            let client = try await daemon.connect()
            _ = try await client.hello()
            await client.close()
            // Not a task group: it would wait for a reader that never ends, and the test would hang instead of failing.
            let ended = FlagBox()
            Task.detached { await client.reader.waitUntilEnded(); ended.set() }
            #expect(await eventually(5) { ended.isSet }, "the client's reader thread is still running after close")
        }
    }

    @Test func pipelinedReadsAreBounded() async throws {
        let probe = TempDir("hsvc-probe")
        let probeFile = probe.file("peak")
        var env = [MemoryProbe.environmentKey: probeFile.path]
        #if !canImport(Darwin)
        // Linux's probe reads the resident set, not the bytes in use, and mimalloc (the static SDK's allocator) keeps a freed
        // 32 MB buffer resident for 10 ms (its default purge delay) before it hands the pages back. Measured on the VM, the
        // probe's peak above the idle footprint is 97-109 MB with the default (4 runs) and 75-81 MB with
        // `MIMALLOC_PURGE_DELAY=0` (8 runs; freed pages go back at once), against the same 96 MB bound as macOS, which counts
        // bytes in use. So the daemon here frees eagerly, which makes the probe read what is live.
        env["MIMALLOC_PURGE_DELAY"] = "0"
        #endif
        let daemon = try DaemonHandle(extraEnv: env)
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        try Data(repeating: 0x42, count: 32 << 20).write(to: tree.file("big.bin"))
        let pid = daemon.pid
        var client = try await daemon.connect()
        // The daemon's own memory before any burst (`phys_footprint`, what the system charges it).
        let baseline = try #require(memory(pid)).footprint

        /// `count` reads of 32 MB on one connection, replies never claimed (unbounded, 100 of them would be 3.2 GB in the
        /// daemon); the peak footprint and RSS over 4 s.
        func burst(_ count: Int, on client: TestClient) async throws -> (footprint: UInt64, resident: UInt64) {
            let sampler = Task.detached { () -> (footprint: UInt64, resident: UInt64) in
                var peak: (footprint: UInt64, resident: UInt64) = (0, 0)
                while !Task.isCancelled {
                    if let now = memory(pid) { peak = (max(peak.footprint, now.footprint), max(peak.resident, now.resident)) }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return peak
            }
            let reads = (0..<count).map { _ in
                Task {
                    do { let _: HostRPC.ReadResult = try await client.call(.read, HostRPC.ReadParams(path: tree.file("big.bin").path)) } catch {}
                }
            }
            try await Task.sleep(for: .seconds(4))
            sampler.cancel()
            let peak = await sampler.value
            for read in reads { read.cancel() }
            return peak
        }
        let small = try await burst(100, on: client)
        // The second burst on a fresh connection (the first one's replies were never read, so its blob channel is full).
        await client.close()
        client = try await daemon.connect()
        let large = try await burst(300, on: client)
        await client.close()
        var live = UInt64(try String(contentsOf: probeFile, encoding: .utf8)) ?? .max
        #if !canImport(Darwin)
        // The Linux probe reports the daemon's whole footprint; what it held idle (read just before the bursts) is not the work.
        live = live > baseline ? live - baseline : 0
        #endif

        let budget: UInt64 = 64 << 20, writer: UInt64 = 16 << 20
        let growth = large.footprint > small.footprint ? large.footprint - small.footprint : 0
        let ceiling = budget + writer + baseline + Self.allocatorHighWaterAllowance
        let liveBound = budget + writer + (16 << 20)
        print("pipelined reads: baseline footprint \(baseline >> 20) MB; 100 reads peak footprint \(small.footprint >> 20) MB rss \(small.resident >> 20) MB; 300 reads peak footprint \(large.footprint >> 20) MB rss \(large.resident >> 20) MB; growth \(growth >> 20) MB (bound 16 MB); ceiling \(ceiling >> 20) MB; peak live heap \(live >> 20) MB (bound \(liveBound >> 20) MB)")
        // Bounded: three times the work costs no more memory.
        #expect(growth <= 16 << 20, "footprint grew \(growth >> 20) MB from 100 to 300 reads")
        #expect(max(small.footprint, large.footprint) <= ceiling, "peak footprint \(max(small.footprint, large.footprint) >> 20) MB, ceiling \(ceiling >> 20) MB")
        // The live heap: the budget, one writer queue, and the pieces in flight.
        #expect(live <= liveBound, "peak live heap \(live >> 20) MB, bound \(liveBound >> 20) MB")
    }

    /// The idle daemon owns no thread of its own: connections are accepted from a dispatch source, and the blocking work
    /// pools retire their threads. What is left is libdispatch's main-thread parking thread and one parked workqueue thread.
    /// (The kernel reaps the other workqueue threads a busy session spawned lazily, within about 20 s, so this waits.)
    @Test func idleDaemonKeepsNoThreadsOfItsOwn() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let marker = daemon.fixture.versionDir.appendingPathComponent("idle")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(for: .milliseconds(25)) }
        let fresh = HostDaemonTests.threadCount(daemon.pid)
        #expect(fresh <= 2, "a fresh idle daemon has the dispatch parking thread and one workqueue thread, no accept thread (\(fresh))")

        let tree = TempDir("hsvc")
        try makeTree(tree)
        let client = try await daemon.connect()
        let _: HostRPC.AttachResult = try await client.call(.attach, HostRPC.AttachParams(root: tree.url.path))
        let watch: HostRPC.WatchStartResult = try await client.call(.watch, HostRPC.WatchStartParams(root: tree.url.path))
        let _: HostRPC.LoginPATHResult = try await client.call(.loginPATH, HostRPC.Empty())
        let run: HostRPC.RunResult = try await client.call(.run, HostRPC.RunParams(
            executable: "/bin/echo", args: .init(inline: ["hi"]), cwd: "/", terminateAfter: 10, killAfter: 12))
        _ = try await run.hostRun(blobs: client.blobs)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<24 { group.addTask { let _: HostRPC.ListResult = try await client.call(.list, HostRPC.PathParams(path: tree.url.path)) } }
            try await group.waitForAll()
        }
        let busy = HostDaemonTests.threadCount(daemon.pid)
        let _: HostRPC.Empty = try await client.call(.watchStop, HostRPC.WatchStopParams(watchID: watch.watchID))
        await client.close()
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(for: .milliseconds(50)) }
        var idle = HostDaemonTests.threadCount(daemon.pid)
        for _ in 0..<60 where idle > 2 {
            try await Task.sleep(for: .seconds(1))
            idle = HostDaemonTests.threadCount(daemon.pid)
        }
        print("alloy-host threads: fresh \(fresh), busy \(busy), idle after the session \(idle)")
        #expect(idle <= 2, "idle after a session: \(idle) threads")
    }

    @Test func idleAfterBurstUnder15MB() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        try makeTree(tree)
        let client = try await daemon.connect()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask {
                    switch i % 3 {
                    case 0: let _: HostRPC.KindResult = try await client.call(.kind, HostRPC.PathParams(path: tree.url.path))
                    case 1: let _: HostRPC.ListResult = try await client.call(.list, HostRPC.PathParams(path: tree.url.path))
                    default:
                        let r: HostRPC.ReadResult = try await client.call(.read, HostRPC.ReadParams(path: tree.file("long.txt").path))
                        _ = try await client.blobs.claim(r.data)
                    }
                }
            }
            try await group.waitForAll()
        }
        await client.close()
        let marker = daemon.fixture.versionDir.appendingPathComponent("idle")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .seconds(4))  // the workers retire after 2 s without work
        #if os(Linux)
        // The limit counts the daemon's own data; rss, file and private are only shown.
        let memory = try ProcRollup.read(pid: daemon.pid)
        print("alloy-host after a burst: \(memory.summary)")
        #expect(memory.anonymousKB < 15 * 1024, "after a burst: \(memory.summary)")
        #else
        let (rssKB, _) = try HostDaemonTests.usage(daemon.pid)
        print("alloy-host after a burst: rss \(rssKB) KB")
        #expect(rssKB < 15 * 1024)
        #endif
    }

    @Test func attachWaitsForInFlightWriteAndLaterWritesAreRefused() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let fifo = tree.file("pipe")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let first = try await daemon.connect(name: "Alpha")
        let second = try await daemon.connect(name: "Beta")
        _ = try await first.attach(tree.url.path)
        // A's write to a fifo blocks in its syscall until somebody reads: it holds its lease.
        let write = Task { try await first.call(.write, HostRPC.WriteParams(path: fifo.path, data: try await first.blob(Data("x".utf8))), as: HostRPC.Empty.self) }
        try await Task.sleep(for: .milliseconds(500))
        let attached = Locked(false)
        let takeover = Task { () -> String? in
            let result = try await second.attach(tree.url.path).takenOverFrom
            attached.withLock { $0 = true }
            return result
        }
        try await Task.sleep(for: .milliseconds(700))
        #expect(!attached.withLock { $0 }, "attach waits for the write that is already running")
        // Let the write finish: a reader opens the fifo.
        let reader = Task.detached { () -> Int in
            let fd = open(fifo.path, O_RDONLY)
            var byte: UInt8 = 0
            let n = read(fd, &byte, 1)
            close(fd)
            return n
        }
        _ = try await write.value
        #expect(try await takeover.value == "Alpha")
        #expect(await reader.value == 1)
        #expect(attached.withLock { $0 })
        // Afterwards the previous owner cannot write.
        #expect(await first.errorCode(.write, HostRPC.WriteParams(path: tree.file("late.txt").path, data: try await first.blob(Data("x".utf8)))) == HostRPCError.takenOver.code)
        #expect(!FileManager.default.fileExists(atPath: tree.file("late.txt").path))
        await first.close()
        await second.close()
    }

    @Test func reattachWithoutTakeOverReportsCurrentOwner() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let owner = try await daemon.connect(name: "Alpha")
        let other = try await daemon.connect(name: "Beta")
        _ = try await owner.attach(tree.url.path)
        let refused = try #require(await other.failure(.attach, HostRPC.AttachParams(root: tree.url.path, takeOver: false)))
        #expect(refused.code == HostRPCError.takenOver.code)
        #expect(refused.data?["by"]?.stringValue == "Alpha")
        // Nothing changed: Alpha still writes, Beta still cannot, and Alpha was not notified.
        #expect(await owner.errorCode(.createDirectory, HostRPC.PathParams(path: tree.file("d").path)) == nil)
        #expect(await other.errorCode(.createDirectory, HostRPC.PathParams(path: tree.file("e").path)) == HostRPCError.takenOver.code)
        #expect(await owner.notification("project.takenOver", seconds: 0.3) == nil)
        // The owner's own reattach (a reconnect) is not a takeover and does not fail.
        #expect(try await owner.attach(tree.url.path, takeOver: false).takenOverFrom == nil)
        // The user's "Reopen here".
        #expect(try await other.attach(tree.url.path, takeOver: true).takenOverFrom == "Alpha")
        await owner.close()
        await other.close()
    }

    @Test func ownershipSurvivesDisconnect() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let id = UUID()
        let sleeper = try await daemon.connect(id: id, name: "Alpha")
        _ = try await sleeper.attach(tree.url.path)
        await sleeper.close()
        let other = try await daemon.connect(name: "Beta")
        #expect(try await other.attach(tree.url.path).takenOverFrom == "Alpha", "the record outlives the connection")
        // The sleeper wakes up as the same client and finds out.
        let back = try await daemon.connect(id: id, name: "Alpha")
        let refused = await back.failure(.attach, HostRPC.AttachParams(root: tree.url.path, takeOver: false))
        #expect(refused?.data?["by"]?.stringValue == "Beta")
        await back.close()
        await other.close()
    }

    @Test func nestedRootAttachTakesOverTheOverlappingRoot() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        try makeTree(tree)
        let outer = try await daemon.connect(name: "Alpha")
        let inner = try await daemon.connect(name: "Beta")
        _ = try await outer.attach(tree.url.path)
        #expect(try await inner.attach(tree.file("sub").path).takenOverFrom == "Alpha")
        let note = try #require(await outer.notification("project.takenOver"))
        #expect(note["by"]?.stringValue == "Beta")
        #expect(await outer.errorCode(.createDirectory, HostRPC.PathParams(path: tree.file("sub/x").path)) != nil)
        #expect(await inner.errorCode(.createDirectory, HostRPC.PathParams(path: tree.file("sub/x").path)) == nil)
        await outer.close()
        await inner.close()
    }

    /// A project opened through a symbolic link and through its target is one project: one owner (the second attach takes it
    /// over), one store (named for the real path, which `attach` returns), and the first client hears of the takeover under
    /// the root as it spelled it.
    @Test func aRootThroughASymlinkHasOneOwnerAndOneStore() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        try FileManager.default.createDirectory(at: tree.file("real"), withIntermediateDirectories: true)
        // Both spellings on a path without other links in it (the temp folder's own path has one on macOS).
        let real = URL(fileURLWithPath: Projects.resolve(tree.file("real").path))
        let link = real.deletingLastPathComponent().appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let viaLink = try await daemon.connect(name: "Alpha")
        let viaReal = try await daemon.connect(name: "Beta")
        let hello = try await viaLink.hello()
        let first = try await viaLink.attach(link.path)
        #expect(first.root == real.path && first.takenOverFrom == nil)
        #expect(await viaLink.errorCode(.createDirectory, HostRPC.PathParams(path: link.appendingPathComponent("a").path)) == nil)
        // The same project through its target: a takeover, not a second owner.
        let second = try await viaReal.attach(real.path)
        #expect(second.takenOverFrom == "Alpha" && second.root == real.path)
        let note = try #require(await viaLink.notification("project.takenOver"))
        #expect(note["root"]?.stringValue == link.path, "named as the first client spelled it")
        #expect(note["by"]?.stringValue == "Beta")
        #expect(await viaLink.errorCode(.createDirectory, HostRPC.PathParams(path: link.appendingPathComponent("b").path)) == HostRPCError.takenOver.code)
        #expect(await viaReal.errorCode(.createDirectory, HostRPC.PathParams(path: real.appendingPathComponent("c").path)) == nil)
        // One store: the real path's. The link's lexical key names no store.
        let storeRoot = URL(fileURLWithPath: hello.storeRoot)
        let store = storeRoot.appendingPathComponent(ProjectStoreKey.of(root: real.path))
        #expect(await viaReal.errorCode(.createDirectory, HostRPC.PathParams(path: store.appendingPathComponent("x").path)) == nil)
        let linkStore = storeRoot.appendingPathComponent(ProjectStoreKey.of(root: link.path))
        #expect(await viaReal.errorCode(.createDirectory, HostRPC.PathParams(path: linkStore.appendingPathComponent("x").path)) == HostRPCError.notAttached.code)
        // A writing process in the project, through either spelling, is the owner's alone.
        #expect(await viaLink.errorCode(.git, HostRPC.GitParams(args: .init(inline: ["init", "-q"]), root: link.path, stdin: nil, readOnly: false,
                                                                  terminateAfter: 5, killAfter: 6)) == HostRPCError.takenOver.code)
        // Taking it back through the link: the real-path client is told, under its own spelling.
        _ = try await viaLink.attach(link.path)
        let back = try #require(await viaReal.notification("project.takenOver"))
        #expect(back["root"]?.stringValue == real.path)
        try? FileManager.default.removeItem(at: store)
        await viaLink.close()
        await viaReal.close()
    }

    @Test func storePathBelongsToTheOwnerOfItsRoot() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let owner = try await daemon.connect(name: "Alpha")
        let other = try await daemon.connect(name: "Beta")
        let hello = try await owner.hello()
        _ = try await owner.attach(tree.url.path)
        // The store is named for the root's real path (the temp folder's own path has a symlink in it on macOS).
        let store = URL(fileURLWithPath: hello.storeRoot).appendingPathComponent(Projects.storeKey(Projects.resolve(tree.url.path)))
        #expect(await owner.errorCode(.createDirectory, HostRPC.PathParams(path: store.appendingPathComponent("sessions").path)) == nil)
        #expect(FileManager.default.fileExists(atPath: store.appendingPathComponent("sessions").path))
        #expect(await other.errorCode(.createDirectory, HostRPC.PathParams(path: store.appendingPathComponent("x").path)) == HostRPCError.takenOver.code)
        let stranger = URL(fileURLWithPath: hello.storeRoot).appendingPathComponent("0123456789abcdef/x")
        #expect(await owner.errorCode(.createDirectory, HostRPC.PathParams(path: stranger.path)) == HostRPCError.notAttached.code)
        #expect(await owner.errorCode(.createDirectory, HostRPC.PathParams(path: hello.storeRoot)) == HostRPCError.notAttached.code)
        // After a takeover the store follows the root.
        _ = try await other.attach(tree.url.path)
        #expect(await other.errorCode(.createDirectory, HostRPC.PathParams(path: store.appendingPathComponent("x").path)) == nil)
        #expect(await owner.errorCode(.createDirectory, HostRPC.PathParams(path: store.appendingPathComponent("y").path)) != nil)
        try? FileManager.default.removeItem(at: store.deletingLastPathComponent())
        await owner.close()
        await other.close()
    }

    @Test func movesBetweenRootsOfDifferentClientsAreRefused() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let one = TempDir("hsvc"), two = TempDir("hsvc")
        try Data("x".utf8).write(to: one.file("f"))
        try Data("y".utf8).write(to: two.file("g"))
        let a = try await daemon.connect(name: "Alpha")
        let b = try await daemon.connect(name: "Beta")
        _ = try await a.attach(one.url.path)
        _ = try await b.attach(two.url.path)
        let takenOver = HostRPCError.takenOver.code
        #expect(await a.errorCode(.move, HostRPC.MoveParams(from: one.file("f").path, to: two.file("f").path)) == takenOver)
        #expect(await b.errorCode(.move, HostRPC.MoveParams(from: two.file("g").path, to: one.file("g").path)) == takenOver)
        #expect(FileManager.default.fileExists(atPath: one.file("f").path) && FileManager.default.fileExists(atPath: two.file("g").path))
        await a.close()
        await b.close()
    }

    @Test func processesInAnotherClientsRootAreRefused() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let owner = try await daemon.connect(name: "Alpha")
        let other = try await daemon.connect(name: "Beta")
        _ = try await owner.attach(tree.url.path)
        let run = HostRPC.RunParams(executable: "/usr/bin/true", args: .init(inline: []), cwd: tree.url.path, terminateAfter: 5, killAfter: 6)
        #expect(await other.errorCode(.run, run) == HostRPCError.takenOver.code)
        let _: HostRPC.RunResult = try await owner.call(.run, run)
        let writeGit = HostRPC.GitParams(args: .init(inline: ["--version"]), root: tree.url.path, readOnly: false, terminateAfter: 5, killAfter: 6)
        #expect(await other.errorCode(.git, writeGit) == HostRPCError.takenOver.code)
        let readGit = HostRPC.GitParams(args: .init(inline: ["--version"]), root: tree.url.path, readOnly: true, terminateAfter: 5, killAfter: 6)
        let reply: HostRPC.GitResult = try await other.call(.git, readGit)
        #expect(try await reply.hostRun(blobs: other.blobs).status == 0)
        await owner.close()
        await other.close()
    }

    @Test func writeBeforeHelloSaysHelloFirst() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect(hello: false)
        let error = try #require(await client.failure(.createDirectory, HostRPC.PathParams(path: "/tmp/never-created-by-alloy-test")))
        #expect(error.code == HostRPCError.notAttached.code)
        #expect(error.message.contains("hello first"))
        await client.close()
    }

    /// Direct children of `pid` whose command line contains `needle`.
    private func children(of pid: pid_t, matching needle: String) throws -> [pid_t] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-A", "-o", "pid=,ppid=,command="]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return text.split(separator: "\n").compactMap { line -> pid_t? in
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, pid_t(parts[1]) == pid, parts[2].contains(needle) else { return nil }
            return pid_t(parts[0])
        }
    }

    private func waitFor(_ seconds: Double, _ condition: () throws -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try condition()
    }

    @Test func droppedClientRunIsKilled() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect()
        let run = Task { let _: HostRPC.RunResult = try await client.call(.run, HostRPC.RunParams(
            executable: "/bin/sleep", args: .init(inline: ["31"]), cwd: "/", terminateAfter: 60, killAfter: 90)) }
        #expect(try await waitFor(5) { !(try children(of: daemon.pid, matching: "sleep 31")).isEmpty }, "the child started")
        run.cancel()
        await client.close()  // the client drops
        #expect(try await waitFor(5) { try children(of: daemon.pid, matching: "sleep 31").isEmpty }, "the child was killed")
    }

    @Test func cancelRequestKillsRun() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect()
        let run = Task { let _: HostRPC.RunResult = try await client.call(.run, HostRPC.RunParams(
            executable: "/bin/sleep", args: .init(inline: ["32"]), cwd: "/", terminateAfter: 60, killAfter: 90)) }
        #expect(try await waitFor(5) { !(try children(of: daemon.pid, matching: "sleep 32")).isEmpty })
        run.cancel()  // sends $/cancelRequest; the connection stays up
        #expect(try await waitFor(5) { try children(of: daemon.pid, matching: "sleep 32").isEmpty })
        #expect(try await client.call(.ping, HostRPC.Empty(), as: String.self) == "pong")
        await client.close()
    }

    @Test func notificationsArriveInOrderUnderLoad() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let a = try await daemon.connect(name: "Alpha")
        let b = try await daemon.connect(name: "Beta")
        let count = 40
        for i in 0..<count {
            _ = try await a.attach(tree.url.path)
            _ = try await b.call(.hello, HostRPC.HelloParams(clientID: b.id, clientName: "round-\(i)"), as: HostRPC.HelloResult.self)
            _ = try await b.attach(tree.url.path)  // A is told "round-i" took it
        }
        #expect(await a.notifications("project.takenOver", count: count, seconds: 10).count == count)
        let names = await a.notifications("project.takenOver", count: count, seconds: 1).compactMap { $0?["by"]?.stringValue }
        #expect(names == (0..<count).map { "round-\($0)" })
        await a.close()
        await b.close()
    }


    @Test func droppedClientMidRequestStillReturnsToIdle() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        try install("v2", in: daemon.home)
        let marker = daemon.fixture.versionDir.appendingPathComponent("idle")
        let client = try await daemon.connect()
        let run = Task { let _: HostRPC.RunResult = try await client.call(.run, HostRPC.RunParams(
            executable: "/bin/sleep", args: .init(inline: ["33"]), cwd: "/", terminateAfter: 60, killAfter: 90)) }
        #expect(try await waitFor(5) { !(try children(of: daemon.pid, matching: "sleep 33")).isEmpty }, "the request is in flight")
        // The client vanishes mid-request: the handler ends after its connection is gone, and its work must still be counted out.
        await client.close()
        run.cancel()
        #expect(try await waitFor(10) { FileManager.default.fileExists(atPath: marker.path) }, "idle again, with nobody left and no work")
        // So an upgrade is not deferred forever.
        let other = try await daemon.connect()
        let reply: HostRPC.UpgradeResult = try await other.call(.upgrade, HostRPC.UpgradeParams(version: "v2"))
        #expect(reply.state == "now")
        await other.close()
    }

    @Test func cancelRequestIsReadWhileRequestsAreWaitingForATurn() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect()
        // 40 runs: 32 execute, 8 wait for a turn. They are all taken off the wire, so a cancel behind them is still read.
        let runs = (0..<40).map { i in
            Task {
                do {
                    let _: HostRPC.RunResult = try await client.call(.run, HostRPC.RunParams(
                        executable: "/bin/sleep", args: .init(inline: ["\(100 + i)"]), cwd: "/", terminateAfter: 120, killAfter: 150))
                } catch {}
            }
        }
        #expect(try await waitFor(10) { try children(of: daemon.pid, matching: "sleep 1").count >= 32 })
        runs[0].cancel()
        #expect(try await waitFor(5) { try children(of: daemon.pid, matching: "sleep 100").isEmpty }, "the cancel was served behind 32 running requests")
        // Freed turn: a waiting request starts.
        #expect(try await waitFor(10) { try children(of: daemon.pid, matching: "sleep 1").count >= 32 })
        for run in runs { run.cancel() }
        await client.close()
    }

    @Test func takeoverReachesEveryConnectionOfThePreviousOwner() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let id = UUID()
        let first = try await daemon.connect(id: id, name: "Alpha")
        let second = try await daemon.connect(id: id, name: "Alpha")
        let thief = try await daemon.connect(name: "Beta")
        _ = try await first.attach(tree.url.path)
        _ = try await thief.attach(tree.url.path)
        #expect(await first.notification("project.takenOver") != nil)
        #expect(await second.notification("project.takenOver") != nil)
        await first.close()
        await second.close()
        await thief.close()
    }


    @Test func fifoReadsAnswerAtOnceWithoutHoldingBudgetOrWorkers() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let fifo = tree.file("pipe")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        try Data(repeating: 0x41, count: 1 << 20).write(to: tree.file("one.bin"))
        let blocked = try await daemon.connect(name: "Alpha")
        let other = try await daemon.connect(name: "Beta")
        // Reads of a fifo with nobody writing: fs.read, readForEditing and readBytes each answer at once.
        typealias R = HostRPC
        let started = ContinuousClock.now
        let readFailure = await blocked.failure(.read, R.ReadParams(path: fifo.path))
        #expect(readFailure != nil, "a fifo has nothing to read")
        let edit: R.ReadForEditingResult = try await blocked.call(.readForEditing, R.ReadForEditingParams(path: fifo.path, limit: 1000))
        #expect(edit.state == .unreadable)
        let bytes: R.ReadBytesResult = try await blocked.call(.readBytes, R.ReadBytesParams(path: fifo.path, limit: 1000))
        #expect(bytes.data == nil)
        // Many of them at once, with a 1 MiB read on another connection meanwhile.
        let storm = (0..<20).map { _ in Task { _ = await blocked.failure(.read, R.ReadParams(path: fifo.path)) } }
        let read: R.ReadResult = try await other.call(.read, R.ReadParams(path: tree.file("one.bin").path))
        #expect(try await other.blobs.claim(read.data).count == 1 << 20)
        for task in storm { await task.value }
        #expect(started.duration(to: .now) < .seconds(5))
        await blocked.close()
        await other.close()
    }

    @Test func attachRetryAfterDrainTimeoutWaitsAgainAndNamesThePreviousOwner() async throws {
        let pair = await BlobPair.make()
        let a = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB)
        let b = HostConnection(token: 2, blobs: pair.storeB, blobChannel: pair.blobB)
        let idA = HostConnection.Identity(clientID: UUID(), clientName: "Alpha")
        let idB = HostConnection.Identity(clientID: UUID(), clientName: "Beta")
        a.identity = idA
        b.identity = idB
        let projects = Projects(storeRoot: "/nowhere", drainDeadline: .milliseconds(400))
        _ = try await projects.attach(root: "/p", takeOver: true, identity: idA)
        let lease = try projects.beginWrite(["/p/x"], forDelete: false, from: a)
        // First attach: the owner switches, the wait times out.
        await #expect(throws: JSONRPCError.self) { _ = try await projects.attach(root: "/p", takeOver: true, identity: idB) }
        // The retry (B already owns the root) waits for A's write again, for the whole deadline, not zero time.
        let started = ContinuousClock.now
        await #expect(throws: JSONRPCError.self) { _ = try await projects.attach(root: "/p", takeOver: true, identity: idB) }
        #expect(started.duration(to: .now) >= .milliseconds(300))
        // And when the write ends during a retry, the retry succeeds and still names the client that was writing.
        let retry = Task { try await projects.attach(root: "/p", takeOver: true, identity: idB) }
        try await Task.sleep(for: .milliseconds(100))
        lease.end()
        #expect(try await retry.value == "Alpha")
        // Nothing outstanding any more: a further attach by the owner returns at once and reports nobody.
        #expect(try await projects.attach(root: "/p", takeOver: true, identity: idB) == nil)
        // The owner's own writes never hold its attach up.
        let own = try projects.beginWrite(["/p/y"], forDelete: false, from: b)
        #expect(try await projects.attach(root: "/p", takeOver: true, identity: idB) == nil)
        own.end()
    }

    @Test func hostErrorsAreOneTypeWithTheHostErrorMapping() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsvc")
        let owner = try await daemon.connect(name: "Alpha")
        let other = try await daemon.connect(name: "Beta")
        _ = try await owner.attach(tree.url.path)
        do {
            let _: HostRPC.AttachResult = try await other.call(.attach, HostRPC.AttachParams(root: tree.url.path, takeOver: false))
            Issue.record("expected an error")
        } catch let error as HostRPCRemoteError {
            #expect(error.hostError == .takenOver)
            #expect(error.data?["by"]?.stringValue == "Alpha")
        }
        do {
            let _: HostRPC.Empty = try await other.call(.createDirectory, HostRPC.PathParams(path: "/definitely/not/attached/x"))
            Issue.record("expected an error")
        } catch let error as HostRPCRemoteError {
            #expect(error.hostError == .notAttached)  // a plain host error is the same type: no second one to catch
        }
        do {
            let _: HostRPC.ReadResult = try await other.call(.read, HostRPC.ReadParams(path: tree.file("missing").path))
            Issue.record("expected an error")
        } catch let error as HostRPCRemoteError {
            #expect(error.hostError == nil && error.code == RPCErrors.serverError)
        }
        await owner.close()
        await other.close()
    }

    @Test func handshakeTimesOut() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        var fd: Int32?
        for _ in 0..<200 where fd == nil {
            fd = try UnixSocket.connect(daemon.fixture.socketURL)
            if fd == nil { try await Task.sleep(for: .milliseconds(25)) }
        }
        let socket = try #require(fd)
        defer { close(socket) }
        let started = ContinuousClock.now
        // A client that drips its first line (one byte a second, never the newline) does not extend the deadline: the daemon
        // gives up 10 s after the connection, which we see as EOF.
        let dripper = Task.detached {
            while !Task.isCancelled {
                var byte: UInt8 = 0x20
                if write(socket, &byte, 1) < 0 { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        let ended = await Task.detached { () -> Int in
            var byte: UInt8 = 0
            return read(socket, &byte, 1)
        }.value
        dripper.cancel()
        let waited = started.duration(to: .now)
        #expect(ended == 0, "the daemon closes the connection")
        #expect(waited >= .seconds(9) && waited < .seconds(14), "after about 10 s in total, was \(waited)")
        #expect(HostFixture.alive(daemon.pid))
        // And it still serves.
        let client = try await daemon.connect()
        #expect(try await client.call(.ping, HostRPC.Empty(), as: String.self) == "pong")
        await client.close()
    }
}

// MARK: - Units

@Suite(.serialized) struct HostServiceUnitTests {
    @Test func normalizeResolvesDotsLexically() {
        #expect(Projects.normalize("/a/b/../c/./d//e/") == "/a/c/d/e")
        #expect(Projects.normalize("/../..") == "/")
        #expect(Projects.normalize("rel/../x") == "x")
        #expect(Projects.contains(root: "/a/b", path: "/a/b"))
        #expect(Projects.contains(root: "/a/b", path: "/a/b/c"))
        #expect(!Projects.contains(root: "/a/b", path: "/a/bc"))
        #expect(!Projects.contains(root: "/a/b", path: "x"))
        #expect(Projects.contains(root: "/", path: "/anything"))
    }


    @Test func readsAskForTheClientsLimitEvenWhenTheFileGrows() async throws {
        let pair = await BlobPair.make()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB)
        let router = RPCRouter()
        FSService(projects: Projects()).register(on: router)
        let local = LocalFileSystem()
        let tree = TempDir("hsvc")
        defer { FSService.testHookAfterPlan = nil }
        func grow(_ url: URL) { FSService.testHookAfterPlan = { target in
            if let handle = try? FileHandle(forWritingTo: target) { _ = try? handle.seekToEnd(); try? handle.write(contentsOf: Data(repeating: 0x62, count: 5000)); try? handle.close() }
            FSService.testHookAfterPlan = nil
        } }
        func request(_ method: String, _ params: String) -> RawRequest {
            RawRequest(id: .number(1), method: method, body: Data("{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"\(method)\",\"params\":\(params)}".utf8))
        }

        // fs.read, no limit: the whole file as it is at the read, not the size seen at the check plus one.
        let a = tree.file("a.txt")
        try Data(repeating: 0x61, count: 1000).write(to: a)
        grow(a)
        let read = try await router.dispatch(connection, request("fs.read", "{\"path\":\"\(a.path)\"}")).result.get()
        let readRef = try JSONDecoder().decode(HostRPC.ReadResult.self, from: read).data
        let readData = try await pair.storeA.claim(readRef)
        #expect(readData == (try await local.read(a, limit: FSService.blobCap + 1)))
        #expect(readData.count == 6000)

        // fs.readForEditing: not truncated, as on the final file.
        let b = tree.file("b.txt")
        try Data(repeating: 0x61, count: 1000).write(to: b)
        grow(b)
        let edit = try await router.dispatch(connection, request("fs.readForEditing", "{\"path\":\"\(b.path)\",\"limit\":100000}")).result.get()
        let editResult = try JSONDecoder().decode(HostRPC.ReadForEditingResult.self, from: edit)
        let editRead = try await editResult.editorFileRead(blobs: pair.storeA)
        #expect(sameRead(editRead, local.readForEditingBlocking(b, limit: 100_000)))
        if case .text(let bytes, _, let truncated) = editRead { #expect(bytes.count == 6000 && !truncated) } else { Issue.record("expected text") }

        // fs.readBytes with a limit between the two sizes: nil, as on the final file.
        let c = tree.file("c.txt")
        try Data(repeating: 0x61, count: 1000).write(to: c)
        grow(c)
        let bytes = try await router.dispatch(connection, request("fs.readBytes", "{\"path\":\"\(c.path)\",\"limit\":2000}")).result.get()
        #expect(try JSONDecoder().decode(HostRPC.ReadBytesResult.self, from: bytes).data == nil)
        #expect(local.readBytesBlocking(c, limit: 2000) == nil)
    }

    @Test func attachDrainGivesUpAfterItsDeadlineAndCancelThrows() async throws {
        let pair = await BlobPair.make()
        let a = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB)
        let b = HostConnection(token: 2, blobs: pair.storeB, blobChannel: pair.blobB)
        let idA = HostConnection.Identity(clientID: UUID(), clientName: "Alpha")
        let idB = HostConnection.Identity(clientID: UUID(), clientName: "Beta")
        a.identity = idA
        b.identity = idB

        let short = Projects(storeRoot: "/nowhere", drainDeadline: .milliseconds(300))
        _ = try await short.attach(root: "/p", takeOver: true, identity: idA)
        let lease = try short.beginWrite(["/p/x"], forDelete: false, from: a)
        // A write is still running: B's attach switches the owner, then gives up waiting.
        do {
            _ = try await short.attach(root: "/p", takeOver: true, identity: idB)
            Issue.record("attach should have failed")
        } catch let error as JSONRPCError {
            #expect(error.code == HostRPCError.writeInProgress.code)
            #expect(error.code == -33007)
            #expect(error.message == "a write on the server is still running")
        }
        // The owner did switch: the stale writer cannot take a new lease, the new owner can.
        #expect(throws: HostRPCError.takenOver) { _ = try short.beginWrite(["/p/y"], forDelete: false, from: a) }
        try short.beginWrite(["/p/y"], forDelete: false, from: b).end()
        lease.end()

        // A cancelled wait is not a success.
        let long = Projects(storeRoot: "/nowhere", drainDeadline: .seconds(60))
        _ = try await long.attach(root: "/q", takeOver: true, identity: idA)
        let held = try long.beginWrite(["/q/x"], forDelete: false, from: a)
        let waiting = Task { try await long.attach(root: "/q", takeOver: true, identity: idB) }
        try await Task.sleep(for: .milliseconds(300))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        held.end()
    }

    @Test func localReadErrorsKeepTheirDomains() async throws {
        let fs = LocalFileSystem()
        let tree = TempDir("hsvc")
        func error(_ url: URL, limit: Int?) async -> NSError? {
            do { _ = try await fs.read(url, limit: limit); return nil } catch { return error as NSError }
        }
        // The error callers always got is what the read before the non-blocking open reported: `FileHandle` with a limit,
        // `Data(contentsOf:)` without one. Same domain and code for a directory, a missing file and a socket, whatever those
        // are on this machine.
        func reference(_ url: URL, limit: Int?) -> NSError? {
            do {
                guard let limit else { _ = try Data(contentsOf: url); return nil }
                let h = try FileHandle(forReadingFrom: url)
                defer { try? h.close() }
                _ = try h.read(upToCount: limit)
                return nil
            } catch { return error as NSError }
        }
        let socket = try UnixSocket.listen(tree.file("sock"))
        defer { close(socket) }
        let cases = [("directory", URL(fileURLWithPath: tree.url.path, isDirectory: false)), ("missing", tree.file("nope")), ("socket", tree.file("sock"))]
        for (name, url) in cases {
            for limit in [5, nil] as [Int?] {
                let got = try #require(await error(url, limit: limit), "\(name) \(String(describing: limit))")
                let expected = try #require(reference(url, limit: limit), "\(name) \(String(describing: limit))")
                #expect(got.domain == NSCocoaErrorDomain, "\(name) \(String(describing: limit)): \(got)")
                #expect(got.domain == expected.domain && got.code == expected.code, "\(name) \(String(describing: limit)): \(got) vs \(expected)")
            }
        }
        #if os(Linux)
        let noSuchFile = 260  // NSFileReadNoSuchFileError: swift-corelibs reports a missing file as the "read" flavour
        #else
        let noSuchFile = 4  // NSFileNoSuchFileError
        #endif
        #expect(await error(tree.file("nope"), limit: 5)?.code == noSuchFile)
        // A fifo nobody writes answers at once instead of waiting in `open(2)`: read fails, readForEditing is unreadable.
        let fifo = tree.file("pipe")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let started = ContinuousClock.now
        for limit in [5, nil] as [Int?] {
            let got = await error(fifo, limit: limit)
            #expect(got?.domain == NSPOSIXErrorDomain && got?.code == Int(ENXIO), "fifo \(String(describing: limit))")
        }
        #expect(sameRead(await fs.readForEditing(fifo, limit: 100), .unreadable))
        #expect(started.duration(to: .now) < .seconds(5))
        // And the contents are right, with and without a limit.
        try Data("hello world".utf8).write(to: tree.file("f"))
        #expect(try await fs.read(tree.file("f"), limit: 5) == Data("hello".utf8))
        #expect(try await fs.read(tree.file("f"), limit: 100) == Data("hello world".utf8))
        #expect(try await fs.read(tree.file("f"), limit: 0) == Data())
        #expect(try await fs.read(tree.file("f"), limit: nil) == Data("hello world".utf8))
        try Data().write(to: tree.file("empty"))
        #expect(try await fs.read(tree.file("empty"), limit: nil) == Data())
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try big.write(to: tree.file("big"))
        #expect(try await fs.read(tree.file("big"), limit: nil) == big)
        #expect(try await fs.read(tree.file("big"), limit: 100_000) == big.prefix(100_000))
    }


    @Test func listingBlobsKeepSlashesUnescaped() async throws {
        let pair = await BlobPair.make()
        let items = (0..<(HostRPC.Listing<String>.inlineLimit + 1)).map { "dir/sub/file\($0).swift" }
        let listing = try await HostRPC.Listing<String>.encode(items, blobs: pair.storeA, over: pair.blobA)
        let ref = try #require(listing.blob)
        let raw = try await pair.storeB.claim(ref)
        #expect(!String(decoding: raw, as: UTF8.self).contains("\\/"))
        #expect(String(decoding: raw, as: UTF8.self).contains("dir/sub/file0.swift"))
    }

    @Test func callTimeoutForProcessesCoversTheirDeadline() {
        let run = HostRPC.RunParams(executable: "/bin/sleep", args: .init(inline: ["1"]), cwd: "/", terminateAfter: 30, killAfter: 45)
        #expect(HostRPC.timeout(for: run) > .seconds(45))
        let git = HostRPC.GitParams(args: .init(inline: []), root: "/", readOnly: true, terminateAfter: 100, killAfter: 90)
        #expect(HostRPC.timeout(for: git) > .seconds(100))
    }

    @Test func errorsMapToStableCodes() {
        #expect(RPCErrors.map(HostRPCError.takenOver).code == HostRPC.ErrorCode.takenOver.rawValue)
        #expect(RPCErrors.map(HostRPCError.blobTooLarge).code == -33005)
        #expect(RPCErrors.map(CocoaError(.fileNoSuchFile)).code == RPCErrors.serverError)
        #expect(RPCErrors.map(CancellationError()).code == JSONRPCError.requestCancelled)
    }

    /// A router with one failing handler, a connection whose blob store has received `refs`' blobs from a peer.
    private func routerFixture(sending payloads: [Data]) async throws -> (RPCRouter, HostConnection, [HostRPC.BlobRef], BlobPair) {
        let pair = await BlobPair.make()
        var refs: [HostRPC.BlobRef] = []
        for payload in payloads { refs.append(try await pair.storeA.send(payload, over: pair.blobA)) }
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB)
        let router = RPCRouter()
        router.register(.write) { (_, _: HostRPC.WriteParams) -> HostRPC.Empty in throw HostRPCError.takenOver }
        return (router, connection, refs, pair)
    }

    private func writeRequest(_ ref: HostRPC.BlobRef, extra: String = "") -> RawRequest {
        let body = Data("{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"fs.write\",\"params\":{\"path\":\"/x\",\"data\":{\"id\":\(ref.id),\"size\":\(ref.size)}\(extra)}}".utf8)
        return RawRequest(id: .number(1), method: "fs.write", body: body)
    }

    @Test func routerDiscardsBlobsOfFailedCalls() async throws {
        let (router, connection, refs, pair) = try await routerFixture(sending: [Data("payload".utf8), Data("other".utf8)])
        // The handler throws: the request's blob is discarded, not left for the TTL.
        let response = await router.dispatch(connection, writeRequest(refs[0]))
        guard case .failure(let error) = response.result else { Issue.record("expected a failure"); return }
        #expect(error.code == HostRPCError.takenOver.code)
        await #expect(throws: HostRPCError.blobMissing) { _ = try await pair.storeB.claim(refs[0], timeout: 2) }
        // Params that do not decode (no `path`): the blob is found in the raw message and discarded too.
        let bad = RawRequest(id: .number(2), method: "fs.write", body: Data("{\"params\":{\"data\":{\"id\":\(refs[1].id),\"size\":\(refs[1].size)}}}".utf8))
        let badResponse = await router.dispatch(connection, bad)
        guard case .failure(let badError) = badResponse.result else { Issue.record("expected a failure"); return }
        #expect(badError.code == -32602)
        await #expect(throws: HostRPCError.blobMissing) { _ = try await pair.storeB.claim(refs[1], timeout: 2) }
        response.onWritten?()
        badResponse.onWritten?()
    }

    @Test func uint64RoundTripsExactly() async throws {
        let pair = await BlobPair.make()
        let connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB)
        let router = RPCRouter()
        // Echo a request whose numbers do not fit a Double.
        router.register(.watchResume) { (_, p: HostRPC.WatchResumeParams) -> HostRPC.WatchResumeParams in p }
        let stamp = FileStamp(modified: nil, size: 3, inode: (1 << 60) + 1, changed: nil)
        router.register(.replaceAtomically) { (_, p: HostRPC.ReplaceAtomicallyParams) -> HostRPC.ReplaceAtomicallyResult in
            HostRPC.ReplaceAtomicallyResult(outcome: .moved(current: p.unlessMovedFrom ?? stamp))
        }

        // Through the router, from raw bytes.
        let big = UInt64.max - 1
        let params = HostRPC.WatchResumeParams(watchID: big, epoch: (1 << 60) + 1, after: (1 << 53) + 1)
        let body = Data("{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"watch.resume\",\"params\":".utf8) + (try JSONEncoder().encode(params)) + Data("}".utf8)
        let response = await router.dispatch(connection, RawRequest(id: .number(1), method: "watch.resume", body: body))
        let result = try response.result.get()
        #expect(try JSONDecoder().decode(HostRPC.WatchResumeParams.self, from: result) == params)

        // And over a JSON-RPC connection pair: the raw request path out and the raw reply path back.
        let (clientIn, toClient) = AsyncStream<Data>.makeStream()
        let (serverIn, toServer) = AsyncStream<Data>.makeStream()
        let server = JSONRPCConnection(channel: LoopChannel(incoming: serverIn, peer: toClient))
        let client = JSONRPCConnection(channel: LoopChannel(incoming: clientIn, peer: toServer))
        await server.onRawRequest { await router.dispatch(connection, $0) }
        await server.start()
        await client.start()
        let carried = HostRPC.ReplaceAtomicallyParams(path: "/x", data: HostRPC.BlobRef(id: big, size: 0), unlessMovedFrom: stamp)
        let reply = try await client.requestRaw("fs.replaceAtomically", paramsBody: try JSONEncoder().encode(carried))
        struct Reply: Decodable { var result: HostRPC.ReplaceAtomicallyResult }
        let echoed = try JSONDecoder().decode(Reply.self, from: reply).result
        guard case .moved(let current) = echoed.outcome else { Issue.record("expected moved"); return }
        #expect(current.inode == (1 << 60) + 1)
        await client.close()
        await server.close()
    }

    @Test func workerPoolRunsAtMostWidthJobsAndRetiresIdleThreads() async throws {
        let pool = WorkerPool(width: 3, queueLimit: 100, idleTimeout: 0.3)
        let running = Locked((now: 0, peak: 0))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await pool.run {
                        running.withLock { $0.now += 1; $0.peak = max($0.peak, $0.now) }
                        usleep(30_000)  // blocking work, like a slow disk
                        running.withLock { $0.now -= 1 }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(running.withLock { $0.peak } == 3)
        #expect(pool.threadCount > 0)
        try await Task.sleep(for: .seconds(1))
        #expect(pool.threadCount == 0, "idle threads retire")
        // And work after a retirement starts a thread again.
        #expect(try await pool.run { 7 } == 7)
    }

    @Test func workerPoolQueueIsBoundedAndCancellable() async throws {
        let pool = WorkerPool(width: 1, queueLimit: 1, idleTimeout: 1)
        let gate = DispatchSemaphore(value: 0)
        let first = Task { try await pool.run { gate.wait() } }            // running
        try await Task.sleep(for: .milliseconds(100))
        let second = Task { try await pool.run { 2 } }                     // queued
        try await Task.sleep(for: .milliseconds(100))
        let third = Task { try await pool.run { 3 } }                      // no place left: waits
        try await Task.sleep(for: .milliseconds(100))
        third.cancel()
        await #expect(throws: CancellationError.self) { try await third.value }
        gate.signal()
        _ = try await first.value
        #expect(try await second.value == 2)
    }

    @Test func budgetLetsSmallRequestsPassABigOneButNeverStarvesIt() async throws {
        let budget = AsyncBudget(capacity: 100)
        let held = try await budget.acquire(60)
        let order = Locked<[String]>([])
        let big = Task { let n = try await budget.acquire(500); order.withLock { $0.append("big") }; return n }
        try await Task.sleep(for: .milliseconds(100))
        // 10 fits in the 40 left: it goes ahead of the big request that has to wait for everything.
        let granted = try await budget.acquire(10)
        #expect(granted == 10)
        #expect(order.withLock { $0 }.isEmpty)
        // After enough passes the big one blocks the queue: later small requests wait behind it.
        for _ in 0..<(AsyncBudget.maxPasses - 1) { budget.release(try await budget.acquire(1)) }
        let blocked = Task { _ = try await budget.acquire(1); order.withLock { $0.append("small") } }
        try await Task.sleep(for: .milliseconds(100))
        #expect(order.withLock { $0 }.isEmpty, "the head has been passed often enough: it blocks now")
        budget.release(held)
        budget.release(granted)
        #expect(try await big.value == 100)
        budget.release(100)
        _ = try await blocked.value
        #expect(order.withLock { $0 } == ["big", "small"])
    }

    @Test func writerQueueIsBoundedAndSendWaits() async throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, LibC.sockStream, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        let writer = ConnectionWriter(fd: fds[0], capacity: 64 * 1024, onFailure: {})
        // Nobody reads fds[1], so the writer thread blocks once the socket buffer is full and the queue then fills to its cap.
        let chunk = Data(repeating: 1, count: 16 * 1024)
        let sent = Locked(0)
        let sender = Task {
            for _ in 0..<2000 { try await writer.send(chunk); sent.withLock { $0 += 1 } }
        }
        try await Task.sleep(for: .milliseconds(500))
        let stalledAt = sent.withLock { $0 }
        #expect(stalledAt < 2000, "send waits while the queue is full")
        try await Task.sleep(for: .milliseconds(200))
        #expect(sent.withLock { $0 } == stalledAt, "and does not progress while the peer does not read")
        sender.cancel()  // a waiting send is cancellable
        await #expect(throws: CancellationError.self) { try await sender.value }
        writer.stop()
        shutdown(fds[0], LibC.shutRDWR)
        await writer.waitUntilExited()
    }

    @Test func writerFreesEachFrameOnceWrittenWithoutWaitingForTheQueueToDrain() async throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, LibC.sockStream, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        // The write that is cut off at the end must fail, not raise SIGPIPE in the test process.
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #else
        signal(SIGPIPE, SIG_IGN)  // Linux has no SO_NOSIGPIPE; the daemon ignores SIGPIPE process-wide, so does this test
        #endif
        let writer = ConnectionWriter(fd: fds[0], capacity: 4 << 20, onFailure: {})
        let size = 256 << 10
        let freed = Locked<[Int]>([])
        /// A frame whose bytes report when they are freed.
        func frame(_ index: Int) -> Data {
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
            bytes.initializeMemory(as: UInt8.self, repeating: UInt8(index), count: size)
            return Data(bytesNoCopy: bytes, count: size, deallocator: .custom { pointer, _ in
                pointer.deallocate()
                freed.withLock { $0.append(index) }
            })
        }
        // A first frame the writer blocks on (nobody reads yet, and the socket buffer is far smaller than a frame), so the
        // next three queue up behind it.
        try await writer.send(frame(9))
        try await Task.sleep(for: .milliseconds(100))
        for index in 0..<3 { try await writer.send(frame(index)) }
        // Read the first frame and frame 0: the writer then blocks writing frame 1, so the queue never drains, yet frame 0
        // must already be gone.
        var read = 0
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while read < 2 * size {
            let n = libcRead(fds[1], &buffer, min(buffer.count, 2 * size - read))
            if n <= 0 { break }
            read += n
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !freed.withLock({ $0.contains(0) }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(freed.withLock { $0 } == [9, 0], "a written frame is freed while the later ones are still queued")
        writer.stop()
        shutdown(fds[0], LibC.shutRDWR)
        await writer.waitUntilExited()
    }
}

/// One end of an in-memory JSON-RPC link.
private final class LoopChannel: RPCByteChannel, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    private let peer: AsyncStream<Data>.Continuation
    init(incoming: AsyncStream<Data>, peer: AsyncStream<Data>.Continuation) { self.incoming = incoming; self.peer = peer }
    func send(_ data: Data) async throws { peer.yield(data) }
    func close() async { peer.finish() }
}

/// A flag a detached task sets and a test polls.
private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
