@testable import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyRPC
import AlloyTestSupport
import Foundation
import MetalUICodeBuffer
import Testing

// MARK: - Harness

/// The three hosts every behaviour here must agree on.
enum HostKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case local, translating, remote
    var testDescription: String { rawValue }
}

/// A project folder behind one kind of host. `root` is the project as the host shows it (a path that never exists for the
/// translating host); `real` is the same folder on this Mac's disk, for setting up and checking. The remote host reaches a
/// real `alloy-host` daemon through fake-ssh with a temp home (`SSHFixture`), and has attached `root`.
final class HostSubject: @unchecked Sendable {
    let kind: HostKind
    let host: any ProjectHost
    let root: URL
    let real: URL
    /// Scratch outside the project (app support, files a symlink escapes to).
    let outside = TempDir("hconf-out")
    let ssh: SSHFixture?
    let link: SSHLink?
    private let base: TempDir?

    var remote: RemoteHost? { host as? RemoteHost }

    private init(kind: HostKind, host: any ProjectHost, root: URL, real: URL, base: TempDir?, ssh: SSHFixture? = nil, link: SSHLink? = nil) {
        self.kind = kind; self.host = host; self.root = root; self.real = real; self.base = base; self.ssh = ssh; self.link = link
    }

    static func make(_ kind: HostKind, clientID: UUID = UUID(), name: String = "Test Mac",
                     watchRetryDelays: [Duration] = RemoteHost.defaultWatchRetryDelays) async throws -> HostSubject {
        switch kind {
        case .local:
            let base = TempDir("hconf")
            let real = base.file("proj")
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            return HostSubject(kind: kind, host: LocalHost(), root: real, real: real, base: base)
        case .translating:
            let (host, virtual, real) = TranslatingHost.make()
            return HostSubject(kind: kind, host: host, root: virtual, real: real, base: nil)
        case .remote:
            let base = TempDir("hconf")
            let real = base.file("proj")
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            let ssh = try SSHFixture()
            let link: SSHLink
            do { link = try await ssh.open(clientID: clientID, name: name) } catch { ssh.shutdown(); throw error }
            let host = RemoteHost(target: try ssh.target, link: link, watchRetryDelays: watchRetryDelays)
            let subject = HostSubject(kind: kind, host: host, root: real, real: real, base: base, ssh: ssh, link: link)
            _ = try await host.attach(root: real)
            return subject
        }
    }

    func url(_ rel: String) -> URL { root.appendingHostPath(rel) }
    func disk(_ rel: String) -> URL { real.appendingPathComponent(rel) }
    func write(_ rel: String, _ text: String) throws { try writeFile(real, rel, text) }

    /// Closes the link and stops the daemon this subject started (only its own processes).
    func shutdown() async {
        await link?.close()
        ssh?.shutdown()
    }
}

/// The ssh stand-in's pid of each link a test opened (the fixture's pid file holds only the newest invocation's).
private let linkPIDs = NSLock()
nonisolated(unsafe) private var linkPIDTable: [ObjectIdentifier: pid_t] = [:]

extension SSHFixture {
    /// `open` with a chosen client identity (a reconnect says hello as the same Mac). Remembers the link's ssh pid.
    func open(clientID: UUID, name: String) async throws -> SSHLink {
        let remote = try await ensureInstalled()
        let link = try await SSHLink.open(target, remoteBinary: remote, clientID: clientID, clientName: name, environment: environment)
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(pid_t(text))
        linkPIDs.withLock { linkPIDTable[ObjectIdentifier(link)] = pid }
        return link
    }

    /// Ends the link the hard way: SIGKILL to its ssh stand-in (a child this test started), then waits up to 10 s for the link
    /// to report its end.
    func killLink(_ link: SSHLink) async throws {
        let pid = try #require(linkPIDs.withLock { linkPIDTable[ObjectIdentifier(link)] })
        kill(pid, SIGKILL)
        let closed = link.closed
        let ended = await withTaskGroup(of: Bool.self) { group in
            group.addTask { for await _ in closed { return true }; return true }
            group.addTask { try? await Task.sleep(for: .seconds(10)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(ended, "the link did not end after its ssh was killed")
    }
}

/// Polls `condition` every 20 ms for up to `seconds`.
func eventually(_ seconds: Double = 10, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// Collects a change stream's batches in the background.
final class ChangeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[String]] = []
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<[String]>) {
        task = Task { [weak self] in
            for await batch in stream { self?.lock.withLock { self?.batches.append(batch) } }
        }
    }

    var all: [[String]] { lock.withLock { batches } }
    var paths: [String] { all.flatMap { $0 } }
    func stop() { task?.cancel() }
}

private func makeTree(_ s: HostSubject) throws {
    try s.write("a.txt", "hello\nworld\n")
    try Data([0x00, 0x01, 0x02, 0xFF]).write(to: s.disk("bin.dat"))
    try s.write("sub/b.swift", "let x = 1\n")
    try s.write("sub/deep/c.txt", "deep\n")
    try s.write(".hidden/skip.txt", "skip\n")
    try s.write("run.sh", "#!/bin/sh\necho hi\n")
    chmod(s.disk("run.sh").path, 0o755)
    try FileManager.default.createSymbolicLink(at: s.disk("link"), withDestinationURL: s.disk("a.txt"))
}

private func diskMode(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1) & 0o7777
}

private func text(_ read: EditorFileRead) -> String? {
    if case .text(let bytes, _, _) = read { return String(decoding: bytes, as: UTF8.self) }
    return nil
}

private func collect(_ stream: AsyncStream<SearchBatch>) async -> (files: [SearchFileResult], finished: SearchSummaryFacts?) {
    var files: [SearchFileResult] = []
    var finished: SearchSummaryFacts?
    for await batch in stream {
        files += batch.files
        if let f = batch.finished { finished = f }
    }
    return (files, finished)
}

// MARK: - The behaviour suite

@Suite(.serialized) struct HostConformanceTests {
    @Test(arguments: HostKind.allCases)
    func everyFileSystemMethodOnAFixtureTree(_ kind: HostKind) async throws {
        let s = try await HostSubject.make(kind)
        try makeTree(s)
        let fs = s.host.fs
        #expect(fs.isLocal == (kind == .local))
        #expect(s.host.processes.isLocal == (kind == .local))
        #expect((s.host.id == .local) == (kind == .local))

        let stampA = try #require(await fs.stamp(s.url("a.txt")))
        #expect(stampA.size == 12)
        if case .text(let bytes, let stamp, let truncated) = await fs.readForEditing(s.url("a.txt"), limit: 1000) {
            #expect(bytes == Array("hello\nworld\n".utf8))
            #expect(stamp == stampA)
            #expect(!truncated)
        } else { Issue.record("readForEditing a.txt is not text") }
        if case .text(let bytes, _, let truncated) = await fs.readForEditing(s.url("a.txt"), limit: 5) {
            #expect(bytes == Array("hello".utf8) && truncated)
        } else { Issue.record("truncated readForEditing is not text") }
        guard case .binary = await fs.readForEditing(s.url("bin.dat"), limit: 1000) else { Issue.record("bin.dat not binary"); return }
        #expect(try await fs.read(s.url("a.txt"), limit: nil) == Data("hello\nworld\n".utf8))
        #expect(try await fs.read(s.url("a.txt"), limit: 5) == Data("hello".utf8))
        #expect(try await fs.readBytes(s.url("a.txt"), limit: 100) == Array("hello\nworld\n".utf8))
        #expect(try await fs.readBytes(s.url("a.txt"), limit: 3) == nil)
        #expect(await fs.existingFiles(["a.txt", "nope", "sub/b.swift", "link"], under: s.root) == ["a.txt", "sub/b.swift", "link"])

        let walked = await fs.walkFiles(under: s.root, skipping: [".hidden"], maxPaths: 100)
        #expect(walked.paths == ["a.txt", "bin.dat", "run.sh", "sub/b.swift", "sub/deep/c.txt"])
        #expect(!walked.truncated)
        let short = await fs.walkFiles(under: s.root, skipping: [".hidden"], maxPaths: 2)
        // The walk stops after `maxPaths` + 1 files in enumeration order: which two remain is the file system's choice.
        #expect(short.paths.count == 2 && short.truncated && Set(short.paths).isSubset(of: walked.paths))

        #expect(await fs.stamp(s.url("link")) == stampA)
        #expect(await fs.lstamp(s.url("link")) != stampA)
        #expect(await fs.lstamp(s.url("a.txt")) == stampA)

        let entries = try await fs.list(s.root).sorted { $0.name < $1.name }
        #expect(entries.map(\.name) == [".hidden", "a.txt", "bin.dat", "link", "run.sh", "sub"])
        #expect(entries.first { $0.name == "link" }?.isSymlink == true)
        #expect(entries.first { $0.name == "sub" }?.isDirectory == true)
        #expect(entries.first { $0.name == "a.txt" }?.isRegularFile == true)

        #expect(await fs.kind(s.url("a.txt")) == .file)
        #expect(await fs.kind(s.url("sub")) == .directory)
        #expect(await fs.isExecutable(s.url("run.sh")))
        #expect(!(await fs.isExecutable(s.url("a.txt"))))
        #expect(await fs.realpath(s.url("link")).path == (await fs.realpath(s.url("a.txt"))).path)
        #expect(await fs.realpath(s.url("link")).path.hasSuffix("/proj/a.txt"))

        try await fs.write(Data("x".utf8), to: s.url("new.txt"), mode: 0o600)
        #expect(try String(contentsOf: s.disk("new.txt"), encoding: .utf8) == "x")
        #expect(diskMode(s.disk("new.txt")) == 0o600)
        try await fs.append(Data("a".utf8), to: s.url("logs/log.txt"), mode: 0o644)
        try await fs.append(Data("b".utf8), to: s.url("logs/log.txt"), mode: 0o644)
        #expect(try String(contentsOf: s.disk("logs/log.txt"), encoding: .utf8) == "ab")
        #expect(diskMode(s.disk("logs/log.txt")) == 0o644)
        try await fs.createDirectory(s.url("made/deeper"))
        try await fs.createDirectory(s.url("made/deeper"))
        #expect(await fs.kind(s.url("made/deeper")) == .directory)
        try await fs.move(s.url("new.txt"), to: s.url("moved.txt"))
        #expect(await fs.kind(s.url("new.txt")) == .missing)
        try await fs.remove(s.url("moved.txt"))
        #expect(await fs.kind(s.url("moved.txt")) == .missing)

        let outcome = try await fs.replaceAtomically(Data("replaced\n".utf8), at: s.url("a.txt"), unlessMovedFrom: stampA)
        let after = try #require(await fs.stamp(s.url("a.txt")))
        #expect(outcome == .wrote(after))
        #expect(try String(contentsOf: s.disk("a.txt"), encoding: .utf8) == "replaced\n")
        await s.shutdown()
    }

    @Test(arguments: HostKind.allCases)
    func aFifoIsNeverOpened(_ kind: HostKind) async throws {
        let s = try await HostSubject.make(kind)
        try s.write("a.txt", "a\n")
        #expect(mkfifo(s.disk("pipe").path, 0o600) == 0)
        let fs = s.host.fs
        guard case .unreadable = await fs.readForEditing(s.url("pipe"), limit: 100) else { Issue.record("fifo readable"); return }
        #expect(try await fs.readBytes(s.url("pipe"), limit: 100) == nil)
        await #expect(throws: (any Error).self) { try await fs.read(s.url("pipe"), limit: 100) }
        #expect(await fs.kind(s.url("pipe")) == .other)
        #expect(try await fs.list(s.root).first { $0.name == "pipe" }?.isRegularFile == false)
        #expect(await fs.walkFiles(under: s.root, skipping: [], maxPaths: 10).paths == ["a.txt"])
        #expect(await fs.existingFiles(["pipe"], under: s.root) == ["pipe"])
        await s.shutdown()
    }

    @Test(arguments: HostKind.allCases)
    func aSymlinkThatEscapesTheRoot(_ kind: HostKind) async throws {
        let s = try await HostSubject.make(kind)
        let target = s.outside.file("secret.txt")
        try Data("secret".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: s.disk("escape"), withDestinationURL: target)
        let fs = s.host.fs
        let resolved = await fs.realpath(s.url("escape")).path
        let root = await fs.realpath(s.root).path
        #expect(!resolved.hasPrefix(root + "/"))
        #expect(resolved.hasSuffix("/secret.txt"))
        #expect(await fs.kind(s.url("escape")) == .file)
        #expect(await fs.stamp(s.url("escape"))?.size == 6)
        #expect(await fs.lstamp(s.url("escape"))?.size != 6)
        #expect(text(await fs.readForEditing(s.url("escape"), limit: 100)) == "secret")
        #expect(await fs.walkFiles(under: s.root, skipping: [], maxPaths: 10).paths == [])
        #expect(try await fs.list(s.root).map(\.isSymlink) == [true])
        await s.shutdown()
    }

    @Test(arguments: HostKind.allCases)
    func missingPaths(_ kind: HostKind) async throws {
        let s = try await HostSubject.make(kind)
        let fs = s.host.fs, gone = s.url("gone.txt")
        #expect(await fs.kind(gone) == .missing)
        #expect(await fs.stamp(gone) == nil)
        #expect(await fs.lstamp(gone) == nil)
        guard case .unreadable = await fs.readForEditing(gone, limit: 100) else { Issue.record("missing readable"); return }
        #expect(try await fs.readBytes(gone, limit: 100) == nil)
        #expect(!(await fs.isExecutable(gone)))
        #expect(await fs.existingFiles(["gone.txt"], under: s.root) == [])
        await #expect(throws: (any Error).self) { try await fs.read(gone, limit: nil) }
        await #expect(throws: (any Error).self) { try await fs.list(s.url("nodir")) }
        await #expect(throws: (any Error).self) { try await fs.move(gone, to: s.url("other.txt")) }
        // The file system's own error, with its domain and code, from every host.
        do { try await fs.remove(gone); Issue.record("removed a missing file") } catch {
            let ns = error as NSError
            #expect(ns.domain == NSCocoaErrorDomain && ns.code == NSFileNoSuchFileError, "\(ns)")
        }
        await s.shutdown()
    }

    @Test(arguments: HostKind.allCases)
    func replaceKeepsTheModeAndLeavesAMovedFileAlone(_ kind: HostKind) async throws {
        let s = try await HostSubject.make(kind)
        try s.write("run.sh", "#!/bin/sh\necho hi\n")
        chmod(s.disk("run.sh").path, 0o755)
        try s.write("a.txt", "mine\n")
        let fs = s.host.fs
        // Mode keep.
        _ = try await fs.replaceAtomically(Data("#!/bin/sh\necho bye\n".utf8), at: s.url("run.sh"), unlessMovedFrom: nil)
        #expect(diskMode(s.disk("run.sh")) == 0o755)
        #expect(await fs.isExecutable(s.url("run.sh")))
        // Move race: the file changed after its stamp was taken, so the replace must not touch it.
        let stale = try #require(await fs.stamp(s.url("a.txt")))
        try s.write("a.txt", "theirs, longer\n")
        let outcome = try await fs.replaceAtomically(Data("mine again\n".utf8), at: s.url("a.txt"), unlessMovedFrom: stale)
        let now = try #require(await fs.stamp(s.url("a.txt")))
        #expect(outcome == .moved(current: now))
        #expect(try String(contentsOf: s.disk("a.txt"), encoding: .utf8) == "theirs, longer\n")
        await s.shutdown()
    }

    @Test(arguments: HostKind.allCases)
    func gitAndRun(_ kind: HostKind) async throws {
        let s = try await HostSubject.make(kind)
        try git(s.real, "init", "-q", "-b", "main")
        try s.write("a.txt", "a\n")
        let p = s.host.processes
        let status = await p.git(["status", "--porcelain"], in: s.root, stdin: nil, readOnly: true, terminateAfter: 10, killAfter: 15)
        #expect(status.status == 0)
        #expect(String(decoding: status.stdout, as: UTF8.self) == "?? a.txt\n")
        let hashed = await p.git(["hash-object", "--stdin"], in: s.root, stdin: Data("a\n".utf8), readOnly: true,
                                 terminateAfter: 10, killAfter: 15)
        #expect(String(decoding: hashed.stdout, as: UTF8.self) == (try git(s.real, "hash-object", "a.txt")))

        let cat = await p.run(URL.hostPath("/bin/cat"), [], cwd: s.root, stdin: Data("piped".utf8), environment: nil,
                              terminateAfter: 10, killAfter: 15)
        #expect(cat.status == 0 && String(decoding: cat.stdout, as: UTF8.self) == "piped")
        let env = await p.run(URL.hostPath("/usr/bin/env"), [], cwd: s.root, stdin: nil, environment: ["ALLOY_CONF": "yes"],
                              terminateAfter: 10, killAfter: 15)
        #expect(String(decoding: env.stdout, as: UTF8.self).contains("ALLOY_CONF=yes"))
        let failing = await p.run(URL.hostPath("/bin/sh"), ["-c", "echo oops >&2; exit 3"], cwd: s.root, stdin: nil, environment: nil,
                                  terminateAfter: 10, killAfter: 15)
        #expect(failing.status == 3)
        #expect(String(decoding: failing.stderr, as: UTF8.self) == "oops\n")
        #expect(!failing.timedOut)
        await s.shutdown()
    }

    @Test(arguments: HostKind.allCases)
    func changesBatches(_ kind: HostKind) async throws {
        let s = try await HostSubject.make(kind)
        let log = ChangeLog(s.host.changes(root: s.root).changes())
        let roots = [s.root.path, (await s.host.fs.realpath(s.root)).path]
        func relative(_ path: String) -> String? {
            for root in roots where path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
            return nil
        }
        // The watch is set up asynchronously: write until a batch shows the file.
        var n = 0
        let seen = await eventually(15) {
            n += 1
            if n % 25 == 1 { try? s.write("new.txt", "\(n)\n") }
            return log.paths.contains { relative($0) == "new.txt" }
        }
        #expect(seen, "batches: \(log.all)")
        if kind == .remote {
            // Mapped back under the root the caller asked for, not the host's resolved root.
            #expect(log.paths.contains(s.root.path + "/new.txt"), "\(log.all)")
        }
        log.stop()
        await s.shutdown()
    }

    @Test(arguments: HostKind.allCases)
    func searchBatches(_ kind: HostKind) async throws {
        let s = try await HostSubject.make(kind)
        try s.write("a.txt", "a needle\n")
        try s.write("b.txt", "nothing\n")
        try s.write("sub/c.txt", "needle needle\n")
        let paths = ["a.txt", "b.txt", "sub/c.txt"]
        let all = await collect(s.host.search(root: s.root, query: SearchQuery(text: "needle"), paths: paths, exclude: [],
                                              indexTruncated: false, maxResults: 100))
        #expect(all.files.map(\.path) == ["a.txt", "sub/c.txt"])
        #expect(all.files.map(\.matches.count) == [1, 2])
        #expect(all.files.map(\.index) == [0, 2])
        #expect(all.finished?.totalMatches == 3 && all.finished?.totalFiles == 2)
        let excluded = await collect(s.host.search(root: s.root, query: SearchQuery(text: "needle"), paths: paths, exclude: ["sub"],
                                                   indexTruncated: true, maxResults: 100))
        #expect(excluded.files.map(\.path) == ["a.txt"])
        #expect(excluded.finished?.indexTruncated == true)
        let capped = await collect(s.host.search(root: s.root, query: SearchQuery(text: "needle"), paths: paths, exclude: [],
                                                 indexTruncated: false, maxResults: 2))
        #expect(capped.finished?.totalMatches == 2 && capped.finished?.cappedMatches == true)
        await s.shutdown()
    }

    @Test(arguments: HostKind.allCases)
    func projectStoreShape(_ kind: HostKind) async throws {
        let s = try await HostSubject.make(kind)
        let support = s.outside.url
        let store = s.host.projectStore(root: s.root, appSupport: support)
        #expect(store == s.host.projectStore(root: s.root, appSupport: support))
        #expect(store != s.host.projectStore(root: s.root.appendingHostPath("other"), appSupport: support))
        switch kind {
        case .local:
            #expect(store == ProjectLedger.storeURL(projectRoot: s.root, appSupport: support).deletingLastPathComponent())
        case .translating:
            #expect(store.lastPathComponent.count == 16)
        case .remote:
            let remote = try #require(s.remote)
            let hello = remote.currentHello
            // Named for the root as the daemon keys it: its real path (`attach` returned it), whatever spelling was attached.
            let real = Projects.resolve(Projects.normalize(s.root.path))
            #expect(store.path == hello.storeRoot + "/" + ProjectStoreKey.of(root: real))
            #expect(store.lastPathComponent == Projects.storeKey(real))
            // The daemon's ownership rule agrees: the store of an attached root takes writes, another root's does not.
            try await s.host.fs.createDirectory(store)
            try await s.host.fs.write(Data("{}".utf8), to: store.appendingHostPath("probe.json"), mode: nil)
            #expect(FileManager.default.fileExists(atPath: store.appendingHostPath("probe.json").path))
            let foreign = s.host.projectStore(root: s.outside.url, appSupport: support)
            await #expect(throws: HostAccessError.notAttached) {
                try await s.host.fs.write(Data("{}".utf8), to: foreign.appendingHostPath("x.json"), mode: nil)
            }
        }
        await s.shutdown()
    }

    @MainActor
    @Test(arguments: HostKind.allCases)
    func searchMergesOverlaysWithRemoteResults(_ kind: HostKind) async throws {
        let s = try await HostSubject.make(kind)
        try s.write("a.txt", "needle on disk\n")
        try s.write("b.txt", "nothing\n")
        try s.write("c.txt", "needle\nneedle\n")
        try s.write("d.txt", "needle\n")
        let ws = Workspace(projectRoot: s.root, appSupport: s.outside.url, settings: AlloySettings(), host: s.host)
        // Open and dirty: a.txt no longer matches, b.txt now does. d.txt is open and clean (its buffer still matches).
        for path in ["a.txt", "b.txt", "d.txt"] { await ws.open(path) }
        let a = try #require(ws.document("a.txt")), b = try #require(ws.document("b.txt"))
        _ = a.buffer.replace(0..<a.buffer.snapshot().utf8Count, with: "gone\n")
        _ = b.buffer.replace(0..<b.buffer.snapshot().utf8Count, with: "needle in the buffer\n")
        let model = ws.search
        model.setQuery(SearchQuery(text: "needle"))
        model.submit()
        let done = await eventually(20) { @MainActor in model.facts != nil && !model.isRunning }
        #expect(done)
        #expect(model.groups.map(\.path) == ["b.txt", "c.txt", "d.txt"])
        #expect(model.groups.map(\.index) == [1, 2, 3])
        #expect(model.groups.map(\.matches.count) == [1, 2, 1])
        #expect(model.facts?.totalMatches == 4 && model.facts?.totalFiles == 3)
        await ws.stopAll()
        await s.shutdown()
    }
}

// MARK: - RemoteHost only

@Suite(.serialized) struct RemoteHostTests {
    @Test func kindIsOtherOnTransportFailure() async throws {
        let s = try await HostSubject.make(.remote)
        try s.write("a.txt", "a\n")
        let fs = s.host.fs, ssh = try #require(s.ssh), link = try #require(s.link)
        #expect(await fs.kind(s.url("a.txt")) == .file)
        try await ssh.killLink(link)
        // Unknown, never `.missing`: the unreadable-store guard depends on it.
        #expect(await fs.kind(s.url("a.txt")) == .other)
        #expect(await fs.kind(s.url("gone")) == .other)
        #expect(await fs.stamp(s.url("a.txt")) == nil)
        #expect(await fs.lstamp(s.url("a.txt")) == nil)
        guard case .unreadable = await fs.readForEditing(s.url("a.txt"), limit: 100) else { Issue.record("read on a dead link"); return }
        #expect(await fs.existingFiles(["a.txt"], under: s.root) == [])
        let walked = await fs.walkFiles(under: s.root, skipping: [], maxPaths: 10)
        #expect(walked.paths == [] && walked.truncated)
        #expect(!(await fs.isExecutable(s.url("a.txt"))))
        #expect(await fs.realpath(s.url("a.txt")) == s.url("a.txt"))
        await #expect(throws: HostUnavailable.self) { try await fs.read(s.url("a.txt"), limit: nil) }
        await #expect(throws: HostUnavailable.self) { try await fs.write(Data(), to: s.url("b.txt"), mode: nil) }
        await #expect(throws: HostUnavailable.self) { try await fs.list(s.root) }
        await #expect(throws: HostUnavailable.self) {
            try await fs.replaceAtomically(Data("x".utf8), at: s.url("a.txt"), unlessMovedFrom: nil)
        }
        let run = await s.host.processes.run(URL.hostPath("/bin/echo"), [], cwd: s.root, stdin: nil, environment: nil,
                                             terminateAfter: 5, killAfter: 6)
        #expect(run.status == -1)
        let search = await collect(s.host.search(root: s.root, query: SearchQuery(text: "a"), paths: ["a.txt"], exclude: [],
                                                 indexTruncated: false, maxResults: 10))
        #expect(search.finished == nil)
        await s.shutdown()
    }

    @Test func aWatchSurvivesReplacingTheLink() async throws {
        let client = UUID()
        let s = try await HostSubject.make(.remote, clientID: client)
        let remote = try #require(s.remote), ssh = try #require(s.ssh), first = try #require(s.link)
        let log = ChangeLog(s.host.changes(root: s.root).changes())
        var n = 0
        #expect(await eventually(15) {
            n += 1
            if n % 25 == 1 { try? s.write("first.txt", "\(n)\n") }
            return log.paths.contains(s.root.path + "/first.txt")
        })
        try await ssh.killLink(first)
        // Changed while the link is down: the host's watch keeps recording, and the resume replays it.
        try s.write("during.txt", "down\n")
        try await Task.sleep(for: .milliseconds(500))
        let second = try await ssh.open(clientID: client, name: "Test Mac")
        try await remote.replace(link: second)
        #expect(await eventually(15) { log.paths.contains(s.root.path + "/during.txt") || log.paths.contains(s.root.path + "/") },
                "\(log.all)")
        #expect(await s.host.fs.kind(s.url("first.txt")) == .file)
        n = 0
        #expect(await eventually(15) {
            n += 1
            if n % 25 == 1 { try? s.write("second.txt", "\(n)\n") }
            return log.paths.contains(s.root.path + "/second.txt")
        }, "\(log.all)")
        log.stop()
        await second.close()
        await s.shutdown()
    }

    @Test func aTakeoverIsPublishedLiveAndOnReconnect() async throws {
        #if canImport(OSLog)
        let logStart = Date()
        #endif
        let idA = UUID()
        let s = try await HostSubject.make(.remote, clientID: idA, name: "Mac A")
        let remote = try #require(s.remote), ssh = try #require(s.ssh)
        let owners = OwnerLog(remote.takenOver)
        let log = ChangeLog(s.host.changes(root: s.root).changes())
        // Live: Mac B opens the project while A is connected.
        let b = try await ssh.open(clientID: UUID(), name: "Mac B")
        let hostB = RemoteHost(target: try ssh.target, link: b)
        #expect(try await hostB.attach(root: s.root) == "Mac A")
        #expect(await eventually { owners.names == ["Mac B"] }, "\(owners.names)")
        await #expect(throws: HostAccessError.self) { try await s.host.fs.write(Data("x".utf8), to: s.url("x.txt"), mode: nil) }
        // A takes it back ("Reopen here"), then loses its link; B takes it over meanwhile.
        #expect(try await remote.attach(root: s.root) == "Mac B")
        try await ssh.killLink(try #require(s.link))
        #expect(try await hostB.attach(root: s.root) == "Mac A")
        // A reconnects as itself: the re-attach (no takeover) is refused, and B's name is published.
        let reconnect = try await ssh.open(clientID: idA, name: "Mac A")
        try await remote.replace(link: reconnect)
        #expect(await eventually { owners.names == ["Mac B", "Mac B"] }, "\(owners.names)")
        #if canImport(OSLog)  // the unified log is macOS-only
        // The refused re-attach is logged at notice, with the other Mac's name private.
        let logged = try await RemoteLoggingTests.waitForEntries(since: logStart) {
            RemoteLoggingTests.has($0, category: "remote", "project taken over by", level: .notice)
        }
        let taken = logged.filter { $0.category == "remote" && $0.composedMessage.contains("project taken over by") }
        #expect(!taken.isEmpty, "no taken-over notice")
        if !taken.contains(where: { $0.composedMessage.contains("Mac B") }) {  // else private data is enabled: not observable
            #expect(taken.allSatisfy { $0.composedMessage.contains("<private>") })
        }
        #endif
        // "Reopen here": the takeover succeeds and the watch the reconnect left stopped resumes.
        #expect(try await remote.attach(root: s.root) == "Mac B")
        var n = 0
        #expect(await eventually(15) {
            n += 1
            if n % 25 == 1 { try? s.write("after.txt", "\(n)\n") }
            return log.paths.contains(s.root.path + "/after.txt")
        }, "\(log.all)")
        log.stop()
        owners.stop()
        await reconnect.close()
        await b.close()
        await s.shutdown()
    }

    @Test func aTakeoverReachesEverySpellingOfTheRoot() async throws {
        let s = try await HostSubject.make(.remote, clientID: UUID(), name: "Mac A")
        let remote = try #require(s.remote), ssh = try #require(s.ssh)
        // A second window opened the same folder through a symlink, and the newest attach used the plain spelling,
        // which is the one the host's notice names.
        let link = s.outside.file("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: s.real)
        #expect(try await remote.attach(root: link) == nil)
        #expect(try await remote.attach(root: s.root) == nil)
        #expect(remote.owns(root: link) && remote.owns(root: s.root))
        let owners = OwnerLog(remote.takenOver)
        let b = try await ssh.open(clientID: UUID(), name: "Mac B")
        let hostB = RemoteHost(target: try ssh.target, link: b)
        #expect(try await hostB.attach(root: s.root) == "Mac A")
        #expect(await eventually { owners.names == ["Mac B"] }, "\(owners.names)")
        #expect(!remote.owns(root: s.root))
        #expect(!remote.owns(root: link), "the window that opened the project through the link hears of the takeover too")
        owners.stop()
        await b.close()
        await s.shutdown()
    }

    @Test func cancellingTheCallerCancelsTheRunOnTheHost() async throws {
        let s = try await HostSubject.make(.remote)
        let marker = s.disk("ended")
        let processes = s.host.processes, root = s.root
        let started = ContinuousClock.now
        let task = Task {
            await processes.run(URL.hostPath("/bin/sh"), ["-c", "trap 'echo term > \(marker.path); exit 0' TERM; sleep 30 & wait"],
                                cwd: root, stdin: nil, environment: nil, terminateAfter: 60, killAfter: 70)
        }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        _ = await task.value
        #expect(ContinuousClock.now - started < .seconds(10))
        // The host ended the child (SIGTERM), not just the client's wait.
        #expect(await eventually { FileManager.default.fileExists(atPath: marker.path) })
        await s.shutdown()
    }

    @Test func heldWatchCallsCannotStarveOtherCalls() async throws {
        let s = try await HostSubject.make(.remote)
        try s.write("a.txt", "a\n")
        let remote = try #require(s.remote)
        remote.stallWatchCalls(true)
        // More watches than the watch cap; every start stalls holding its slot.
        let logs = (0..<12).map { _ in ChangeLog(s.host.changes(root: s.root).changes()) }
        try await Task.sleep(for: .milliseconds(500))
        let started = ContinuousClock.now
        #expect(await s.host.fs.kind(s.url("a.txt")) == .file)
        #expect(ContinuousClock.now - started < .seconds(5), "a normal call waited behind held watch calls")
        #expect(RemoteHost.maxWatchCalls == 8)
        #expect((8...9).contains(remote.requestPeak), "stalled watch calls held \(remote.requestPeak) main slots, not the cap of 8")
        remote.stallWatchCalls(false)
        for log in logs { log.stop() }
        await s.shutdown()
    }

    @Test func manyConcurrentCallsStayUnderTheOutstandingBound() async throws {
        let s = try await HostSubject.make(.remote)
        try s.write("a.txt", "a\n")
        let fs = s.host.fs, url = s.url("a.txt")
        let kinds = await withTaskGroup(of: HostPathKind.self) { group in
            for _ in 0..<300 { group.addTask { await fs.kind(url) } }
            var all: [HostPathKind] = []
            for await kind in group { all.append(kind) }
            return all
        }
        #expect(kinds.count == 300 && kinds.allSatisfy { $0 == .file })
        let remote = try #require(s.remote)
        #expect(remote.requestPeak <= RemoteHost.maxOutstanding && RemoteHost.maxOutstanding == 47)
        #expect(remote.requestPeak > 1, "the calls never overlapped")
        await s.shutdown()
    }

    @Test func storeKeyIsTheDaemonsKey() {
        for root in ["/home/me/proj", "/home/me/proj/", "/home/me/./x/../proj", "//home//me/proj"] {
            #expect(ProjectStoreKey.of(root: root) == Projects.storeKey(Projects.normalize(root)))
            #expect(ProjectStoreKey.of(root: root) == ProjectStoreKey.of(root: "/home/me/proj"))
        }
        #expect(ProjectStoreKey.of(root: "/a").count == 16)
    }

    @Test func requestGateBoundsAndCancels() async throws {
        let gate = RequestGate(capacity: 2)
        try await gate.acquire()
        try await gate.acquire()
        #expect(gate.free == 0)
        let waiting = Task { try await gate.acquire() }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        let next = Task { try await gate.acquire(); return true }
        try await Task.sleep(for: .milliseconds(50))
        gate.release()
        #expect(try await next.value)
        gate.release()
        gate.release()
        #expect(gate.free == 2)
    }

    @Test func watchBatchesMapUnderTheCallersRootAndDropReplays() async throws {
        let watch = RemoteWatch(root: "/p", host: nil)
        watch.adopt(id: 7, epoch: 1, resolvedRoot: "/private/p", fresh: true, generation: 1)
        watch.deliver(.init(watchID: 7, seq: 1, paths: ["/private/p/a.txt", "/private/p/dir/"]))
        watch.deliver(.init(watchID: 7, seq: 1, paths: ["/private/p/dup.txt"]))       // a replay: dropped
        watch.deliver(.init(watchID: 8, seq: 2, paths: ["/private/p/other.txt"]))     // another watch: dropped
        #expect(await watch.next() == ["/p/a.txt", "/p/dir/"])
        watch.deliver(.init(watchID: 7, seq: 3, paths: ["/private/p/b.txt"]))
        watch.deliver(.init(watchID: 7, seq: 2, paths: ["/private/p/late.txt"]))      // out of order, below the cursor
        watch.deliver(.init(watchID: 7, seq: 4, paths: ["/private/p/"]))              // a rescan supersedes what is pending
        #expect(await watch.next() == ["/p/"])
        #expect(watch.resumePoint! == (7, 1, 4))
        // A fresh watch (resumed: false): its seq 1 rescan is taken, the cursor starts over.
        watch.adopt(id: 9, epoch: 2, resolvedRoot: nil, fresh: true, generation: 2)
        watch.deliver(.init(watchID: 9, seq: 1, paths: ["/private/p/"]))
        #expect(await watch.next() == ["/p/"])
        // Too much pending collapses to one rescan.
        let many = (0..<25_000).map { "/private/p/" + String(repeating: "x", count: 40) + "\($0)" }  // over the 1 MiB cap
        watch.deliver(.init(watchID: 9, seq: 2, paths: many))
        #expect(await watch.next() == ["/p/"])
        watch.finish()
        #expect(await watch.next() == nil)
    }

    @Test func aGapInTheSeqsIsARescan() async {
        let watch = RemoteWatch(root: "/p", host: nil)
        watch.adopt(id: 1, epoch: 1, resolvedRoot: "/r", fresh: true, generation: 1)
        watch.deliver(.init(watchID: 1, seq: 1, paths: ["/r/a"]))
        #expect(await watch.next() == ["/p/a"])
        watch.deliver(.init(watchID: 1, seq: 3, paths: ["/r/c"]))   // seq 2 never came
        #expect(await watch.next() == ["/p/"])
        watch.deliver(.init(watchID: 1, seq: 4, paths: ["/r/d"]))
        #expect(await watch.next() == ["/p/d"])
        // A fresh watch whose first batch is not seq 1 lost its start too.
        watch.adopt(id: 2, epoch: 2, resolvedRoot: nil, fresh: true, generation: 2)
        watch.deliver(.init(watchID: 2, seq: 2, paths: ["/r/e"]))
        #expect(await watch.next() == ["/p/"])
    }

    @Test func aWatchRunsOncePerLinkAndAFailureMeansARescan() async {
        let watch = RemoteWatch(root: "/p", host: nil)
        #expect(watch.claimRun(generation: 1))
        #expect(!watch.claimRun(generation: 1), "a second loop on the same link while the first runs")
        watch.runEnded(generation: 1)
        #expect(watch.claimRun(generation: 1), "after the loop gave up, the link may run it again")
        #expect(!watch.takeMissed())
        watch.markMissed()
        #expect(watch.takeMissed() && !watch.takeMissed())
        watch.adopt(id: 5, epoch: 1, resolvedRoot: "/r", fresh: true, generation: 1)
        #expect(!watch.claimRun(generation: 1), "already running there")
        #expect(watch.claimRun(generation: 2), "a new link runs it")
        watch.finish()
        #expect(!watch.claimRun(generation: 3), "a finished stream is never run again")
    }

    @Test func orphansAreBoundedByBytesPerIDAndInTotal() {
        typealias Store = OrphanStore<Int>
        var store = Store()
        // Up to the per-id bound everything is kept.
        for i in 0..<1024 { store.add(i, id: 1, seq: UInt64(i + 1), bytes: Store.perIDBytes / 1024) }
        guard case .items(let items)? = store.take(1) else { Issue.record("not items"); return }
        #expect(items.count == 1024)
        #expect(store.heldBytes == 0)
        // One byte more overflows the id, and the newest seq is kept.
        for i in 0...1024 { store.add(i, id: 2, seq: UInt64(i + 1), bytes: Store.perIDBytes / 1024) }
        guard case .overflowed(let last)? = store.take(2) else { Issue.record("not overflowed"); return }
        #expect(last == 1025)
        // Past the total, the oldest ids go first, remembered as overflowed.
        let ids = UInt64(Store.totalBytes / Store.perIDBytes) + 1
        for id in 10..<(10 + ids) { store.add(0, id: id, seq: 7, bytes: Store.perIDBytes) }
        #expect(store.heldBytes <= Store.totalBytes)
        guard case .overflowed(let evicted)? = store.take(10) else { Issue.record("evicted id not remembered"); return }
        #expect(evicted == 7)
        guard case .items? = store.take(10 + ids - 1) else { Issue.record("newest id lost"); return }
        #expect(store.take(10) == nil)
    }

    @Test func aSearchStreamIsBounded() {
        #expect(RemoteHost.maxSearchBatches == SearchLimits().maxFiles + 2)
        let (stream, continuation) = AsyncStream<SearchBatch>.makeStream(bufferingPolicy: .bufferingOldest(2))
        let search = RemoteSearch(continuation: continuation)
        defer { withExtendedLifetime(stream) {} }
        #expect(search.offer(SearchBatch(files: [])))
        #expect(search.offer(SearchBatch(files: [])))
        #expect(!search.offer(SearchBatch(files: [])), "a full buffer reports the drop, so the host ends the search")
    }

    /// A consumer cancelled while batches arrive: the runtime runs the stream's cancellation handler while it holds the
    /// consumer task's status lock, and `notified` resumes that task's continuation while holding the host's lock. The handler
    /// must therefore not wait for the host's lock (it hung a Linux run for good: each side waited for the other's lock).
    @Test func cancellingAWatchConsumerWhileBatchesArriveDoesNotDeadlock() async throws {
        let s = try await HostSubject.make(.remote)
        let remote = try #require(s.remote)
        let real = try #require(s.real.path.removingPercentEncoding)
        let finished = FlagBox()
        let worker = Task.detached {
            for round in 0 ..< 400 {
                let id = UInt64(7000 + round)
                let watch = RemoteWatch(root: s.root.path, host: remote)
                remote.register(watch)
                remote.adoptForTests(watch, id: id, epoch: 1, resolvedRoot: real, fresh: true)
                let lease = WatchLease { [weak remote] in remote?.stop(watch) }
                let stream = RemoteChanges.stream(of: watch, lease: lease)
                let consumer = Task { for await _ in stream {} }
                let feeder = Task.detached {
                    for seq in 1 ... 30 {
                        let batch = HostRPC.WatchBatch(watchID: id, seq: UInt64(seq), paths: [real + "/f\(seq)"])
                        guard let value = try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(batch)) else { continue }
                        remote.notified(HostRPC.Notification.watchBatch.rawValue, value, generation: remote.currentGeneration)
                    }
                }
                if round % 2 == 0 { await Task.yield() }
                consumer.cancel()
                await feeder.value
                await consumer.value
            }
            finished.set()
        }
        // A deadlock never ends: the loop's own time is far below this.
        #expect(await eventually(60) { finished.isSet }, "the consumer cancellation and the batch delivery blocked each other")
        if finished.isSet { await worker.value }
        await s.shutdown()
    }

    /// The same cycle in `search`: the stream's `onTermination` (run from the cancelled consumer's cancellation handler, under
    /// its status lock) took the host's lock, which `notified` holds while a yielded batch resumes that consumer.
    @Test func cancellingASearchConsumerWhileBatchesArriveDoesNotDeadlock() async throws {
        let s = try await HostSubject.make(.remote)
        let remote = try #require(s.remote)
        let finished = FlagBox()
        let worker = Task.detached {
            for round in 0 ..< 400 {
                let id = UInt64(9000 + round)
                let stream = remote.routedSearchStreamForTests(id: id)
                let consumer = Task { for await _ in stream {} }
                let feeder = Task.detached {
                    for _ in 1 ... 30 {
                        let message = HostRPC.SearchBatchMessage(searchID: id, batch: SearchBatch(files: []))
                        guard let value = try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(message)) else { continue }
                        remote.notified(HostRPC.Notification.searchBatch.rawValue, value, generation: remote.currentGeneration)
                    }
                }
                if round % 2 == 0 { await Task.yield() }
                consumer.cancel()
                await feeder.value
                await consumer.value
            }
            finished.set()
        }
        #expect(await eventually(60) { finished.isSet }, "the consumer cancellation and the batch delivery blocked each other")
        if finished.isSet { await worker.value }
        await s.shutdown()
    }

    @Test func earlyBatchesAreHandedOverInOrderAndOverflowIsARescan() async throws {
        let s = try await HostSubject.make(.remote)
        let remote = try #require(s.remote)
        let real = try #require(s.real.path.removingPercentEncoding)
        func inject(_ batch: HostRPC.WatchBatch) throws {
            let value = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(batch))
            remote.notified(HostRPC.Notification.watchBatch.rawValue, value, generation: remote.currentGeneration)
        }
        // Seqs 1 and 2 arrive before the start reply is processed, seq 3 right after: nothing is lost, nothing reordered.
        let watch = RemoteWatch(root: s.root.path, host: remote)
        remote.register(watch)
        try inject(.init(watchID: 900, seq: 1, paths: [real + "/one"]))
        try inject(.init(watchID: 900, seq: 2, paths: [real + "/two"]))
        remote.adoptForTests(watch, id: 900, epoch: 1, resolvedRoot: real, fresh: true)
        try inject(.init(watchID: 900, seq: 3, paths: [real + "/three"]))
        #expect(await watch.next() == ["one", "two", "three"].map { s.root.path + "/" + $0 })
        remote.stop(watch)
        // A replay of nearly 1 MiB (the daemon's ring) right after a resume: all of it is delivered, no rescan.
        let replayed = RemoteWatch(root: s.root.path, host: remote)
        remote.register(replayed)
        let long = String(repeating: "r", count: 1000)
        let replay = (1...850).map { HostRPC.WatchBatch(watchID: 902, seq: UInt64($0), paths: [real + "/\(long)\($0)"]) }
        #expect(replay.reduce(0) { $0 + $1.orphanBytes } < OrphanStore<HostRPC.WatchBatch>.perIDBytes)
        for batch in replay { try inject(batch) }
        remote.adoptForTests(replayed, id: 902, epoch: 1, resolvedRoot: real, fresh: true)
        let got = await replayed.next()
        #expect(got?.count == 850 && got?.first == s.root.path + "/\(long)1", "a rescan or a loss: \(got?.prefix(2) ?? [])")
        remote.stop(replayed)
        // More early batches than an id may hold: the watch rescans once, then carries on from the newest seq.
        let flooded = RemoteWatch(root: s.root.path, host: remote)
        remote.register(flooded)
        let count = 1100
        for seq in 1...count { try inject(.init(watchID: 901, seq: UInt64(seq), paths: [real + "/\(long)\(seq)"])) }
        remote.adoptForTests(flooded, id: 901, epoch: 1, resolvedRoot: real, fresh: true)
        #expect(await flooded.next() == [s.root.path + "/"])
        try inject(.init(watchID: 901, seq: UInt64(count + 1), paths: [real + "/after"]))
        #expect(await flooded.next() == [s.root.path + "/after"])
        remote.stop(flooded)
        await s.shutdown()
    }

    @Test func aConsumerThatLeavesItsLoopStopsTheWatch() async throws {
        let s = try await HostSubject.make(.remote)
        let remote = try #require(s.remote)
        let host = s.host, root = s.root
        // The consumer takes one batch and leaves its loop: no cancellation, the stream is simply released.
        let consumer = Task {
            let stream = host.changes(root: root).changes()
            for await _ in stream { break }
        }
        #expect(await eventually { remote.watchCount == 1 })
        var n = 0
        let left = await eventually(15) {
            n += 1
            if n % 25 == 1 { try? s.write("x.txt", "\(n)\n") }
            return remote.watchCount == 0
        }
        #expect(left)
        await consumer.value
        #expect(await eventually { remote.watchCount == 0 }, "the watch outlived its consumer")
        await s.shutdown()
    }

    @Test func replaceEndsCallsStillWaitingOnTheOldLink() async throws {
        let client = UUID()
        let s = try await HostSubject.make(.remote, clientID: client)
        let remote = try #require(s.remote), ssh = try #require(s.ssh)
        let root = s.root.path
        // A call that would wait 30 s on the old link, which stays up (nothing ended it).
        let pending = Task { () -> (any Error)? in
            let params = HostRPC.RunParams(executable: "/bin/sleep", args: HostRPC.Listing(inline: ["30"]), cwd: root,
                                           terminateAfter: 60, killAfter: 70)
            do { let _: HostRPC.RunResult = try await remote.call(.run, params, timeout: .seconds(90)); return nil } catch { return error }
        }
        try await Task.sleep(for: .milliseconds(500))
        let second = try await ssh.open(clientID: client, name: "Test Mac")
        let started = ContinuousClock.now
        try await remote.replace(link: second)
        let error = await pending.value
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(error is HostUnavailable, "\(String(describing: error))")
        #expect(await s.host.fs.kind(s.url(".")) == .directory, "the new link serves calls")
        // Never reuse a link: the retired one, the current one and an ended one are refused, and nothing changes.
        await #expect(throws: HostUnavailable.self) { try await remote.replace(link: try #require(s.link)) }
        await #expect(throws: HostUnavailable.self) { try await remote.replace(link: second) }
        let ended = try await ssh.open(clientID: client, name: "Test Mac")
        await ended.close()
        await #expect(throws: HostUnavailable.self) { try await remote.replace(link: ended) }
        #expect(await s.host.fs.kind(s.url(".")) == .directory)
        await second.close()
        await s.shutdown()
    }

    @Test func startFailureOnLiveLinkRetriesWithBackoff() async throws {
        let delays: [Duration] = [.milliseconds(100), .milliseconds(200), .milliseconds(400)]
        let s = try await HostSubject.make(.remote, watchRetryDelays: delays)
        let remote = try #require(s.remote)
        remote.failNextWatchCalls(4)
        let log = ChangeLog(s.host.changes(root: s.root).changes())
        // Four failures, then the fifth attempt starts it: waits of 100, 200, 400 and 400 ms (the last delay repeats).
        #expect(await eventually(15) { remote.watchAttemptTimes.count >= 5 && remote.watchCount == 1 })
        let times = remote.watchAttemptTimes
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
        for (gap, expected) in zip(gaps, [100, 200, 400, 400]) {
            #expect(gap >= .milliseconds(expected), "gaps \(gaps)")
        }
        // The stream never ended: it hands out a rescan first (changes may have been missed), then live batches.
        #expect(await eventually(15) { log.all.first == [s.root.path + "/"] }, "\(log.all)")
        var n = 0
        #expect(await eventually(15) {
            n += 1
            if n % 25 == 1 { try? s.write("live.txt", "\(n)\n") }
            return log.paths.contains(s.root.path + "/live.txt")
        })
        #expect(remote.watchAttemptTimes.count == 5, "no attempt after it started")
        log.stop()
        await s.shutdown()
    }

    @Test func aFullRingOfMultiPathBatchesReplaysWithoutARescan() async throws {
        let s = try await HostSubject.make(.remote)
        let remote = try #require(s.remote)
        let real = try #require(s.real.path.removingPercentEncoding)
        // Fill a ring exactly as the daemon does (`ringPayload`), with batches of about 128 KiB of ~60-byte paths, until it
        // starts evicting: what it still holds is a full ring's replay.
        var ring = ReplayRing(byteCap: HostRPC.watchRingCap)
        var seq: UInt64 = 0
        while true {
            seq += 1
            let paths = (0..<1400).map { real + "/f\(seq)-\($0)" }
            let before = ring.byteCount
            ring.append(try HostRPC.WatchBatch(watchID: 950, seq: seq, paths: paths).ringPayload())
            if ring.byteCount <= before { break }  // it evicted: full
        }
        guard case .gapTooLarge(let oldest) = ring.resume(after: 0),
              case .items(let kept) = ring.resume(after: oldest - 1) else { Issue.record("no full ring"); return }
        try await replay(kept, s: s, remote: remote, real: real)
    }

    private func replay(_ entries: [ReplayResume.Entry], s: HostSubject, remote: RemoteHost, real: String) async throws {
        let batches = try entries.map { try JSONDecoder().decode(HostRPC.WatchBatch.self, from: $0.payload) }
        #expect(batches.count >= 6)
        #expect(batches.reduce(0) { $0 + $1.ringCost } <= HostRPC.watchRingCap)
        #expect(batches.reduce(0) { $0 + $1.ringCost } > HostRPC.watchRingCap - 200_000, "not a full ring")
        // The watch has delivered everything before the replay (its cursor sits just below the first replayed seq).
        let watch = RemoteWatch(root: s.root.path, host: remote)
        let first = try #require(batches.first?.seq)
        watch.adopt(id: 950, epoch: 1, resolvedRoot: real, fresh: true, generation: 0)
        watch.deliver(.init(watchID: 950, seq: first - 1, paths: [real + "/before"]))
        _ = await watch.next()
        remote.register(watch)
        for batch in batches {
            let value = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(batch))
            remote.notified(HostRPC.Notification.watchBatch.rawValue, value, generation: remote.currentGeneration)
        }
        remote.adoptForTests(watch, id: 950, epoch: 1, resolvedRoot: real, fresh: false)
        let got = try #require(await watch.next())
        #expect(got != [s.root.path + "/"], "the replay became a rescan")
        #expect(got.count == batches.reduce(0) { $0 + $1.paths.count })
        remote.stop(watch)
        await s.shutdown()
    }

    @Test func attachFailureOnLiveLinkParksAndRecovers() async throws {
        let client = UUID()
        let s = try await HostSubject.make(.remote, clientID: client, watchRetryDelays: [.milliseconds(200)])
        let remote = try #require(s.remote), ssh = try #require(s.ssh), first = try #require(s.link)
        let log = ChangeLog(s.host.changes(root: s.root).changes())
        var n = 0
        #expect(await eventually(15) {
            n += 1
            if n % 25 == 1 { try? s.write("one.txt", "\(n)\n") }
            return log.paths.contains(s.root.path + "/one.txt")
        })
        try await ssh.killLink(first)
        // The re-attach of the root fails three times on the new (live) link: the watch waits, then runs with a rescan.
        remote.failNextReattaches(3)
        let second = try await ssh.open(clientID: client, name: "Test Mac")
        let before = log.all.count
        try await remote.replace(link: second)
        #expect(await eventually(15) { log.all.dropFirst(before).contains([s.root.path + "/"]) }, "\(log.all)")
        n = 0
        #expect(await eventually(15) {
            n += 1
            if n % 25 == 1 { try? s.write("two.txt", "\(n)\n") }
            return log.paths.contains(s.root.path + "/two.txt")
        }, "\(log.all)")
        try await s.host.fs.write(Data("x".utf8), to: s.url("written.txt"), mode: nil)  // attached again: writes work
        log.stop()
        await second.close()
        await s.shutdown()
    }

    /// A6: a re-attach that succeeds on a retry runs the reattach hook (a window's while-away import) BEFORE it publishes `reattached`
    /// (which brings the window online and starts its outside re-sync), as the first attempt's path does.
    @Test func aRetriedReattachRunsTheHookBeforePublishingReattached() async throws {
        let client = UUID()
        let s = try await HostSubject.make(.remote, clientID: client, watchRetryDelays: [.milliseconds(50)])
        let remote = try #require(s.remote), ssh = try #require(s.ssh), first = try #require(s.link)
        let state = ReattachOrder()
        let published = remote.reattached
        let listener = Task { for await _ in published { state.note("published") } }
        remote.onReattached { _ in
            state.note("hook-start")
            // Held until the test has looked: a publish before the hook shows by now.
            while !state.released { try? await Task.sleep(for: .milliseconds(10)) }
            state.note("hook-end")
        }
        try await ssh.killLink(first)
        remote.failNextReattaches(1)  // the first attempt fails, so the root is attached by the retry loop
        let second = try await ssh.open(clientID: client, name: "Test Mac")
        try await remote.replace(link: second)
        #expect(await eventually { state.events.contains("hook-start") }, "the retry never ran the hook: \(state.events)")
        // Bounded look at what is published while the hook is held: it must be nothing.
        let early = await eventually(0.5) { state.events.contains("published") }
        #expect(!early, "reattached was published before the hook ran: \(state.events)")
        state.release()
        #expect(await eventually { state.events.contains("published") }, "\(state.events)")
        #expect(state.events == ["hook-start", "hook-end", "published"], "\(state.events)")
        listener.cancel()
        remote.onReattached(nil)
        await second.close()
        await s.shutdown()
    }

    @Test func aConsumerThatLeavesEndsItsRetryLoopAtOnce() async throws {
        let s = try await HostSubject.make(.remote, watchRetryDelays: [.seconds(600)])
        let remote = try #require(s.remote)
        remote.failNextWatchCalls(1000)
        let host = s.host, root = s.root
        let consumer = Task { for await _ in host.changes(root: root).changes() {} }
        #expect(await eventually { remote.retryLoopCount == 1 })
        consumer.cancel()
        _ = await consumer.value
        #expect(await eventually(2) { remote.retryLoopCount == 0 && remote.watchCount == 0 })
        await s.shutdown()
    }

    @Test func aTakeoverParksRetryingWatchesUntilReopenHere() async throws {
        let s = try await HostSubject.make(.remote, name: "Mac A", watchRetryDelays: [.milliseconds(100)])
        let remote = try #require(s.remote), ssh = try #require(s.ssh)
        remote.failNextWatchCalls(1000)
        let log = ChangeLog(s.host.changes(root: s.root).changes())
        #expect(await eventually { remote.watchAttemptTimes.count >= 2 })
        let b = try await ssh.open(clientID: UUID(), name: "Mac B")
        let hostB = RemoteHost(target: try ssh.target, link: b)
        _ = try await hostB.attach(root: s.root)
        #expect(await eventually { remote.retryLoopCount == 0 }, "still retrying while taken over")
        let attempts = remote.watchAttemptTimes.count
        try await Task.sleep(for: .milliseconds(500))
        #expect(remote.watchAttemptTimes.count == attempts)
        // "Reopen here": the watch runs at once, with a rescan.
        remote.failNextWatchCalls(0)
        #expect(try await remote.attach(root: s.root) == "Mac B")
        #expect(await eventually(15) { log.all.first == [s.root.path + "/"] }, "\(log.all)")
        log.stop()
        await b.close()
        await s.shutdown()
    }

    @Test func stalledStartParksAndRecoversAfterReplace() async throws {
        let client = UUID()
        // The second wait is long: only `replace` gets the watch going again.
        let s = try await HostSubject.make(.remote, clientID: client, watchRetryDelays: [.milliseconds(100), .seconds(600)])
        let remote = try #require(s.remote), ssh = try #require(s.ssh)
        remote.failNextWatchCalls(2)
        let log = ChangeLog(s.host.changes(root: s.root).changes())
        #expect(await eventually { remote.watchAttemptTimes.count == 2 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(remote.watchCount == 1, "parked, still registered")
        #expect(log.all.isEmpty)
        let second = try await ssh.open(clientID: client, name: "Test Mac")
        try await remote.replace(link: second)
        #expect(await eventually(15) { log.all.first == [s.root.path + "/"] }, "\(log.all)")
        var n = 0
        #expect(await eventually(15) {
            n += 1
            if n % 25 == 1 { try? s.write("back.txt", "\(n)\n") }
            return log.paths.contains(s.root.path + "/back.txt")
        }, "\(log.all)")
        log.stop()
        await second.close()
        await s.shutdown()
    }
}

/// Collects a `takenOver` stream.
final class OwnerLog: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    private var task: Task<Void, Never>?
    init(_ stream: AsyncStream<String>) {
        task = Task { [weak self] in for await name in stream { self?.lock.withLock { self?.all.append(name) } } }
    }
    var names: [String] { lock.withLock { all } }
    func stop() { task?.cancel() }
}

/// The order in which a hook and a subscriber saw a re-attach (`aRetriedReattachRunsTheHookBeforePublishingReattached`).
private final class ReattachOrder: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var open = false
    var events: [String] { lock.withLock { log } }
    var released: Bool { lock.withLock { open } }
    func note(_ event: String) { lock.withLock { log.append(event) } }
    func release() { lock.withLock { open = true } }
}

/// A flag a detached task sets and a test polls.
private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
