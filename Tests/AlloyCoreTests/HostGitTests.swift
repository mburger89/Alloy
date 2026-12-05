@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// A host whose git runs are scripted; everything else is this Mac.
private struct ScriptedGitHost: ProjectHost {
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [HostRun]
        private(set) var calls = 0
        init(_ results: [HostRun]) { self.results = results }
        func next() -> HostRun {
            lock.withLock { calls += 1; return results.count > 1 ? results.removeFirst() : results[0] }
        }
    }
    struct Processes: HostProcesses {
        let script: Script
        let inner = LocalProcesses()
        var isLocal: Bool { inner.isLocal }
        var home: URL { inner.home }
        func loginPATH() async -> String? { await inner.loginPATH() }
        func locate(_ name: String, override: String?, extraDirectories: [URL]) async -> URL? {
            await inner.locate(name, override: override, extraDirectories: extraDirectories)
        }
        func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
                 terminateAfter: Double, killAfter: Double) async -> HostRun {
            await inner.run(executable, args, cwd: cwd, stdin: stdin, environment: environment,
                            terminateAfter: terminateAfter, killAfter: killAfter)
        }
        func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool,
                 terminateAfter: Double, killAfter: Double) async -> HostRun { script.next() }
    }
    let script: Script
    private let local = LocalHost()
    var id: HostID { local.id }
    var fs: any HostFileSystem { local.fs }
    var processes: any HostProcesses { Processes(script: script) }
    func changes(root: URL) -> any FileChangeSource { local.changes(root: root) }
    func projectStore(root: URL, appSupport: URL) -> URL { local.projectStore(root: root, appSupport: appSupport) }
    func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                maxResults: Int) -> AsyncStream<SearchBatch> {
        local.search(root: root, query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated, maxResults: maxResults)
    }
}

/// A tripwire host whose `realpath` waits at a gate and answers with a directory outside the project.
private struct SlowRealpathHost: ProjectHost {
    struct FS: HostFileSystem {
        let inner: any HostFileSystem
        let gate: TestGate
        var isLocal: Bool { inner.isLocal }
        func readForEditing(_ url: URL, limit: Int) async -> EditorFileRead { await inner.readForEditing(url, limit: limit) }
        func read(_ url: URL, limit: Int?) async throws -> Data { try await inner.read(url, limit: limit) }
        func readBytes(_ url: URL, limit: Int) async throws -> [UInt8]? { try await inner.readBytes(url, limit: limit) }
        func existingFiles(_ relative: [String], under root: URL) async -> [String] { await inner.existingFiles(relative, under: root) }
        func walkFiles(under root: URL, skipping: Set<String>, maxPaths: Int) async -> (paths: [String], truncated: Bool) {
            await inner.walkFiles(under: root, skipping: skipping, maxPaths: maxPaths)
        }
        func stamp(_ url: URL) async -> FileStamp? { await inner.stamp(url) }
        func lstamp(_ url: URL) async -> FileStamp? { await inner.lstamp(url) }
        func replaceAtomically(_ data: Data, at url: URL, unlessMovedFrom expected: FileStamp?) async throws -> ReplaceOutcome {
            try await inner.replaceAtomically(data, at: url, unlessMovedFrom: expected)
        }
        func write(_ data: Data, to url: URL, mode: Int?) async throws { try await inner.write(data, to: url, mode: mode) }
        func append(_ data: Data, to url: URL, mode: Int) async throws { try await inner.append(data, to: url, mode: mode) }
        func list(_ dir: URL) async throws -> [HostDirEntry] { try await inner.list(dir) }
        func kind(_ url: URL) async -> HostPathKind { await inner.kind(url) }
        func isExecutable(_ url: URL) async -> Bool { await inner.isExecutable(url) }
        func remove(_ url: URL) async throws { try await inner.remove(url) }
        func move(_ from: URL, to: URL) async throws { try await inner.move(from, to: to) }
        func createDirectory(_ url: URL) async throws { try await inner.createDirectory(url) }
        func realpath(_ url: URL) async -> URL {
            await gate.hold()
            return URL(fileURLWithPath: "/alloy-remote-test/elsewhere/gitdir")
        }
    }
    let inner: TranslatingHost
    let gate: TestGate
    var id: HostID { inner.id }
    var fs: any HostFileSystem { FS(inner: inner.fs, gate: gate) }
    var processes: any HostProcesses { inner.processes }
    func changes(root: URL) -> any FileChangeSource { inner.changes(root: root) }
    func projectStore(root: URL, appSupport: URL) -> URL { inner.projectStore(root: root, appSupport: appSupport) }
    func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                maxResults: Int) -> AsyncStream<SearchBatch> {
        inner.search(root: root, query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated, maxResults: maxResults)
    }
}

@Suite struct HostGitTests {
    private func repo(_ files: [String: String] = ["a.txt": "one\n"], commit: Bool = true) throws
        -> (host: TranslatingHost, virtual: URL, real: URL) {
        let (host, virtual, real) = TranslatingHost.make()
        try git(real, "init", "-q", "-b", "main")
        for (name, text) in files { try text.write(to: real.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        if commit { try git(real, "add", "-A"); try git(real, "commit", "-q", "-m", "init") }
        return (host, virtual, real)
    }

    @Test func statusThroughHost() async throws {
        let (host, virtual, real) = try repo()
        try "changed\n".write(to: real.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "n\n".write(to: real.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        let service = GitService(root: virtual, clock: ManualClock(), host: host)
        await service.refreshNow()
        let status = try #require(await service.status)
        #expect(await service.state == .ready)
        #expect(status.branch == "main")
        #expect(status.entries["a.txt"]?.display == .modified)
        #expect(status.entries["new.txt"]?.display == .untracked)
    }

    @Test func branchNameThroughHost() async throws {
        let (host, virtual, _) = try repo()
        #expect(await Workspace.readBranchName(projectRoot: virtual, host: host) == "main")
        let (host2, virtual2, _) = TranslatingHost.make()
        #expect(await Workspace.readBranchName(projectRoot: virtual2, host: host2) == nil)
    }

    @Test func stageAndCommitThroughHost() async throws {
        let (host, virtual, real) = try repo()
        try "two\n".write(to: real.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let service = GitService(root: virtual, clock: ManualClock(), host: host)
        #expect((await service.stage(["a.txt"])).ok)
        #expect(try git(real, "diff", "--cached", "--name-only").trimmingCharacters(in: .whitespacesAndNewlines) == "a.txt")
        #expect((await service.commit(message: "second")).ok)
        #expect(try git(real, "log", "--format=%s", "-1").trimmingCharacters(in: .whitespacesAndNewlines) == "second")
    }

    @Test func staleIndexLockRemovedThroughHost() async throws {
        let (host, virtual, real) = try repo()
        let lock = real.appendingPathComponent(".git/index.lock")
        try "".write(to: lock, atomically: true, encoding: .utf8)
        let service = GitService(root: virtual, clock: ManualClock(), host: host)
        #expect(await service.staleLockExists() == false)
        #expect(await service.removeStaleLock() == false)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-120)], ofItemAtPath: lock.path)
        #expect(await service.staleLockExists())
        #expect(await service.removeStaleLock())
        #expect(!FileManager.default.fileExists(atPath: lock.path))
    }

    @Test func rebaseMarkerSeenThroughHost() async throws {
        let (host, virtual, real) = try repo()
        try FileManager.default.createDirectory(at: real.appendingPathComponent(".git/rebase-merge"), withIntermediateDirectories: true)
        let service = GitService(root: virtual, clock: ManualClock(), host: host)
        await service.refreshNow()
        #expect(try #require(await service.status).operation == .rebase)
    }

    @Test func baselineThroughHost() async throws {
        let (host, virtual, _) = try repo()
        #expect(await GitBaseline.isRepo(virtual, host: host))
        #expect(await GitBaseline.headText(root: virtual, path: "a.txt", host: host) == "one\n")
        let dir = try #require(await GitBaseline.gitDirectory(root: virtual, host: host))
        #expect(dir.hasPrefix(virtual.path))
    }

    @Test func baselineRetryStillRetriesOnTimeout() async {
        let timedOut = HostRun(status: -1, timedOut: true)
        let ok = HostRun(status: 0, stdout: Data("true\n".utf8))
        let script = ScriptedGitHost.Script([timedOut, timedOut, ok])
        let host = ScriptedGitHost(script: script)
        #expect(await GitBaseline.isRepo(URL(fileURLWithPath: "/nowhere"), host: host))
        #expect(script.calls == 3)
        let never = ScriptedGitHost.Script([timedOut])
        #expect(await GitBaseline.isRepo(URL(fileURLWithPath: "/nowhere"), host: ScriptedGitHost(script: never)) == false)
        #expect(never.calls == GitBaseline.attempts)
    }

    @MainActor @Test func stopDuringRemoteRealpathLeavesNoGitWatcher() async throws {
        let (inner, virtual, real) = try repo()
        let gate = TestGate()
        let support = TempDir("alloy-support")
        let ws = Workspace(projectRoot: virtual, appSupport: support.url, settings: AlloySettings(),
                           host: SlowRealpathHost(inner: inner, gate: gate))
        _ = real
        ws.startWatching()
        await gate.waitUntilEntered()      // watchExternalGitDirectory is waiting in realpath
        ws.stopWatching()
        await gate.release()
        await ws.settle()
        #expect(ws.gitWatchTask == nil)
        #expect(ws.externalGitDir == nil)
    }
}
