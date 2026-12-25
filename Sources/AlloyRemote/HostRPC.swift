import AlloyCore
import Foundation

/// The host error codes as a type. `HostRPC.call` never throws it: an error the host answered with arrives as
/// `HostRPCRemoteError`, whose `hostError` is this type for the coded cases (`HostRPC.ErrorCode`, the JSON-RPC error codes they
/// travel as). It is thrown for failures of the client's own side, such as its `BlobStore` reporting `blobMissing` or
/// `blobTooLarge`. The full contract is at the top of HostRPCClient.swift.
public enum HostRPCError: Error, Equatable, Sendable {
    case hostUnavailable, blobMissing, notAttached, takenOver
    /// `watch.resume` for a watch the daemon does not have (or whose epoch differs) and no `root` to start a fresh one on.
    case unknownWatch
    /// `attach` gave up waiting for a write of the previous owner that is still running on the server.
    case writeInProgress
    /// A single blob larger than the store's cap can never be sent (or received).
    case blobTooLarge
    /// `stream.attach` for a stream the daemon does not have (ended and dropped, or the daemon restarted) or whose epoch differs.
    case unknownStream

    public var code: Int {
        switch self {
        case .hostUnavailable: HostRPC.ErrorCode.hostUnavailable.rawValue
        case .blobMissing: HostRPC.ErrorCode.blobMissing.rawValue
        case .notAttached: HostRPC.ErrorCode.notAttached.rawValue
        case .takenOver: HostRPC.ErrorCode.takenOver.rawValue
        case .blobTooLarge: HostRPC.ErrorCode.blobTooLarge.rawValue
        case .unknownWatch: HostRPC.ErrorCode.unknownWatch.rawValue
        case .writeInProgress: HostRPC.ErrorCode.writeInProgress.rawValue
        case .unknownStream: HostRPC.ErrorCode.unknownStream.rawValue
        }
    }
}

/// The wire contract between the app and `alloy-host`: JSON-RPC on mux channel 1 (`Handshake.controlChannel`) and blobs on
/// channel 2 (`blobChannel`, see `BlobStore`). Paths are plain strings (absolute on the host). Every `Data` field of the
/// `HostFileSystem` / `HostProcesses` signatures is a `BlobRef` here, and a result that can be large travels as a blob
/// (`Listing`, `RunResult`), so a multi-MB answer never holds up small calls on channel 1.
public enum HostRPC {
    /// Binary only: blob pieces (see `BlobStore`). Channel 1 is JSON-RPC.
    public static let blobChannel: UInt32 = Handshake.blobChannel

    public enum Method: String, Codable, Sendable, CaseIterable {
        // info / session
        case hello = "host.hello"              // HelloParams → HelloResult
        case attach = "project.attach"         // AttachParams → AttachResult
        // fs (HostFileSystem 1:1)
        case readForEditing = "fs.readForEditing", read = "fs.read", readBytes = "fs.readBytes",
             existingFiles = "fs.existingFiles", walkFiles = "fs.walkFiles", stamp = "fs.stamp", lstamp = "fs.lstamp",
             replaceAtomically = "fs.replaceAtomically", write = "fs.write", append = "fs.append", list = "fs.list",
             kind = "fs.kind", isExecutable = "fs.isExecutable", remove = "fs.remove", move = "fs.move",
             createDirectory = "fs.createDirectory", realpath = "fs.realpath"
        // processes
        case loginPATH = "proc.loginPATH", locate = "proc.locate", run = "proc.run", git = "proc.git"
        // streams
        case watch = "watch.start", watchAck = "watch.ack", watchResume = "watch.resume", watchStop = "watch.stop"
        case search = "search.start", searchCancel = "search.cancel"
        // daemon-owned resumable streams (ptys, agents) on dynamic mux channels
        case streamAttach = "stream.attach", streamAck = "stream.ack", streamClose = "stream.close"
        // agent sessions (Claude, ACP) that run in the daemon; their events are a resumable stream
        case agentStart = "agent.start", agentAttach = "agent.attach", agentSend = "agent.send", agentStop = "agent.stop",
             agentList = "agent.list"
        // what agents wrote on the server while no Mac was attached (`WhileAwayEntry`), and the Mac's receipt of them
        case agentWhileAway = "agent.whileAway", agentWhileAwayClear = "agent.whileAwayClear"
        // every pty and agent session of this user
        case hostStopSessions = "host.stopSessions", hostSessions = "host.sessions"
        // Linux: `loginctl enable-linger` for the daemon's own user, which the app offers (never the daemon on its own)
        case hostEnableLinger = "host.enableLinger"
        // ptys run in the daemon; their output is a resumable stream
        case ptyStart = "pty.start", ptyResize = "pty.resize", ptySignal = "pty.signal", ptyList = "pty.list"
        // lifecycle
        case stop = "stop", ping = "ping", upgrade = "host.upgrade"

        /// The type of this method's `params`.
        public var paramsType: any (Codable & Sendable).Type {
            switch self {
            case .hello: HelloParams.self
            case .attach: AttachParams.self
            case .readForEditing: ReadForEditingParams.self
            case .read: ReadParams.self
            case .readBytes: ReadBytesParams.self
            case .existingFiles: ExistingFilesParams.self
            case .walkFiles: WalkFilesParams.self
            case .stamp, .lstamp: PathParams.self
            case .replaceAtomically: ReplaceAtomicallyParams.self
            case .write: WriteParams.self
            case .append: AppendParams.self
            case .list, .kind, .isExecutable, .remove, .createDirectory, .realpath: PathParams.self
            case .move: MoveParams.self
            case .loginPATH, .stop, .ping: Empty.self
            case .locate: LocateParams.self
            case .run: RunParams.self
            case .git: GitParams.self
            case .watch: WatchStartParams.self
            case .watchAck: WatchAckParams.self
            case .watchResume: WatchResumeParams.self
            case .watchStop: WatchStopParams.self
            case .search: SearchStartParams.self
            case .searchCancel: SearchCancelParams.self
            case .streamAttach: StreamAttachParams.self
            case .streamAck: StreamAckParams.self
            case .streamClose: StreamCloseParams.self
            case .agentStart: AgentStartParams.self
            case .agentAttach, .agentStop: AgentSessionParams.self
            case .agentSend: AgentSendParams.self
            case .agentList: AgentListParams.self
            case .agentWhileAway: WhileAwayParams.self
            case .agentWhileAwayClear: WhileAwayClearParams.self
            case .hostStopSessions, .hostSessions, .hostEnableLinger: Empty.self
            case .ptyStart: PtyStartParams.self
            case .ptyResize: PtyResizeParams.self
            case .ptySignal: PtySignalParams.self
            case .ptyList: PtyListParams.self
            case .upgrade: UpgradeParams.self
            }
        }

        /// The type of this method's `result`.
        public var resultType: any (Codable & Sendable).Type {
            switch self {
            case .hello: HelloResult.self
            case .attach: AttachResult.self
            case .readForEditing: ReadForEditingResult.self
            case .read: ReadResult.self
            case .readBytes: ReadBytesResult.self
            case .existingFiles: ExistingFilesResult.self
            case .walkFiles: WalkFilesResult.self
            case .stamp, .lstamp: StampResult.self
            case .replaceAtomically: ReplaceAtomicallyResult.self
            case .write, .append, .remove, .move, .createDirectory, .stop, .ping, .watchAck, .watchStop, .searchCancel, .streamAck, .streamClose, .agentSend, .agentStop, .agentWhileAwayClear, .ptyResize, .ptySignal, .hostEnableLinger:
                Empty.self
            case .list: ListResult.self
            case .kind: KindResult.self
            case .isExecutable: IsExecutableResult.self
            case .realpath: RealpathResult.self
            case .loginPATH: LoginPATHResult.self
            case .locate: LocateResult.self
            case .run: RunResult.self
            case .git: GitResult.self
            case .watch: WatchStartResult.self
            case .watchResume: WatchResumeResult.self
            case .search: SearchStartResult.self
            case .streamAttach: StreamAttachResult.self
            case .agentStart: AgentStartResult.self
            case .agentAttach: AgentAttachResult.self
            case .agentList: [AgentInfo].self
            case .agentWhileAway: WhileAwayResult.self
            case .hostStopSessions: StopSessionsResult.self
            case .hostSessions: SessionsResult.self
            case .ptyStart: PtyStartResult.self
            case .ptyList: [PtyInfo].self
            case .upgrade: UpgradeResult.self
            }
        }
    }

    /// Requests the daemon sends to the client that owns a root (the other direction of the control channel). The client
    /// registers a handler per method (`RemoteHost.handle`); an unregistered one is answered "method not found".
    public enum ClientMethod: String, Codable, Sendable, CaseIterable {
        case acpFsRead = "acp.fs.read"                      // AcpFsReadParams → AcpFsReadResult
        case acpFsWrite = "acp.fs.write"                    // AcpFsWriteParams → Empty
        case agentLeadingContext = "agent.leadingContext"   // AgentLeadingContextParams → AgentLeadingContextResult
        case mcpCall = "mcp.call"                           // McpCallParams → McpCallResult
        case hookCall = "hook.call"                         // HookCallParams → HookCallResult

        public var paramsType: any (Codable & Sendable).Type {
            switch self {
            case .acpFsRead: AcpFsReadParams.self
            case .acpFsWrite: AcpFsWriteParams.self
            case .agentLeadingContext: AgentLeadingContextParams.self
            case .mcpCall: McpCallParams.self
            case .hookCall: HookCallParams.self
            }
        }

        public var resultType: any (Codable & Sendable).Type {
            switch self {
            case .acpFsRead: AcpFsReadResult.self
            case .acpFsWrite: Empty.self
            case .agentLeadingContext: AgentLeadingContextResult.self
            case .mcpCall: McpCallResult.self
            case .hookCall: HookCallResult.self
            }
        }
    }

    public enum Notification: String, Codable, Sendable {
        case watchBatch = "watch.batch"        // WatchBatch
        case searchBatch = "search.batch"      // SearchBatchMessage
        case takenOver = "project.takenOver"   // TakenOver
    }

    public enum ErrorCode: Int, Sendable { case hostUnavailable = -33001, blobMissing = -33002, notAttached = -33003, takenOver = -33004
        /// One blob over `BlobStore`'s cap (64 MiB): run/git output or a listing that large fails remotely.
        case blobTooLarge = -33005
        case unknownWatch = -33006
        /// `project.attach` waited its deadline for a write of the previous owner that is still running (-33006 is `unknownWatch`).
        case writeInProgress = -33007
        /// `stream.attach` named a stream the daemon does not have, or one with a different epoch.
        case unknownStream = -33008
        /// A daemon request to the client was refused: the client already serves its maximum of concurrent daemon requests.
        case clientBusy = -33009
        /// A daemon request to the client cannot be served now for a reason that is not the daemon's to retry (the Mac is reconnecting,
        /// its window is read-only): a link failure, so the daemon serves the request itself.
        case clientUnavailable = -33010
    }

    /// No fields.
    public struct Empty: Codable, Sendable, Equatable { public init() {} }

    // MARK: - Info / session

    public struct HelloParams: Codable, Sendable, Equatable {
        public var clientID: UUID
        /// The Mac's computer name.
        public var clientName: String
        public init(clientID: UUID, clientName: String) { self.clientID = clientID; self.clientName = clientName }
    }

    public struct HelloResult: Codable, Sendable, Equatable {
        public var home: String
        public var storeRoot: String
        public var os: String
        public var arch: String
        public var version: String
        /// The daemon runs as a launchd GUI-session agent.
        public var agentsAvailable: Bool
        /// The daemon's `HostBuild.release` (semver). Content hashes (`version`) have no order, so this decides who is newer.
        /// A daemon that does not send it reports "0.0.0".
        public var release: String
        /// What this daemon can do beyond the base protocol ("pty", "agents"). A client turns a feature on only when it is
        /// listed, so an older daemon (which sends none) fails closed.
        public var features: [String]
        /// The server user's login shell (`getpwuid`), for the terminal's default shell on that host.
        public var loginShell: String?
        /// The server user's own home (`$HOME` of the daemon, else its passwd entry): where `claude` keeps `~/.claude`, and what a
        /// terminal or a command lookup means by `~`. `home` is the daemon's own folder (`~/.alloy/host`). Nil from an older daemon.
        public var userHome: String?
        /// What keeps this daemon running: "launchd" (macOS), "systemd" (a Linux `systemd --user` service) or "none" (started
        /// detached by a bridge). Nil from an older daemon. A client ignores it when absent.
        public var supervisor: String?
        /// Linux: whether the user's systemd instance outlives their last login (`loginctl enable-linger`), which a daemon under
        /// systemd needs to keep running after the ssh session ends. Asked again on each hello. Nil on macOS and from an older daemon.
        public var linger: Bool?
        public init(home: String, storeRoot: String, os: String, arch: String, version: String, agentsAvailable: Bool,
                    release: String = "0.0.0", features: [String] = [], loginShell: String? = nil, userHome: String? = nil,
                    supervisor: String? = nil, linger: Bool? = nil) {
            self.userHome = userHome
            self.supervisor = supervisor
            self.linger = linger
            self.home = home; self.storeRoot = storeRoot; self.os = os; self.arch = arch
            self.version = version; self.agentsAvailable = agentsAvailable; self.release = release
            self.features = features; self.loginShell = loginShell
        }

        private enum CodingKeys: String, CodingKey { case home, storeRoot, os, arch, version, agentsAvailable, release, features, loginShell, userHome, supervisor, linger }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            home = try c.decode(String.self, forKey: .home)
            storeRoot = try c.decode(String.self, forKey: .storeRoot)
            os = try c.decode(String.self, forKey: .os)
            arch = try c.decode(String.self, forKey: .arch)
            version = try c.decode(String.self, forKey: .version)
            agentsAvailable = try c.decode(Bool.self, forKey: .agentsAvailable)
            release = try c.decodeIfPresent(String.self, forKey: .release) ?? "0.0.0"
            features = try c.decodeIfPresent([String].self, forKey: .features) ?? []
            loginShell = try c.decodeIfPresent(String.self, forKey: .loginShell)
            userHome = try c.decodeIfPresent(String.self, forKey: .userHome)
            supervisor = try c.decodeIfPresent(String.self, forKey: .supervisor)
            linger = try c.decodeIfPresent(Bool.self, forKey: .linger)
        }
    }

    public struct UpgradeParams: Codable, Sendable, Equatable {
        /// A version dir already installed under `<home>`.
        public var version: String
        public init(version: String) { self.version = version }
    }

    public struct UpgradeResult: Codable, Sendable, Equatable {
        /// "now" (idle: current repointed, the daemon exits and launchd restarts it), "deferred" (busy: done when work
        /// reaches 0) or "same".
        public var state: String
        public init(state: String) { self.state = state }
    }

    public struct AttachParams: Codable, Sendable, Equatable {
        public var root: String
        /// true (the default): a different client that has the root loses it. false: the call fails with
        /// `ErrorCode.takenOver` (and `data: {"by": <name>}`) and changes nothing, so a reconnect can learn who owns the root.
        public var takeOver: Bool
        public init(root: String, takeOver: Bool = true) { self.root = root; self.takeOver = takeOver }

        private enum CodingKeys: String, CodingKey { case root, takeOver }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            root = try c.decode(String.self, forKey: .root)
            takeOver = try c.decodeIfPresent(Bool.self, forKey: .takeOver) ?? true
        }
    }

    public struct AttachResult: Codable, Sendable, Equatable {
        /// The previous client's name, if another Mac was attached.
        public var takenOverFrom: String?
        /// The root as the host keys it: its real path (symbolic links followed). The project's shared store is
        /// `ProjectStoreKey.of(root:)` of this, whichever spelling the client attached with. Nil from a host that does not say.
        public var root: String?
        public init(takenOverFrom: String? = nil, root: String? = nil) { self.takenOverFrom = takenOverFrom; self.root = root }
    }

    public struct TakenOver: Codable, Sendable, Equatable {
        public var root: String
        public var by: String
        public init(root: String, by: String) { self.root = root; self.by = by }
    }

    // MARK: - Blobs and large results

    /// A blob sent on `blobChannel` (see `BlobStore`): claim it with the id; `size` is checked against what arrived.
    public struct BlobRef: Codable, Sendable, Equatable {
        public var id: UInt64
        public var size: Int
        public init(id: UInt64, size: Int) { self.id = id; self.size = size }
    }

    /// A list that is inline when it has at most `inlineLimit` elements and otherwise a blob holding the JSON-encoded array.
    /// Exactly one of `inline` and `blob` is set. The server builds it with `encode`, the client reads it with `decode`.
    public struct Listing<Element: Codable & Sendable>: Codable, Sendable {
        public static var inlineLimit: Int { 1000 }
        public var inline: [Element]?
        public var blob: BlobRef?

        public init(inline: [Element]) { self.inline = inline }
        public init(blob: BlobRef) { self.blob = blob }

        private enum CodingKeys: String, CodingKey { case inline, blob }

        /// A listing with both forms set is malformed.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            inline = try container.decodeIfPresent([Element].self, forKey: .inline)
            blob = try container.decodeIfPresent(BlobRef.self, forKey: .blob)
            guard inline == nil || blob == nil else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "listing has both inline and blob"))
            }
        }

        private static var encoder: JSONEncoder {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            return encoder
        }

        public static func encode(_ items: [Element], blobs: BlobStore, over channel: MuxChannel) async throws -> Listing {
            guard items.count > inlineLimit else { return Listing(inline: items) }
            return Listing(blob: try await blobs.send(try Self.encoder.encode(items), over: channel))
        }

        public func decode(blobs: BlobStore, timeout: Double = 30) async throws -> [Element] {
            if let inline {
                guard blob == nil else { throw HostRPCError.blobMissing }
                return inline
            }
            guard let blob else { throw HostRPCError.blobMissing }
            return try JSONDecoder().decode([Element].self, from: try await blobs.claim(blob, timeout: timeout))
        }
    }

    // MARK: - fs

    public struct PathParams: Codable, Sendable, Equatable {
        public var path: String
        public init(path: String) { self.path = path }
    }

    public struct ReadForEditingParams: Codable, Sendable, Equatable {
        public var path: String
        public var limit: Int
        public init(path: String, limit: Int) { self.path = path; self.limit = limit }
    }

    public struct ReadForEditingResult: Codable, Sendable, Equatable {
        public enum State: String, Codable, Sendable { case unreadable, binary, text }
        public var state: State
        /// The bytes, for `.text`.
        public var data: BlobRef?
        public var stamp: FileStamp?
        public var truncated: Bool
        public init(state: State, data: BlobRef? = nil, stamp: FileStamp? = nil, truncated: Bool = false) {
            self.state = state; self.data = data; self.stamp = stamp; self.truncated = truncated
        }

        public static func make(_ read: EditorFileRead, blobs: BlobStore, over channel: MuxChannel) async throws -> ReadForEditingResult {
            switch read {
            case .unreadable: return ReadForEditingResult(state: .unreadable)
            case .binary: return ReadForEditingResult(state: .binary)
            case let .text(bytes, stamp, truncated):
                let ref = try await blobs.send(Data(bytes), over: channel)
                return ReadForEditingResult(state: .text, data: ref, stamp: stamp, truncated: truncated)
            }
        }

        public func editorFileRead(blobs: BlobStore, timeout: Double = 30) async throws -> EditorFileRead {
            switch state {
            case .unreadable: return .unreadable
            case .binary: return .binary
            case .text:
                guard let data, let stamp else { throw HostRPCError.blobMissing }
                return .text([UInt8](try await blobs.claim(data, timeout: timeout)), stamp, truncated: truncated)
            }
        }
    }

    /// `fs.read`: `LocalFileSystem.read` on the server, always with a limit (none is the blob cap plus one byte), so a failing
    /// read without one reports `FileHandle`'s codes (a missing file is NSCocoaErrorDomain 4), not the local `Data(contentsOf:)` ones (260).
    public struct ReadParams: Codable, Sendable, Equatable {
        public var path: String
        public var limit: Int?
        public init(path: String, limit: Int? = nil) { self.path = path; self.limit = limit }
    }

    public struct ReadResult: Codable, Sendable, Equatable {
        public var data: BlobRef
        public init(data: BlobRef) { self.data = data }
    }

    public struct ReadBytesParams: Codable, Sendable, Equatable {
        public var path: String
        public var limit: Int
        public init(path: String, limit: Int) { self.path = path; self.limit = limit }
    }

    public struct ReadBytesResult: Codable, Sendable, Equatable {
        /// nil: not a regular file, over the limit or unreadable.
        public var data: BlobRef?
        public init(data: BlobRef? = nil) { self.data = data }
    }

    public struct ExistingFilesParams: Codable, Sendable {
        public var relative: Listing<String>
        public var root: String
        public init(relative: Listing<String>, root: String) { self.relative = relative; self.root = root }
    }

    public struct ExistingFilesResult: Codable, Sendable {
        public var paths: Listing<String>
        public init(paths: Listing<String>) { self.paths = paths }
    }

    public struct WalkFilesParams: Codable, Sendable, Equatable {
        public var root: String
        public var skipping: [String]
        public var maxPaths: Int
        public init(root: String, skipping: [String], maxPaths: Int) { self.root = root; self.skipping = skipping; self.maxPaths = maxPaths }
    }

    public struct WalkFilesResult: Codable, Sendable {
        public var paths: Listing<String>
        public var truncated: Bool
        public init(paths: Listing<String>, truncated: Bool) { self.paths = paths; self.truncated = truncated }
    }

    public struct StampResult: Codable, Sendable, Equatable {
        public var stamp: FileStamp?
        public init(stamp: FileStamp? = nil) { self.stamp = stamp }
    }

    public struct ReplaceAtomicallyParams: Codable, Sendable, Equatable {
        public var path: String
        public var data: BlobRef
        public var unlessMovedFrom: FileStamp?
        public init(path: String, data: BlobRef, unlessMovedFrom: FileStamp? = nil) {
            self.path = path; self.data = data; self.unlessMovedFrom = unlessMovedFrom
        }
    }

    public struct ReplaceAtomicallyResult: Codable, Sendable, Equatable {
        public var outcome: ReplaceOutcome
        public init(outcome: ReplaceOutcome) { self.outcome = outcome }
    }

    public struct WriteParams: Codable, Sendable, Equatable {
        public var path: String
        public var data: BlobRef
        public var mode: Int?
        public init(path: String, data: BlobRef, mode: Int? = nil) { self.path = path; self.data = data; self.mode = mode }
    }

    public struct AppendParams: Codable, Sendable, Equatable {
        public var path: String
        public var data: BlobRef
        public var mode: Int
        public init(path: String, data: BlobRef, mode: Int) { self.path = path; self.data = data; self.mode = mode }
    }

    public struct ListResult: Codable, Sendable {
        public var entries: Listing<HostDirEntry>
        public init(entries: Listing<HostDirEntry>) { self.entries = entries }
    }

    public struct KindResult: Codable, Sendable, Equatable {
        public var kind: HostPathKind
        public init(kind: HostPathKind) { self.kind = kind }
    }

    public struct IsExecutableResult: Codable, Sendable, Equatable {
        public var value: Bool
        public init(value: Bool) { self.value = value }
    }

    public struct MoveParams: Codable, Sendable, Equatable {
        public var from: String
        public var to: String
        public init(from: String, to: String) { self.from = from; self.to = to }
    }

    public struct RealpathResult: Codable, Sendable, Equatable {
        public var path: String
        public init(path: String) { self.path = path }
    }

    // MARK: - Processes

    public struct LoginPATHResult: Codable, Sendable, Equatable {
        public var path: String?
        public init(path: String? = nil) { self.path = path }
    }

    public struct LocateParams: Codable, Sendable, Equatable {
        public var name: String
        public var override: String?
        public var extraDirectories: [String]
        public init(name: String, override: String? = nil, extraDirectories: [String] = []) {
            self.name = name; self.override = override; self.extraDirectories = extraDirectories
        }
    }

    public struct LocateResult: Codable, Sendable, Equatable {
        public var path: String?
        public init(path: String? = nil) { self.path = path }
    }

    public struct RunParams: Codable, Sendable {
        public var executable: String
        public var args: Listing<String>
        public var cwd: String
        public var stdin: BlobRef?
        public var environment: [String: String]?
        public var terminateAfter: Double
        public var killAfter: Double
        public init(executable: String, args: Listing<String>, cwd: String, stdin: BlobRef? = nil, environment: [String: String]? = nil,
                    terminateAfter: Double, killAfter: Double) {
            self.executable = executable; self.args = args; self.cwd = cwd; self.stdin = stdin
            self.environment = environment; self.terminateAfter = terminateAfter; self.killAfter = killAfter
        }
    }

    public struct GitParams: Codable, Sendable {
        public var args: Listing<String>
        public var root: String
        public var stdin: BlobRef?
        public var readOnly: Bool
        public var terminateAfter: Double
        public var killAfter: Double
        public init(args: Listing<String>, root: String, stdin: BlobRef? = nil, readOnly: Bool, terminateAfter: Double, killAfter: Double) {
            self.args = args; self.root = root; self.stdin = stdin; self.readOnly = readOnly
            self.terminateAfter = terminateAfter; self.killAfter = killAfter
        }
    }

    /// The outcome of `proc.run` and `proc.git`. Output is always raw bytes in one blob (never inline JSON), even when empty:
    /// stdout followed by stderr, `stdoutLength` bytes of stdout. One blob means one claim, so a call can never be left
    /// holding half of its output.
    public struct RunResult: Codable, Sendable, Equatable {
        public var status: Int32
        public var output: BlobRef
        public var stdoutLength: Int
        public var timedOut: Bool
        public init(status: Int32, output: BlobRef, stdoutLength: Int, timedOut: Bool) {
            self.status = status; self.output = output; self.stdoutLength = stdoutLength; self.timedOut = timedOut
        }

        public static func make(_ run: HostRun, blobs: BlobStore, over channel: MuxChannel) async throws -> RunResult {
            var combined = Data(capacity: run.stdout.count + run.stderr.count)
            combined.append(run.stdout)
            combined.append(run.stderr)
            return RunResult(status: run.status, output: try await blobs.send(combined, over: channel),
                             stdoutLength: run.stdout.count, timedOut: run.timedOut)
        }

        public func hostRun(blobs: BlobStore, timeout: Double = 30) async throws -> HostRun {
            let combined = try await blobs.claim(output, timeout: timeout)
            guard stdoutLength >= 0, stdoutLength <= combined.count else { throw HostRPCError.blobMissing }
            let split = combined.startIndex + stdoutLength
            return HostRun(status: status, stdout: Data(combined[combined.startIndex..<split]),
                           stderr: Data(combined[split...]), timedOut: timedOut)
        }
    }
    public typealias GitResult = RunResult

    // MARK: - Streams

    public struct WatchStartParams: Codable, Sendable, Equatable {
        public var root: String
        public init(root: String) { self.root = root }
    }

    public struct WatchStartResult: Codable, Sendable, Equatable {
        public var watchID: UInt64
        /// Random per watch: a different epoch on resume (after a daemon restart) is answered with a fresh watch.
        public var epoch: UInt64
        /// The realpath-resolved root. Every path in this watch's batches is under it, and the rescan marker is `root + "/"`.
        public var root: String
        public init(watchID: UInt64, epoch: UInt64, root: String) { self.watchID = watchID; self.epoch = epoch; self.root = root }
    }

    public struct WatchAckParams: Codable, Sendable, Equatable {
        public var watchID: UInt64
        public var through: UInt64
        public init(watchID: UInt64, through: UInt64) { self.watchID = watchID; self.through = through }
    }

    /// `root` lets the daemon start a fresh watch when it no longer knows `watchID` (restart) or the epoch differs. Without it
    /// such a resume fails with `HostRPCError.unknownWatch`.
    public struct WatchResumeParams: Codable, Sendable, Equatable {
        public var watchID: UInt64
        public var epoch: UInt64
        public var after: UInt64
        public var root: String?
        public init(watchID: UInt64, epoch: UInt64, after: UInt64, root: String? = nil) {
            self.watchID = watchID; self.epoch = epoch; self.after = after; self.root = root
        }
        private enum CodingKeys: String, CodingKey { case watchID, epoch, after, root }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            watchID = try c.decode(UInt64.self, forKey: .watchID)
            epoch = try c.decode(UInt64.self, forKey: .epoch)
            after = try c.decode(UInt64.self, forKey: .after)
            root = try c.decodeIfPresent(String.self, forKey: .root)
        }
    }

    /// `resumed == true`: the same watch continues (missed batches were replayed, or one rescan batch on a gap) and
    /// `watchID`/`epoch` echo the request. `resumed == false`: the watch was gone, a fresh one on `root` replaced it with the
    /// returned id and epoch, and its first batch is a rescan of the root at seq 1 (the client resets its cursor).
    public struct WatchResumeResult: Codable, Sendable, Equatable {
        public var watchID: UInt64
        public var epoch: UInt64
        public var resumed: Bool
        public init(watchID: UInt64, epoch: UInt64, resumed: Bool) { self.watchID = watchID; self.epoch = epoch; self.resumed = resumed }
    }

    public struct WatchStopParams: Codable, Sendable, Equatable {
        public var watchID: UInt64
        public init(watchID: UInt64) { self.watchID = watchID }
    }

    /// A batch whose paths are exactly `[root + "/"]` (`WatchStartResult.root`) is a rescan: the client rescans the whole root and
    /// resets its seq cursor to that batch's seq (it can be lower than the last seq it saw, after a fresh watch).
    public struct WatchBatch: Codable, Sendable, Equatable {
        public var watchID: UInt64
        public var seq: UInt64
        public var paths: [String]
        public init(watchID: UInt64, seq: UInt64, paths: [String]) { self.watchID = watchID; self.seq = seq; self.paths = paths }
    }

    /// What `search.start` needs to run a `SearchEngine` on the host (open documents' overlays are applied by the client).
    /// Lists over 1,000 entries (`paths` can hold 100k) are blobs, like results (`Listing`).
    public struct SearchStartParams: Codable, Sendable {
        public var root: String
        public var query: SearchQuery
        public var paths: Listing<String>
        public var exclude: Listing<String>
        public var indexTruncated: Bool
        public var maxResults: Int
        public init(root: String, query: SearchQuery, paths: Listing<String>, exclude: Listing<String>, indexTruncated: Bool, maxResults: Int) {
            self.root = root; self.query = query; self.paths = paths; self.exclude = exclude
            self.indexTruncated = indexTruncated; self.maxResults = maxResults
        }
    }

    public struct SearchStartResult: Codable, Sendable, Equatable {
        public var searchID: UInt64
        public init(searchID: UInt64) { self.searchID = searchID }
    }

    public struct SearchCancelParams: Codable, Sendable, Equatable {
        public var searchID: UInt64
        public init(searchID: UInt64) { self.searchID = searchID }
    }

    public struct SearchBatchMessage: Codable, Sendable {
        public var searchID: UInt64
        public var batch: SearchBatch
        public init(searchID: UInt64, batch: SearchBatch) { self.searchID = searchID; self.batch = batch }
    }

    // MARK: - Resumable streams

    /// What a daemon-owned stream carries: a terminal, or an agent session.
    public enum StreamKind: String, Codable, Sendable { case pty, agent }

    /// Items of a stream channel are binary frames `seq: UInt64 BE | kind: UInt8 | payload` (`StreamFrame`), never longer than one
    /// mux frame. Kinds: 0 data, 1 end (JSON `{"status","detail"}`), 2 note (text, no seq of its own), 3 continued data. A pty's
    /// data items are bytes. An agent's data item is one `ProcessEvent` as JSON; an event longer than one item (half a stream channel's receive
    /// window, `Handshake.Windows.otherDefault / 2`, less the 9-byte header: the mux sends such an item in one delivery) is sent as kind-3 items of at most that size followed by a kind-0 item with the rest: a reader
    /// concatenates the payloads of kind-3 items up to and including the next kind 0 (`StreamItemAssembler`). After a gap, or an
    /// attach whose result says `gap` or not `atBoundary`, the reader discards everything up to and including the first kind-0 item,
    /// since the first items are the tail of a message whose head it never saw (`StreamItemAssembler(afterGap: result.gap || !result.atBoundary)`).
    /// An agent stream's skip note (`StreamItem.skippedNoteText`) is the exception: live items follow it from a message boundary,
    /// so the reader resets its assembler and discards only when the attach is not `atBoundary` (`afterGap: !result.atBoundary`).
    /// `after == nil`: live from the stream's current last seq, no replay. Otherwise everything after `after` that the ring still
    /// holds is replayed first (a `note` item first when the ring no longer reaches back to `after`). Except on an agent stream: when the
    /// ring does not reach back (`gap`) its replay is skipped, because the reader reloads the transcript then and would skip it all: it gets
    /// the note, then live items only, and `StreamAttachResult.lastSeq` is where they start.
    public struct StreamAttachParams: Codable, Sendable, Equatable {
        public var streamID: UUID
        public var epoch: UInt64
        public var after: UInt64?
        public init(streamID: UUID, epoch: UInt64, after: UInt64? = nil) { self.streamID = streamID; self.epoch = epoch; self.after = after }
    }

    /// `channel` is a mux channel the daemon opened (`Mux.openNew`); the client claims it with `Mux.open(channel)`. `lastSeq` is
    /// the newest seq the stream has produced. `gap`: the ring no longer reaches back to `after`; `oldest` is the first seq it
    /// still holds, and the replay starts there after a note item numbered `oldest - 1`.
    public struct StreamAttachResult: Codable, Sendable, Equatable {
        public var channel: UInt32
        public var epoch: UInt64
        public var lastSeq: UInt64
        public var gap: Bool
        public var oldest: UInt64
        /// False when the first item this attach delivers continues a message that began before it (the item at the attach
        /// cursor is a continued chunk): the reader must discard that message's tail (`StreamItemAssembler(afterGap:)`). True
        /// otherwise, and when a daemon does not say.
        public var atBoundary: Bool
        public init(channel: UInt32, epoch: UInt64, lastSeq: UInt64, gap: Bool, oldest: UInt64, atBoundary: Bool = true) {
            self.channel = channel; self.epoch = epoch; self.lastSeq = lastSeq; self.gap = gap; self.oldest = oldest
            self.atBoundary = atBoundary
        }

        private enum CodingKeys: String, CodingKey { case channel, epoch, lastSeq, gap, oldest, atBoundary }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            channel = try c.decode(UInt32.self, forKey: .channel)
            epoch = try c.decode(UInt64.self, forKey: .epoch)
            lastSeq = try c.decode(UInt64.self, forKey: .lastSeq)
            gap = try c.decode(Bool.self, forKey: .gap)
            oldest = try c.decode(UInt64.self, forKey: .oldest)
            atBoundary = try c.decodeIfPresent(Bool.self, forKey: .atBoundary) ?? true
        }
    }

    public struct StreamAckParams: Codable, Sendable, Equatable {
        public var streamID: UUID
        public var through: UInt64
        public init(streamID: UUID, through: UInt64) { self.streamID = streamID; self.through = through }
    }

    /// Closes this client's channel of the stream. The stream itself keeps running.
    public struct StreamCloseParams: Codable, Sendable, Equatable {
        public var streamID: UUID
        /// The channel being closed: only the subscriber on it is detached, so a close that arrives after a newer attach of the
        /// same stream (on one connection) leaves the new subscriber alone. Nil closes whichever subscriber the connection has.
        public var channel: UInt32?
        public init(streamID: UUID, channel: UInt32? = nil) { self.streamID = streamID; self.channel = channel }
    }

    // MARK: - Agent sessions

    /// What an agent session runs: the Claude CLI or an ACP agent, with what the host must offer it (`tools`).
    public enum AgentLaunch: Codable, Sendable, Equatable {
        case claude(LaunchConfiguration, tools: AlloyToolsRequest)
        case acp(RemoteACPLaunch, tools: AlloyToolsRequest)

        private enum CodingKeys: String, CodingKey { case type, launch, tools }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let tools = try c.decodeIfPresent(AlloyToolsRequest.self, forKey: .tools) ?? AlloyToolsRequest(mcp: false, hooks: false)
            switch try c.decode(String.self, forKey: .type) {
            case "claude": self = .claude(try c.decode(LaunchConfiguration.self, forKey: .launch), tools: tools)
            case "acp": self = .acp(try c.decode(RemoteACPLaunch.self, forKey: .launch), tools: tools)
            case let other:
                throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown agent backend \(other)")
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .claude(launch, tools):
                try c.encode("claude", forKey: .type); try c.encode(launch, forKey: .launch); try c.encode(tools, forKey: .tools)
            case let .acp(launch, tools):
                try c.encode("acp", forKey: .type); try c.encode(launch, forKey: .launch); try c.encode(tools, forKey: .tools)
            }
        }
    }

    /// Starts an agent session in the daemon. `root` is the project root the caller owns (refused as `takenOver` or
    /// `notAttached` otherwise). The stream (`kind == .agent`) carries every `ProcessEvent` as `WireCoding` JSON (one per data
    /// item; a longer one as continued items, see `StreamItemAssembler`) and ends with the agent's exit status.
    public struct AgentStartParams: Codable, Sendable, Equatable {
        public var root: String
        public var sessionID: UUID
        public var backend: AgentLaunch
        public init(root: String, sessionID: UUID, backend: AgentLaunch) { self.root = root; self.sessionID = sessionID; self.backend = backend }
    }

    public struct AgentStartResult: Codable, Sendable, Equatable {
        public var streamID: UUID
        public var epoch: UInt64
        public init(streamID: UUID, epoch: UInt64) { self.streamID = streamID; self.epoch = epoch }
    }

    /// `agent.attach` and `agent.stop`.
    public struct AgentSessionParams: Codable, Sendable, Equatable {
        public var sessionID: UUID
        public init(sessionID: UUID) { self.sessionID = sessionID }
    }

    /// `pending`: the `WireCoding` JSON of every permission request (`controlRequest`) the agent still waits on, oldest first.
    /// They are held apart from the stream's ring, so a long absence that overflowed the ring does not lose them. Attach to the
    /// stream first, then ask: a prompt is in `pending` before it is in the stream, so none can fall between the two.
    public struct AgentAttachResult: Codable, Sendable, Equatable {
        public var streamID: UUID
        public var epoch: UInt64
        /// "running" or "exited".
        public var status: String
        public var pending: [Data]
        public init(streamID: UUID, epoch: UInt64, status: String, pending: [Data]) {
            self.streamID = streamID; self.epoch = epoch; self.status = status; self.pending = pending
        }
    }

    public struct AgentSendParams: Codable, Sendable, Equatable {
        public var sessionID: UUID
        public var message: OutboundMessage
        public init(sessionID: UUID, message: OutboundMessage) { self.sessionID = sessionID; self.message = message }
    }

    public struct AgentListParams: Codable, Sendable, Equatable {
        public var root: String
        public init(root: String) { self.root = root }
    }

    /// `agent.whileAway`: the project (`root`) and, from a daemon that lists `whileAwayCursor` in its features, `after`: how many entries
    /// from the head of the log the client has already taken this pass (absent or nil: from the start), so a client that cannot clear yet
    /// still pages through all of them. An older client sends `root` alone and gets the first batch.
    public struct WhileAwayParams: Codable, Sendable, Equatable {
        public var root: String
        public var after: Int?
        public init(root: String, after: Int? = nil) { self.root = root; self.after = after }
    }

    /// The answer to `agent.whileAway`: one batch of the project's while-away log, oldest first (past `after`), at most 8 MiB of it. The
    /// client imports it, asks for the next until the answer is empty, and clears what it took (`agent.whileAwayClear`) once its ledger
    /// holds it.
    public struct WhileAwayResult: Codable, Sendable, Equatable {
        public var entries: [WhileAwayEntry]
        public init(entries: [WhileAwayEntry]) { self.entries = entries }
    }

    /// `agent.whileAwayClear`: drops the first `through` entries of the project's log (the ones the client imported; entries
    /// appended since stay).
    public struct WhileAwayClearParams: Codable, Sendable, Equatable {
        public var root: String
        public var through: Int
        public init(root: String, through: Int) { self.root = root; self.through = through }
    }

    // MARK: - Ptys

    /// Starts a shell on a pty inside the daemon. `root` is the project root the caller owns (refused as `takenOver` or
    /// `notAttached` otherwise). The environment is the daemon's own (minus `ALLOY_*`) with `envOverrides` on top. The stream
    /// (`kind == .pty`) carries the pty's output as data items, takes input as binary frames on its channel, and ends with the
    /// shell's exit status (128 + n when signaled). Its ring holds `min(terminalCap, max(64 KiB, scrollbackLines * 256))` bytes.
    public struct PtyStartParams: Codable, Sendable, Equatable {
        public var root: String
        public var paneID: UUID
        public var executable: String
        public var argv: [String]
        public var cwd: String
        public var envOverrides: [String: String]
        public var cols: Int
        public var rows: Int
        public var scrollbackLines: Int
        public init(root: String, paneID: UUID, executable: String, argv: [String], cwd: String, envOverrides: [String: String],
                    cols: Int, rows: Int, scrollbackLines: Int) {
            self.root = root; self.paneID = paneID; self.executable = executable; self.argv = argv; self.cwd = cwd
            self.envOverrides = envOverrides; self.cols = cols; self.rows = rows; self.scrollbackLines = scrollbackLines
        }
    }

    public struct PtyStartResult: Codable, Sendable, Equatable {
        public var streamID: UUID
        public var epoch: UInt64
        public var processID: Int32
        public init(streamID: UUID, epoch: UInt64, processID: Int32) { self.streamID = streamID; self.epoch = epoch; self.processID = processID }
    }

    public struct PtyResizeParams: Codable, Sendable, Equatable {
        public var streamID: UUID
        public var cols: Int
        public var rows: Int
        public init(streamID: UUID, cols: Int, rows: Int) { self.streamID = streamID; self.cols = cols; self.rows = rows }
    }

    public enum PtySignalName: String, Codable, Sendable { case hangup, interrupt, terminate, kill }

    /// Signals the shell's own process group (`PseudoTerminal.signalGroup`: the group of the process `pty.start` spawned, which a
    /// shell leads, not whichever job is in the foreground).
    public struct PtySignalParams: Codable, Sendable, Equatable {
        public var streamID: UUID
        public var signal: PtySignalName
        public init(streamID: UUID, signal: PtySignalName) { self.streamID = streamID; self.signal = signal }
    }

    public struct PtyListParams: Codable, Sendable, Equatable {
        public var root: String
        public init(root: String) { self.root = root }
    }

    public struct AgentInfo: Codable, Sendable, Equatable {
        public var sessionID: UUID
        public var streamID: UUID
        public var epoch: UInt64
        public var running: Bool
        public init(sessionID: UUID, streamID: UUID, epoch: UInt64, running: Bool) {
            self.sessionID = sessionID; self.streamID = streamID; self.epoch = epoch; self.running = running
        }
    }

    /// `host.stopSessions`: ends every pty and agent session of this user. `stopped` counts the sessions that were running.
    public struct StopSessionsResult: Codable, Sendable, Equatable {
        public var stopped: Int
        public init(stopped: Int) { self.stopped = stopped }
    }

    /// `host.sessions`: how many ptys and agent sessions are running.
    public struct SessionsResult: Codable, Sendable, Equatable {
        public var count: Int
        public init(count: Int) { self.count = count }
    }

    /// One pty of `pty.list`: running, or ended and not yet acknowledged.
    public struct PtyInfo: Codable, Sendable, Equatable {
        public var streamID: UUID
        public var epoch: UInt64
        public var paneID: UUID
        public var processID: Int32
        public var running: Bool
        public init(streamID: UUID, epoch: UInt64, paneID: UUID, processID: Int32, running: Bool) {
            self.streamID = streamID; self.epoch = epoch; self.paneID = paneID; self.processID = processID; self.running = running
        }
    }

    // MARK: - Daemon -> client requests

    public struct AcpFsReadParams: Codable, Sendable, Equatable {
        public var sessionID: UUID
        public var path: String
        public var line: Int?
        public var limit: Int?
        public init(sessionID: UUID, path: String, line: Int? = nil, limit: Int? = nil) {
            self.sessionID = sessionID; self.path = path; self.line = line; self.limit = limit
        }
    }

    public struct AcpFsReadResult: Codable, Sendable, Equatable {
        public var content: String
        public init(content: String) { self.content = content }
    }

    public struct AcpFsWriteParams: Codable, Sendable, Equatable {
        public var sessionID: UUID
        public var path: String
        public var content: String
        public init(sessionID: UUID, path: String, content: String) { self.sessionID = sessionID; self.path = path; self.content = content }
    }

    public struct AgentLeadingContextParams: Codable, Sendable, Equatable {
        public var sessionID: UUID
        public init(sessionID: UUID) { self.sessionID = sessionID }
    }

    public struct AgentLeadingContextResult: Codable, Sendable, Equatable {
        public var text: String?
        public init(text: String? = nil) { self.text = text }
    }

    public struct McpCallParams: Codable, Sendable, Equatable {
        public var sessionID: UUID
        public var message: JSONValue
        public init(sessionID: UUID, message: JSONValue) { self.sessionID = sessionID; self.message = message }
    }

    public struct McpCallResult: Codable, Sendable, Equatable {
        public var reply: JSONValue?
        public init(reply: JSONValue? = nil) { self.reply = reply }
    }

    public struct HookCallParams: Codable, Sendable, Equatable {
        public var sessionID: UUID
        public var event: String
        public var body: JSONValue
        public init(sessionID: UUID, event: String, body: JSONValue) { self.sessionID = sessionID; self.event = event; self.body = body }
    }

    public struct HookCallResult: Codable, Sendable, Equatable {
        public var reply: JSONValue
        public init(reply: JSONValue) { self.reply = reply }
    }
}
