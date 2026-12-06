import Foundation

/// Which machine a project lives on.
public enum HostID: Hashable, Sendable, Codable { case local; case remote(alias: String) }

/// Everything that touches the project's machine: its files, its processes, its change watcher and the per-project
/// store. `LocalHost` is this Mac; a remote host serves the same calls over the wire.
public protocol ProjectHost: Sendable {
    var id: HostID { get }
    var fs: any HostFileSystem { get }
    var processes: any HostProcesses { get }
    func changes(root: URL) -> any FileChangeSource   // LocalHost: FSEventsSource(root:)
    /// Shared per-project store (sessions.json, ledger, claims, …): a directory. LocalHost: the folder of ProjectLedger.storeURL(projectRoot:appSupport:)
    func projectStore(root: URL, appSupport: URL) -> URL
    /// The project search over `paths` (relative to `root`, in index order) on the host's disk, with no overlays: open
    /// documents are searched by the caller (`Workspace.remoteSearch`). `exclude` is extra exclude globs (the settings').
    /// Batches arrive in path order and the last one carries `finished`; ending the consumer stops the search.
    /// LocalHost: a `SearchEngine` with today's limits.
    func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                maxResults: Int) -> AsyncStream<SearchBatch>
    /// See `attachedRealRoot(of:)`'s default.
    func attachedRealRoot(of root: URL) -> String?
}

extension ProjectHost {
    /// The project root's real path as the host itself answered when the project was attached (`project.attach`'s root); nil when
    /// it has not answered (yet) or this host never resolves one (this Mac). Never a guess: a lookup that failed is not an answer.
    public func attachedRealRoot(of root: URL) -> String? { nil }
}

/// The project's host cannot be reached: its link is down, or it said so. A host call that throws this may succeed once
/// the host is back. The call may or may not have taken effect on the host; callers re-stamp rather than assume no change.
public struct HostUnavailable: Error, Sendable, Equatable {
    public init() {}
}

/// The host refused a call because of who owns the project, or a write of the previous owner is still running. Thrown by
/// remote hosts' file and process calls; the workspace switches on it (read-only, "Reopen here").
public enum HostAccessError: Error, Sendable, Equatable, LocalizedError {
    /// Another Mac has the project open; `by` is its name when the host said it.
    case takenOver(by: String?)
    /// The path is under no root this Mac has attached.
    case notAttached
    /// Attaching waited for a write of the previous owner that is still running on the host.
    case writeInProgress(String)

    public var errorDescription: String? {
        switch self {
        case .takenOver(let by): by.map { "This project is open on \($0)" } ?? "This project is open on another Mac"
        case .notAttached: "This project is not open on the host"
        case .writeInProgress(let message): message
        }
    }
}

public struct HostDirEntry: Sendable, Equatable, Codable {
    public var name: String; public var isDirectory: Bool; public var isSymlink: Bool
    /// A regular file (not a directory, fifo, socket or device); a symlink is not one.
    public var isRegularFile: Bool
    public init(name: String, isDirectory: Bool, isSymlink: Bool, isRegularFile: Bool) {
        self.name = name; self.isDirectory = isDirectory; self.isSymlink = isSymlink; self.isRegularFile = isRegularFile
    }
}

public enum ReplaceOutcome: Sendable, Equatable, Codable { case wrote(FileStamp); case moved(current: FileStamp) }

public enum HostPathKind: Sendable, Equatable, Codable { case missing, file, directory, other }

public protocol HostFileSystem: Sendable {
    /// True only for the file system of this Mac. The one predicate for "may take the local-only fast path"; never test
    /// the concrete type.
    var isLocal: Bool { get }
    func readForEditing(_ url: URL, limit: Int) async -> EditorFileRead
    func read(_ url: URL, limit: Int?) async throws -> Data
    /// The bytes of a regular file for the project search, or nil when `url` is not a regular file, is larger than
    /// `limit` or cannot be read. Never blocks on a fifo or device. The array is a copy, safe to keep.
    func readBytes(_ url: URL, limit: Int) async throws -> [UInt8]?
    /// Which of `relative` (paths under `root`) exist, as an lstat sees them, in the given order. One call, so a
    /// remote host answers it in one round trip.
    func existingFiles(_ relative: [String], under root: URL) async -> [String]
    /// Every regular file under `root` as a sorted relative path, not descending into a directory named in `skipping`.
    /// Stops after `maxPaths` + 1 files; `truncated` says it did. Symlinks are not followed or listed.
    func walkFiles(under root: URL, skipping: Set<String>, maxPaths: Int) async -> (paths: [String], truncated: Bool)
    func stamp(_ url: URL) async -> FileStamp?                       // follows symlinks, like FileStamp.read(_:)
    func lstamp(_ url: URL) async -> FileStamp?                      // does not follow
    /// Temp beside target, keep POSIX mode, rename(2). Returns .moved without touching target if the stamp
    /// differs from `unlessMovedFrom` (checked before writing AND right before the rename). nil = no check.
    /// A symlink at `url` is followed: the target is replaced, keeping the target's mode, and the link stays a link.
    func replaceAtomically(_ data: Data, at url: URL, unlessMovedFrom expected: FileStamp?) async throws -> ReplaceOutcome
    func write(_ data: Data, to url: URL, mode: Int?) async throws   // non-atomic create/overwrite, for scratch files; documents, save-as and save-untitled use replaceAtomically(nil)
    /// Appends `data` to the file, creating it (and its folders) with POSIX `mode` when it is missing. For append-only logs.
    func append(_ data: Data, to url: URL, mode: Int) async throws
    func list(_ dir: URL) async throws -> [HostDirEntry]
    func kind(_ url: URL) async -> HostPathKind                      // .missing / .file / .directory / .other
    func isExecutable(_ url: URL) async -> Bool
    func remove(_ url: URL) async throws
    func move(_ from: URL, to: URL) async throws
    func createDirectory(_ url: URL) async throws                    // intermediate dirs, no error if exists
    /// Creates the last folder of `url` (and any parents) and says whether it made it: false when it already existed. A local
    /// host does it in one step, so two processes racing for a name cannot both win; another host checks, then creates.
    func createDirectoryExclusively(_ url: URL) async throws -> Bool
    func realpath(_ url: URL) async -> URL                           // FSEventsSource.realPath semantics
}

/// The outcome of one process run; mirrors `GitResult`.
public struct HostRun: Sendable, Codable {
    public var status: Int32; public var stdout: Data; public var stderr: Data; public var timedOut: Bool
    /// The run never reached the host because its link is down (a remote host's `HostUnavailable`); `status` is then -1.
    /// False for every other failure, and always for this Mac. Not encoded.
    public var unreachable = false
    /// The host refused the run because another Mac has the project (a remote host's `HostAccessError.takenOver`);
    /// `status` is then -1. Nil for every other outcome, and always for this Mac. Not encoded.
    public var refusal: HostAccessError?
    public init(status: Int32, stdout: Data = Data(), stderr: Data = Data(), timedOut: Bool = false) {
        self.status = status; self.stdout = stdout; self.stderr = stderr; self.timedOut = timedOut
    }
    private enum CodingKeys: String, CodingKey { case status, stdout, stderr, timedOut }
}

public protocol HostProcesses: Sendable {
    /// True only for the processes of this Mac.
    var isLocal: Bool { get }
    var home: URL { get }
    func loginPATH() async -> String?
    /// Resolves `name` on the host: override path, then login PATH, then `extraDirectories`.
    func locate(_ name: String, override: String?, extraDirectories: [URL]) async -> URL?
    /// Run to completion; SIGTERM after terminateAfter, SIGKILL after killAfter (GitProcess semantics).
    func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
             terminateAfter: Double, killAfter: Double) async -> HostRun
    func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool,
             terminateAfter: Double, killAfter: Double) async -> HostRun   // LocalProcesses: GitProcess.run
}

extension HostFileSystem {
    public func createDirectoryExclusively(_ url: URL) async throws -> Bool {
        guard await kind(url) == .missing else { return false }
        try await createDirectory(url)
        return true
    }
}
