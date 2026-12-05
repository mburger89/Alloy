@testable import AlloyCore
import AlloyTestSupport
import Foundation

/// This Mac's disk, as a host that is not local, with a gate on `read`: a test runs code at the moment an import's disk read is
/// in flight.
struct GatedHost: ProjectHost {
    let gate: @Sendable (URL) async -> Void
    /// What `realpath` answers instead of the file system's (a failing lookup answers the spelled path), when set.
    var realpath: (@Sendable (URL) -> URL)?
    /// The real root `project.attach` answered, when set.
    var attachedRoot: (@Sendable () -> String?)?
    private let local = LocalHost()
    init(gate: @escaping @Sendable (URL) async -> Void) { self.gate = gate }
    var id: HostID { .remote(alias: "gated") }
    var fs: any HostFileSystem { GatedFileSystem(inner: local.fs, gate: gate, realpathOverride: realpath) }
    func attachedRealRoot(of root: URL) -> String? { attachedRoot?() }
    var processes: any HostProcesses { NotLocalProcesses(inner: local.processes) }
    func changes(root: URL) -> any FileChangeSource { ScriptedChangeSource() }
    func projectStore(root: URL, appSupport: URL) -> URL { local.projectStore(root: root, appSupport: appSupport) }
    func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool, maxResults: Int) -> AsyncStream<SearchBatch> {
        local.search(root: root, query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated, maxResults: maxResults)
    }
}

struct NotLocalProcesses: HostProcesses {
    let inner: any HostProcesses
    var isLocal: Bool { false }
    var home: URL { inner.home }
    func loginPATH() async -> String? { await inner.loginPATH() }
    func locate(_ name: String, override: String?, extraDirectories: [URL]) async -> URL? {
        await inner.locate(name, override: override, extraDirectories: extraDirectories)
    }
    func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
             terminateAfter: Double, killAfter: Double) async -> HostRun {
        await inner.run(executable, args, cwd: cwd, stdin: stdin, environment: environment, terminateAfter: terminateAfter, killAfter: killAfter)
    }
    func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool, terminateAfter: Double, killAfter: Double) async -> HostRun {
        await inner.git(args, in: root, stdin: stdin, readOnly: readOnly, terminateAfter: terminateAfter, killAfter: killAfter)
    }
}

struct GatedFileSystem: HostFileSystem {
    let inner: any HostFileSystem
    let gate: @Sendable (URL) async -> Void
    var realpathOverride: (@Sendable (URL) -> URL)?
    var isLocal: Bool { false }
    func readForEditing(_ url: URL, limit: Int) async -> EditorFileRead { await inner.readForEditing(url, limit: limit) }
    func read(_ url: URL, limit: Int?) async throws -> Data { await gate(url); return try await inner.read(url, limit: limit) }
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
    func realpath(_ url: URL) async -> URL { if let realpathOverride { return realpathOverride(url) }; return await inner.realpath(url) }
}

