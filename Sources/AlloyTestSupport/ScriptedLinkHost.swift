import AlloyCore
import Foundation

/// What a scripted link does now, and every file-system write (and every writing git or process run) asked of the host.
public final class LinkScript: @unchecked Sendable {
    public enum Mode: Sendable { case up, down, takenOver(String?) }
    private let lock = NSLock()
    private var current: Mode = .up
    private var recorded: [String] = []
    private var failReplaces = 0
    private var listingsFail = false
    private var dropHook: (@Sendable () async -> Void)?
    private var readHook: (@Sendable () async -> Void)?

    private var kindHook: (match: String, hook: @Sendable () async -> Void)?

    /// Runs once, inside the next `kind` of a path containing `match`, before it is answered.
    public func onNextKind(containing match: String, _ hook: @escaping @Sendable () async -> Void) {
        lock.withLock { kindHook = (match, hook) }
    }
    func takeKindHook(for path: String) -> (@Sendable () async -> Void)? {
        lock.withLock {
            guard let k = kindHook, path.contains(k.match) else { return nil }
            kindHook = nil
            return k.hook
        }
    }

    /// Runs once, inside the next `read`, before it is served (a test makes the connection speak mid-load).
    public func onNextRead(_ hook: @escaping @Sendable () async -> Void) { lock.withLock { readHook = hook } }
    func takeReadHook() -> (@Sendable () async -> Void)? { lock.withLock { defer { readHook = nil }; return readHook } }

    private var failReads = 0
    /// The next `count` `read` calls throw `HostUnavailable` (after any `onNextRead` hook), the link otherwise up.
    public func dropNextReads(_ count: Int) { lock.withLock { failReads = count } }
    func takeReadDrop() -> Bool {
        lock.withLock {
            guard failReads > 0 else { return false }
            failReads -= 1; return true
        }
    }

    public init() {}

    /// The link drops during the next `existingFiles`: it answers `[]` as `RemoteHost`'s does, and the link is down from
    /// then on (the connection has not noticed yet).
    public var failListings: Bool {
        get { lock.withLock { listingsFail } }
        set { lock.withLock { listingsFail = newValue } }
    }
    /// Runs inside a dropped `replaceAtomically`, just before it throws (a test makes the connection speak meanwhile).
    public var beforeDroppedReplace: (@Sendable () async -> Void)? {
        get { lock.withLock { dropHook } }
        set { lock.withLock { dropHook = newValue } }
    }

    public var mode: Mode {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
    /// Every write attempted (`op path`), whether or not it then failed.
    public var writes: [String] { lock.withLock { recorded } }
    /// The next `count` `replaceAtomically` calls throw `HostUnavailable` (after doing nothing).
    public func dropNextReplaces(_ count: Int) { lock.withLock { failReplaces = count } }

    /// True while the link is down: every call fails.
    var down: Bool { if case .down = mode { return true } else { return false } }
    /// The error a read made now meets: only a dropped link fails reads (the host serves reads to a Mac that lost the
    /// project, as `alloy-host` does).
    var readFailure: (any Error)? { down ? HostUnavailable() : nil }
    /// The error a write made now meets: a dropped link, or the root another Mac now owns.
    var writeFailure: (any Error)? {
        switch mode {
        case .up: nil
        case .down: HostUnavailable()
        case .takenOver(let by): HostAccessError.takenOver(by: by)
        }
    }
    func write(_ op: String, _ url: URL) throws {
        lock.withLock { recorded.append("\(op) \(url.path)") }
        if let writeFailure { throw writeFailure }
    }
    /// The run `RemoteHost` returns for a call it could not make now: unreachable while the link is down, the takeover as
    /// its refusal while another Mac has the project.
    var failedRun: HostRun {
        var run = HostRun(status: -1)
        run.unreachable = down
        if case .takenOver(let by) = mode { run.refusal = .takenOver(by: by) }
        return run
    }
    func run(_ what: String) -> Bool {
        lock.withLock { recorded.append(what) }
        return writeFailure == nil
    }
    func replace(_ url: URL) async throws {
        try write("replace", url)
        let drop = lock.withLock { () -> Bool in
            guard failReplaces > 0 else { return false }
            failReplaces -= 1; return true
        }
        if drop {
            await beforeDroppedReplace?()
            throw HostUnavailable()
        }
    }
}

/// Forwards to a real (translated) file system unless the script says otherwise. While the link is down every throwing
/// call throws `HostUnavailable` and every other call returns `RemoteHost`'s "unknown" value (`kind .other`, `stamp nil`,
/// `walkFiles ([], true)`, `existingFiles []`, `readForEditing .unreadable`). While taken over, reads are served and writes
/// throw `HostAccessError.takenOver`.
public struct ScriptedFS: HostFileSystem {
    let base: any HostFileSystem
    let script: LinkScript
    public var isLocal: Bool { false }
    private var up: Bool { !script.down }

    public func readForEditing(_ url: URL, limit: Int) async -> EditorFileRead {
        up ? await base.readForEditing(url, limit: limit) : .unreadable
    }
    public func read(_ url: URL, limit: Int?) async throws -> Data {
        if let hook = script.takeReadHook() { await hook() }
        if script.takeReadDrop() { throw HostUnavailable() }
        if let f = script.readFailure { throw f }
        return try await base.read(url, limit: limit)
    }
    public func readBytes(_ url: URL, limit: Int) async throws -> [UInt8]? {
        if let f = script.readFailure { throw f }
        return try await base.readBytes(url, limit: limit)
    }
    public func existingFiles(_ relative: [String], under root: URL) async -> [String] {
        guard up else { return [] }
        if script.failListings { script.mode = .down; return [] }
        return await base.existingFiles(relative, under: root)
    }
    public func walkFiles(under root: URL, skipping: Set<String>, maxPaths: Int) async -> (paths: [String], truncated: Bool) {
        up ? await base.walkFiles(under: root, skipping: skipping, maxPaths: maxPaths) : ([], true)
    }
    public func stamp(_ url: URL) async -> FileStamp? { up ? await base.stamp(url) : nil }
    public func lstamp(_ url: URL) async -> FileStamp? { up ? await base.lstamp(url) : nil }
    public func replaceAtomically(_ data: Data, at url: URL, unlessMovedFrom expected: FileStamp?) async throws -> ReplaceOutcome {
        try await script.replace(url)
        return try await base.replaceAtomically(data, at: url, unlessMovedFrom: expected)
    }
    public func write(_ data: Data, to url: URL, mode: Int?) async throws {
        try script.write("write", url); try await base.write(data, to: url, mode: mode)
    }
    public func append(_ data: Data, to url: URL, mode: Int) async throws {
        try script.write("append", url); try await base.append(data, to: url, mode: mode)
    }
    public func list(_ dir: URL) async throws -> [HostDirEntry] {
        if let f = script.readFailure { throw f }
        return try await base.list(dir)
    }
    public func kind(_ url: URL) async -> HostPathKind {
        if let hook = script.takeKindHook(for: url.path) { await hook() }
        return up ? await base.kind(url) : .other
    }
    public func isExecutable(_ url: URL) async -> Bool { up ? await base.isExecutable(url) : false }
    public func remove(_ url: URL) async throws { try script.write("remove", url); try await base.remove(url) }
    public func move(_ from: URL, to: URL) async throws { try script.write("move", from); try await base.move(from, to: to) }
    public func createDirectory(_ url: URL) async throws { try script.write("mkdir", url); try await base.createDirectory(url) }
    public func realpath(_ url: URL) async -> URL { up ? await base.realpath(url) : url }
}

/// A run fails the way `RemoteHost`'s does (status -1, `unreachable`) while the link is down; while taken over, read-only
/// git is served and a writing git or any other run is refused (status -1, reachable, the takeover as its `refusal`).
/// Writing runs are recorded.
public struct ScriptedProcesses: HostProcesses {
    let base: any HostProcesses
    let script: LinkScript
    public var isLocal: Bool { false }
    public var home: URL { base.home }
    public func loginPATH() async -> String? { await base.loginPATH() }
    public func locate(_ name: String, override: String?, extraDirectories: [URL]) async -> URL? {
        await base.locate(name, override: override, extraDirectories: extraDirectories)
    }
    public func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
                    terminateAfter: Double, killAfter: Double) async -> HostRun {
        guard script.run("run \(executable.lastPathComponent)") else { return script.failedRun }
        return await base.run(executable, args, cwd: cwd, stdin: stdin, environment: environment,
                              terminateAfter: terminateAfter, killAfter: killAfter)
    }
    public func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool, terminateAfter: Double,
                    killAfter: Double) async -> HostRun {
        if readOnly {
            guard !script.down else { return script.failedRun }
        } else {
            guard script.run("git \(args.first ?? "")") else { return script.failedRun }
        }
        return await base.git(args, in: root, stdin: stdin, readOnly: readOnly, terminateAfter: terminateAfter, killAfter: killAfter)
    }
}

/// A `TranslatingHost` behind a scripted link: drops, takeovers and a record of every write. No ssh.
public struct ScriptedHost: ProjectHost {
    public let base: TranslatingHost
    public let script: LinkScript
    public init(base: TranslatingHost, script: LinkScript) { self.base = base; self.script = script }
    public var id: HostID { base.id }
    public var fs: any HostFileSystem { ScriptedFS(base: base.fs, script: script) }
    public var processes: any HostProcesses { ScriptedProcesses(base: base.processes, script: script) }
    public func changes(root: URL) -> any FileChangeSource { base.changes(root: root) }
    public func projectStore(root: URL, appSupport: URL) -> URL { base.projectStore(root: root, appSupport: appSupport) }
    public func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                       maxResults: Int) -> AsyncStream<SearchBatch> {
        base.search(root: root, query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated, maxResults: maxResults)
    }
}

extension GitService {
    /// A service without a write gate, for tests of a local project (or of the gate's absence). Production code passes
    /// the workspace's `gitWriteGate`.
    public init(root: URL, clock: any AutosaveClock, host: any ProjectHost, runner: GitRunner? = nil) {
        self.init(root: root, clock: clock, host: host, runner: runner, writeGate: nil)
    }
}
