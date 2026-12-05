import AlloyCore
import AlloyHighlight
import AlloyRPC
import Foundation
import MetalUICodeBuffer

/// What the manager reports to the UI side.
public enum LSPResult: Sendable {
    case diagnostics(path: String, version: Int?, items: [LSPDiagnostic])
    /// A server's state changed. `path` is one of the documents it serves (the first it was started for).
    case status(path: String, serverID: String, serverName: String, state: ServerState)
    /// Semantic tokens decoded (off the main actor) for the document text of buffer version `version`.
    case semanticTokens(path: String, version: Int, runs: [(Range<Int>, SyntaxToken)])
    /// Whether the server of `path` offers semantic tokens; sent when a probing request first learns it and when it changes.
    case semanticSupport(path: String, supported: Bool)
    /// The linters that actually run for `path` (those that are enabled and whose config files exist), in order.
    case linters(path: String, ids: [String])
    /// The features the servers of `path` offer (union of main and linters); sent when it changes.
    case features(path: String, FeatureSet)
    /// The server asked the client to apply a `WorkspaceEdit` (`workspace/applyEdit`), usually while running a command.
    /// The receiver applies it and calls `reply.answer`; an unanswered request is answered `applied: false` after 10 s,
    /// on shutdown or when the server goes away.
    case applyEdit(path: String, serverID: String, label: String?, edit: JSONValue, reply: ApplyEditReply)
}

/// The answer to a server's `workspace/applyEdit`. Resumes the server's request once; a second call is ignored and a
/// reply dropped without an answer answers `applied: false`.
public final class ApplyEditReply: @unchecked Sendable {
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var result: JSONValue?
        private var waiter: CheckedContinuation<JSONValue, Never>?

        @discardableResult
        func resolve(applied: Bool, failureReason: String?) -> Bool {
            var value: [String: JSONValue] = ["applied": .bool(applied)]
            if let failureReason { value["failureReason"] = .string(failureReason) }
            lock.lock()
            guard result == nil else { lock.unlock(); return false }
            let answer = JSONValue.object(value)
            result = answer
            let w = waiter
            waiter = nil
            lock.unlock()
            w?.resume(returning: answer)
            return true
        }

        func wait() async -> JSONValue {
            await withCheckedContinuation { (c: CheckedContinuation<JSONValue, Never>) in
                lock.lock()
                if let result { lock.unlock(); c.resume(returning: result); return }
                waiter = c
                lock.unlock()
            }
        }
    }

    let gate: Gate

    init(gate: Gate = Gate()) { self.gate = gate }

    public func answer(applied: Bool, failureReason: String? = nil) {
        gate.resolve(applied: applied, failureReason: failureReason)
    }

    deinit { gate.resolve(applied: false, failureReason: "the edit was not handled") }
}

/// Starts a server process: the config, the resolved executable path and the workspace root.
public struct ServerLauncher: Sendable {
    public var make: @Sendable (ServerConfig, String, URL) throws -> any RPCByteChannel & ServerExitObserving

    public init(make: @escaping @Sendable (ServerConfig, String, URL) throws -> any RPCByteChannel & ServerExitObserving) {
        self.make = make
    }

    /// The real launcher: a `ServerProcess` whose PATH is the login shell's merged into the app's own.
    public static func live(loginPATH: @escaping @Sendable () -> String?) -> ServerLauncher {
        ServerLauncher { config, resolved, root in
            var environment = ProcessInfo.processInfo.environment
            if let path = ClaudeLocator.mergePATH(login: loginPATH(), existing: environment["PATH"]) { environment["PATH"] = path }
            return try ServerProcess(executable: resolved, arguments: config.arguments, environment: environment,
                                     currentDirectory: root)
        }
    }
}

/// Owns the language servers of one workspace: one `LanguageServer` and `DocumentSync` per server id, started on
/// the first open of a document the server handles. Paths are the workspace's (project relative; an absolute path is
/// used as it is). All work happens on this actor, never on the main actor.
public actor LSPManager {
    private final class Entry: @unchecked Sendable {
        let config: ServerConfig
        let server: LanguageServer
        let sync: DocumentSync
        /// The document whose open started the server; status results name it.
        let representative: String
        var observer: Task<Void, Never>?
        var starter: Task<Void, Never>?
        /// `publishDiagnostics` params in arrival order, and the task that maps them one after the other.
        var inbox: AsyncStream<JSONValue>.Continuation?
        var diagnosticsTask: Task<Void, Never>?
        /// Whether the server ever pushed diagnostics; a server that did is not asked to pull them.
        var pushed = false
        var pullTasks: [String: Task<Void, Never>] = [:]
        /// The server's last reported state (set on the actor); a failed or missing linter is skipped for sync.
        var state: ServerState?
        /// The capabilities of the ready server; nil while it is not ready.
        var capabilities: ServerCapabilities?
        /// The document the last `workspace/executeCommand` ran for; a `workspace/applyEdit` that follows names it.
        var lastCommandPath: String?
        /// `workspace/applyEdit` requests waiting for the UI's answer.
        var pendingEdits: [UUID: ApplyEditReply.Gate] = [:]
        func failPendingEdits(_ reason: String) {
            let gates = pendingEdits.values
            pendingEdits = [:]
            for gate in gates { gate.resolve(applied: false, failureReason: reason) }
        }
        var isDead: Bool {
            switch state {
            case .failed, .notInstalled: return true
            default: return false
            }
        }
        init(config: ServerConfig, server: LanguageServer, sync: DocumentSync, representative: String) {
            self.config = config
            self.server = server
            self.sync = sync
            self.representative = representative
        }
    }

    /// The replacements of the document since `base`, so a diagnostic set published for an older version can be moved
    /// to a newer one (the main actor's buffer does the same for the single set v1 yields).
    private struct EditLog {
        struct Span { var start: Int; var end: Int; var length: Int }
        var base: UInt64
        var spans: [Span] = []
        static let limit = 4096
        /// Old spans go in chunks of this size, never one `removeFirst` per keystroke.
        static let chunk = 512
        static let trimChunk = 16
        var tip: UInt64 { base + UInt64(spans.count) }

        mutating func reset(to version: UInt64) {
            base = version
            if !spans.isEmpty { spans = [] }
        }

        mutating func append(_ edits: [CodeEdit], after: UInt64) {
            for edit in edits {
                guard edit.version == tip + 1 else { reset(to: after); return }
                spans.append(Span(start: edit.range.lowerBound, end: edit.range.upperBound, length: edit.newText.utf8.count))
            }
            if tip != after { reset(to: after); return }
            if spans.count > Self.limit + Self.chunk { drop(Self.chunk) }
        }

        private mutating func drop(_ count: Int) {
            spans.removeFirst(count)
            base += UInt64(count)
        }

        /// Forgets the spans before `version` (nothing older is still needed), once at least a chunk of them can go.
        mutating func trim(before version: UInt64) {
            guard version > base, version <= tip, version - base >= UInt64(Self.trimChunk) else { return }
            drop(Int(version - base))
        }

        /// `offset` of `from` as of `to`; nil when the log does not reach (same rules as `CodeBuffer.map`).
        func map(_ offset: Int, from: UInt64, to: UInt64, after: Bool) -> Int? {
            guard from <= to, from >= base, to <= tip else { return nil }
            var o = offset
            for i in Int(from - base)..<Int(to - base) {
                let e = spans[i]
                if o < e.start { continue }
                if o >= e.end && !(o == e.start && e.start == e.end) { o += e.length - (e.end - e.start) }
                else if e.start == e.end { o = after ? e.start + e.length : e.start }
                else if o == e.start { o = e.start }
                else { o = after ? e.start + e.length : e.start }
            }
            return o
        }
    }

    private struct Tracked {
        /// The main server; nil for a file only linters apply to.
        var serverID: String?
        var linterIDs: [String] = []
        var languageID: String
        var snapshot: CodeSnapshot
        var log: EditLog
        /// The main server first, then the linters.
        var members: [String] { (serverID.map { [$0] } ?? []) + linterIDs }
        init(serverID: String?, linterIDs: [String] = [], languageID: String, snapshot: CodeSnapshot, log: EditLog? = nil) {
            self.serverID = serverID
            self.linterIDs = linterIDs
            self.languageID = languageID
            self.snapshot = snapshot
            self.log = log ?? EditLog(base: snapshot.version)
        }
    }

    /// What one server last published for a document: the version it was for, and the items at that version.
    private struct ServerSet {
        var version: Int
        var items: [LSPDiagnostic]
    }

    public nonisolated let results: AsyncStream<LSPResult>
    private let continuation: AsyncStream<LSPResult>.Continuation
    private let root: URL
    private var registry: ServerRegistry
    private let locator: ServerLocator
    private let launcher: ServerLauncher
    private var entries: [String: Entry] = [:]
    private var tracked: [String: Tracked] = [:]
    /// path -> server id -> the set that server last published (already converted with v1's version mapping).
    private var diagnostics: [String: [String: ServerSet]] = [:]
    private let probe: ConfigProbe
    /// The project host's filesystem. `fs.isLocal` is the one test for "this Mac": a local project reads directly.
    let fs: any HostFileSystem
    /// (folder, server id) -> whether the linter's config files exist; cleared on `reload`.
    private var probed: [String: Bool] = [:]
    /// Servers whose command could not be found, reported once until the next `reload`.
    private var missing: Set<String> = []
    private var isShutDown = false
    /// Servers being stopped after a reload; their documents wait for the stop to finish before the replacement starts.
    private var restarting: Set<String> = []
    /// Stops running off the command path (a slow server must not hold up the others).
    private var pendingStops: [Int: Task<Void, Never>] = [:]
    private var nextStopToken = 0
    /// Unused linters waiting out the idle delay before they stop.
    private var idleStops: [String: Task<Void, Never>] = [:]
    /// Linters that failed; not launched again until the next `reload`.
    private var failedLinters: Set<String> = []
    /// The effective linter ids last reported per path.
    private var reportedLinters: [String: [String]] = [:]
    private var reportedFeatures: [String: FeatureSet] = [:]
    /// How long an unused linter keeps running before it is stopped (a file using it may reopen meanwhile).
    private let linterIdleDelay: Duration

    /// Test hook: the number of stops not yet pruned.
    func pendingStopCount() -> Int { pendingStops.count }

    /// Test hook: whether a server entry for `id` exists.
    func hasEntry(id: String) -> Bool { entries[id] != nil }

    public init(root: URL, registry: ServerRegistry, locator: ServerLocator, launcher: ServerLauncher,
                probe: ConfigProbe = .live, fs: any HostFileSystem, linterIdleDelay: Duration = .seconds(10)) {
        self.fs = fs
        self.linterIdleDelay = linterIdleDelay
        self.probe = probe
        self.root = root
        self.registry = registry
        self.locator = locator
        self.launcher = launcher
        (results, continuation) = AsyncStream<LSPResult>.makeStream()
    }

    // MARK: - Documents

    public func documentOpened(path: String, snapshot: CodeSnapshot) async {
        guard !isShutDown else { return }
        let languageID = registry.languageID(forPath: path)
        let main = languageID == nil ? nil : registry.server(forPath: path)
        guard main != nil || !registry.linters(forPath: path).isEmpty else {
            await untrack(path)
            return
        }
        guard snapshot.utf8Count <= DocumentSync.maxFileBytes else {
            await untrack(path)   // too large for a server (and a tracked one that grew leaves it)
            return
        }
        let old = tracked[path]
        if let old, let oldID = old.serverID, oldID != main?.id {
            semantic[path]?.base = nil
            diagnostics[path]?[oldID] = nil
            await entries[oldID]?.sync.close(uri: uri(path))
        }
        // A fresh open is a resync: the edit log starts over. The old linters stay until they are reconciled below.
        tracked[path] = Tracked(serverID: main?.id, linterIDs: old?.linterIDs ?? [], languageID: languageID ?? "", snapshot: snapshot)
        if let config = main, let languageID, !restarting.contains(config.id), let entry = await entry(for: config, path: path) {
            // The lookup suspended this actor: the document may be gone, or moved to another server, meanwhile.
            guard !isShutDown, let latest = tracked[path], latest.serverID == config.id else { return }
            await entry.sync.open(uri: uri(path), languageID: languageID, snapshot: latest.snapshot)
            schedulePull(path: path, entry: entry)
        }
        await reconcileLinters(path: path, onlyNew: false)
        reportFeatures(path: path)
    }

    public func documentChanged(path: String, change: DocumentChange) async {
        guard tracked[path] != nil else { return }
        // Only a document with two or more live servers needs the log (to move an older set forward); a member that is
        // missing, failed or dead costs nothing here. The log is changed in place: a copy of `tracked[path]` would copy
        // its spans on every keystroke, so no copy may be alive when it is appended to.
        let needsLog: Bool
        let targets: [Entry]
        do {
            guard let current = tracked[path] else { return }
            needsLog = liveMemberCount(current) >= 2
            targets = syncTargets(current)
        }
        switch change {
        case .edits(let edits, let after):
            tracked[path]?.snapshot = after
            if needsLog { tracked[path]?.log.append(edits, after: after.version) } else { tracked[path]?.log.reset(to: after.version) }
        case .resync(let snapshot):
            tracked[path]?.snapshot = snapshot
            tracked[path]?.log.reset(to: snapshot.version)
        }
        // Tokens of the old text are no use; the view asks again after its debounce.
        if let state = semantic[path] {
            // A document that has not yet learned whether its server offers tokens asks again at once (the wait for a
            // server that is still starting costs nothing); the others wait for the view's debounce.
            if state.reportedSupport == nil { requestSemanticTokens(path: path) } else { state.task?.cancel() }
        }
        for entry in targets {
            await entry.sync.apply(uri: uri(path), change: change)
            schedulePull(path: path, entry: entry)
        }
    }

    public func documentSaved(path: String) async {
        guard let doc = tracked[path] else { return }
        for entry in syncTargets(doc) { await entry.sync.saved(uri: uri(path)) }
    }

    public func documentClosed(path: String) async {
        await untrack(path)
    }

    /// The running entries that take sync for `doc`: the main server's, then each linter's that is not failed.
    private func syncTargets(_ doc: Tracked) -> [Entry] {
        var list: [Entry] = []
        if let id = doc.serverID, let main = entries[id] { list.append(main) }
        for id in doc.linterIDs { if let linter = entries[id], !linter.isDead { list.append(linter) } }
        return list
    }

    private func isLive(_ id: String) -> Bool {
        guard let entry = entries[id] else { return false }
        return !entry.isDead
    }

    /// How many of `doc`'s servers are running and not dead (no allocation: this runs per keystroke).
    private func liveMemberCount(_ doc: Tracked) -> Int {
        var n = 0
        if let id = doc.serverID, isLive(id) { n += 1 }
        for id in doc.linterIDs where isLive(id) { n += 1 }
        return n
    }

    private func untrack(_ path: String) async {
        reportedLinters[path] = nil
        reportedFeatures[path] = nil
        dropSemantic(path: path)
        diagnostics[path] = nil
        guard let doc = tracked.removeValue(forKey: path) else { return }
        for id in doc.members {
            entries[id]?.pullTasks.removeValue(forKey: path)?.cancel()
            await entries[id]?.sync.close(uri: uri(path))
        }
        for id in doc.linterIDs { releaseIfUnused(id) }
    }

    /// A linter no tracked path lists any more stops once it has been unused for `linterIdleDelay` (a file using it may
    /// reopen meanwhile, which cancels the stop); a later open starts it again once the stop has finished.
    private func releaseIfUnused(_ id: String) {
        guard let entry = entries[id], entry.config.role == .linter, !isListed(id), idleStops[id] == nil else { return }
        let delay = linterIdleDelay
        idleStops[id] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.stopIdle(id, entry)
        }
    }

    private func isListed(_ id: String) -> Bool { tracked.values.contains { $0.linterIDs.contains(id) } }

    private func cancelIdleStop(_ id: String) { idleStops.removeValue(forKey: id)?.cancel() }

    private func stopIdle(_ id: String, _ entry: Entry) {
        guard !Task.isCancelled, !isShutDown else { return }
        idleStops[id] = nil
        guard entries[id] === entry, !isListed(id) else { return }
        entries[id] = nil
        restarting.insert(id)
        scheduleStop(entry)
    }

    /// Stops `entry` off the command path, then starts its replacement for the documents that still belong to it. The
    /// task removes itself from `pendingStops` when done, so the table does not grow.
    private func scheduleStop(_ entry: Entry) {
        let id = entry.config.id
        let token = nextStopToken
        nextStopToken += 1
        pendingStops[token] = Task { [weak self] in
            await self?.stop([entry])
            await self?.finishRestart(id)
            await self?.stopFinished(token)
        }
    }

    private func stopFinished(_ token: Int) { pendingStops[token] = nil }

    // MARK: - Linters

    private func linterLanguageID(_ config: ServerConfig, path: String) -> String {
        let name = (path as NSString).lastPathComponent
        if config.fileNames.contains(name) { return config.languageID }
        let ext = (name as NSString).pathExtension.lowercased()
        if let id = config.languageIDs[ext] { return id }
        // A linter that names no ids of its own (efm) sends the id the registry knows for the file, not its own default.
        if config.languageIDs.isEmpty, let known = registry.languageID(forPath: path) { return known }
        return config.languageID
    }

    /// The linters of `path` that are enabled and whose config files exist. Filesystem checks run off this actor and
    /// are cached per (folder, server id); nothing suspends when every answer is known.
    private func applicableLinters(path: String) async -> [ServerConfig] {
        await configuredLinters(path: path).filter { !missing.contains($0.id) }
    }

    /// The linters whose config files exist, including those whose command is missing (the header still names them).
    private func configuredLinters(path: String) async -> [ServerConfig] {
        let candidates = registry.linters(forPath: path)
        guard !candidates.isEmpty else { return [] }
        let folder = uri(path).deletingLastPathComponent().path
        func key(_ c: ServerConfig) -> String { folder + "\u{0}" + c.id }
        let unknown = candidates.filter { !$0.requiresConfigFiles.isEmpty && probed[key($0)] == nil }
        if !unknown.isEmpty {
            let probe = probe, root = root, generation = resolveGeneration
            let found: [(String, Bool)]
            if probe.isLocal {
                found = await Task.detached(priority: .userInitiated) {
                    unknown.map { ($0.id, probe.hasConfig(for: path, names: $0.requiresConfigFiles, root: root)) }
                }.value
            } else {
                var answers: [(String, Bool)] = []
                for c in unknown { answers.append((c.id, await probe.hasConfigAsync(for: path, names: c.requiresConfigFiles, root: root))) }
                found = answers
            }
            if generation == resolveGeneration {
                for (id, hit) in found { probed[folder + "\u{0}" + id] = hit }
            }
        }
        return candidates.filter { $0.requiresConfigFiles.isEmpty || probed[key($0)] == true }
    }

    /// Brings the linters of `path` in line with the registry: those that no longer apply get `didClose` and lose their
    /// diagnostics; the others are opened (`onlyNew`: only those the document did not have, or that have no server yet).
    private func reconcileLinters(path: String, onlyNew: Bool) async {
        guard tracked[path] != nil else { return }
        let generation = resolveGeneration
        let configured = await configuredLinters(path: path)
        // A reload during the probe has its own pass over this path with the new registry.
        guard !isShutDown, generation == resolveGeneration, let doc = tracked[path] else { return }
        defer { reportFeatures(path: path) }
        reportLinters(path: path, ids: configured.map(\.id))
        let wanted = configured.filter { !missing.contains($0.id) }
        let ids = wanted.map(\.id)
        let previous = doc.linterIDs
        tracked[path]?.linterIDs = ids
        for id in previous where !ids.contains(id) {
            if let live = entries[id] {
                live.pullTasks.removeValue(forKey: path)?.cancel()
                await live.sync.close(uri: uri(path))
            }
            clearDiagnostics(path: path, server: id)
            releaseIfUnused(id)
        }
        for config in wanted {
            cancelIdleStop(config.id)
            if onlyNew, previous.contains(config.id), entries[config.id] != nil || restarting.contains(config.id) { continue }
            guard !restarting.contains(config.id), let entry = await entry(for: config, path: path), !entry.isDead else { continue }
            guard !isShutDown, let latest = tracked[path], latest.linterIDs.contains(config.id) else { return }
            await entry.sync.open(uri: uri(path), languageID: linterLanguageID(config, path: path), snapshot: latest.snapshot)
            schedulePull(path: path, entry: entry)
        }
    }

    /// Yields the union of the capabilities of `path`'s live servers when it differs from the last report.
    private func reportFeatures(path: String) {
        guard let doc = tracked[path] else { return }
        var set = FeatureSet()
        for id in doc.members {
            if let entry = entries[id], !entry.isDead, let caps = entry.capabilities { set.formUnion(FeatureSet(caps)) }
        }
        guard reportedFeatures[path, default: FeatureSet()] != set else { return }
        reportedFeatures[path] = set
        continuation.yield(.features(path: path, set))
    }

    private func reportLinters(path: String, ids: [String]) {
        guard reportedLinters[path] != ids else { return }   // the first report of a path counts, even an empty one
        reportedLinters[path] = ids
        continuation.yield(.linters(path: path, ids: ids))
    }

    // MARK: - Lifecycle

    /// Stops every server (`shutdown`, `exit`, then the process). The manager takes no documents afterwards.
    public func shutdownAll() async {
        isShutDown = true
        let all = Array(entries.values)
        entries = [:]
        tracked = [:]
        diagnostics = [:]
        let earlier = Array(pendingStops.values)
        pendingStops = [:]
        for task in idleStops.values { task.cancel() }
        idleStops = [:]
        reportedLinters = [:]
        await stop(all)
        for task in earlier { await task.value }
    }

    /// Applies a new registry: servers whose config changed (or that were removed or disabled) are stopped in the
    /// background, and only once they are gone do their documents move to the replacement, which starts lazily.
    /// Unchanged servers keep running and keep taking edits meanwhile.
    public func reload(registry new: ServerRegistry) async {
        guard !isShutDown else { return }
        locator.invalidate()
        resolvedCommands = [:]
        resolveGeneration += 1
        probed = [:]
        registry = new
        missing = []
        failedLinters = []
        var stale: [Entry] = []
        // A failed linter is forgotten here: its dead entry goes too, so it gets a fresh start.
        for (id, entry) in entries where new.all.first(where: { $0.id == id }) != entry.config
            || (entry.config.role == .linter && entry.isDead) {
            cancelIdleStop(id)
            stale.append(entry)
            entries[id] = nil
            restarting.insert(id)
        }
        for (path, doc) in tracked.sorted(by: { $0.key < $1.key }) {
            let languageID = new.languageID(forPath: path)
            let config = languageID == nil ? nil : new.server(forPath: path)
            guard config != nil || !new.linters(forPath: path).isEmpty else {
                tracked[path] = nil
                diagnostics[path] = nil
                reportedLinters[path] = nil
                dropSemantic(path: path)
                for id in doc.members { if let live = entries[id] { await live.sync.close(uri: uri(path)) } }
                for id in doc.linterIDs { releaseIfUnused(id) }
                continue
            }
            // Same server: running (kept) or waiting for its restart. One that was missing gets another try below.
            if config?.id == doc.serverID, config.map({ entries[$0.id] != nil || restarting.contains($0.id) }) ?? true {
                await reconcileLinters(path: path, onlyNew: true)
                continue
            }
            if let oldID = doc.serverID, oldID != config?.id {
                diagnostics[path]?[oldID] = nil
                if let live = entries[oldID] { await live.sync.close(uri: uri(path)) }
                semantic[path]?.base = nil
            }
            if var current = tracked[path] {
                current.serverID = config?.id
                current.languageID = languageID ?? ""
                tracked[path] = current
            }
            if let oldID = doc.serverID, oldID != config?.id { yieldUnion(path: path) }
            if let config, let languageID, !restarting.contains(config.id), let entry = await entry(for: config, path: path),
               let latest = tracked[path], latest.serverID == config.id {
                await entry.sync.open(uri: uri(path), languageID: languageID, snapshot: latest.snapshot)
                // The other server never issued the old one's result ids.
                if semantic[path] != nil { semantic[path]?.base = nil; requestSemanticTokens(path: path) }
            }
            await reconcileLinters(path: path, onlyNew: true)
        }
        for entry in stale { scheduleStop(entry) }
    }

    /// The old instance of `id` is gone: start its replacement for the documents that still belong to it.
    private func finishRestart(_ id: String) async {
        restarting.remove(id)
        for path in tracked.keys.sorted() {
            // A reload during an await below may have stopped the instance made here and marked `id` as restarting again;
            // its own `finishRestart` takes over, and this one must not make a second instance meanwhile.
            guard !isShutDown, !restarting.contains(id) else { return }
            guard let doc = tracked[path], doc.members.contains(id) else { continue }
            let isMain = doc.serverID == id
            let found = isMain ? registry.server(forPath: path) : registry.linters(forPath: path).first { $0.id == id }
            guard let config = found, config.id == id else { continue }
            let languageID = isMain ? registry.languageID(forPath: path) : linterLanguageID(config, path: path)
            guard let languageID else { continue }
            guard let entry = await entry(for: config, path: path), !entry.isDead else { continue }
            guard !isShutDown, !restarting.contains(id), entries[id] === entry,
                  let latest = tracked[path], latest.members.contains(id) else { continue }
            await entry.sync.open(uri: uri(path), languageID: languageID, snapshot: latest.snapshot)
            schedulePull(path: path, entry: entry)
            // The new instance never issued the old one's result ids.
            if isMain, semantic[path] != nil { semantic[path]?.base = nil; requestSemanticTokens(path: path) }
            await restartGate?()
        }
        // Documents the registry no longer gives to any server were dropped at reload; nothing else to do.
    }

    private var restartGate: (@Sendable () async -> Void)?
    /// Test hook: runs after each document `finishRestart` opened on the replacement server.
    func setRestartGate(_ gate: (@Sendable () async -> Void)?) { restartGate = gate }

    // MARK: - Semantic tokens

    private struct SemanticDoc {
        var task: Task<Void, Never>?
        /// Tells the current request from a superseded one.
        var sequence = 0
        /// Only kept when the server offers delta and gave a result id: otherwise it could never be used.
        var base: SemanticBase?
        var reportedSupport: Bool?
    }

    /// The documents that asked for tokens.
    private var semantic: [String: SemanticDoc] = [:]
    private var semanticGate: (@Sendable () async -> Void)?

    /// Test hook: runs after a reply arrived and before it is checked against the document's version.
    func setSemanticGate(_ gate: (@Sendable () async -> Void)?) { semanticGate = gate }
    /// Test hook: the number of integers kept as the delta base of `path`.
    func semanticBaseSize(path: String) -> Int? { semantic[path]?.base?.data.count }

    /// Asks for the semantic tokens of `path` once the server has its text, and reports them as an
    /// `LSPResult.semanticTokens` (decoded off this actor). A request still in flight is cancelled first (the server is
    /// told); a later edit of the document cancels it too, since its answer would be for older text. A `probe` also
    /// reports whether the server offers tokens at all (`.semanticSupport`); nothing is asked of one that does not.
    public func requestSemanticTokens(path: String, probe: Bool = false) {
        guard let doc = tracked[path] else { return }
        var state = semantic[path] ?? SemanticDoc()
        // Tasks of one document run one after the other: the superseded task, cancelled, ends promptly, but its reply may
        // still move the delta base, and this request must read the base only after that.
        let previous = state.task
        previous?.cancel()
        state.sequence += 1
        if probe { state.reportedSupport = nil }
        let sequence = state.sequence
        state.task = Task { [weak self] in
            await previous?.value
            await self?.runSemantic(path: path, serverID: doc.serverID, sequence: sequence)
        }
        semantic[path] = state
    }

    private func dropSemantic(path: String) {
        semantic.removeValue(forKey: path)?.task?.cancel()
    }

    /// The server restarted: its result ids mean nothing, so ask again for every document that wants tokens.
    private func resetSemantic(forServer id: String) {
        for path in semantic.keys where tracked[path]?.serverID == id {
            semantic[path]?.base = nil
            requestSemanticTokens(path: path)
        }
    }

    /// `workspace/semanticTokens/refresh`: the server's tokens changed (it finished indexing, say).
    private func refreshSemantic(forServer id: String) {
        for path in semantic.keys where tracked[path]?.serverID == id { requestSemanticTokens(path: path) }
    }

    private func reportSupport(_ supported: Bool, path: String, sequence: Int) {
        guard semantic[path]?.sequence == sequence, semantic[path]?.reportedSupport != supported else { return }
        semantic[path]?.reportedSupport = supported
        continuation.yield(.semanticSupport(path: path, supported: supported))
    }

    /// The server's connection once it is ready, without polling: waits on its state changes. The state before the first
    /// start is `.stopped`, which is not an end; a `.stopped` after that is.
    private static func readyConnection(_ server: LanguageServer) async -> JSONRPCConnection? {
        var first = true
        for await state in await server.stateChanges {
            defer { first = false }
            switch state {
            case .ready: return try? await server.connection()
            case .starting: continue
            case .stopped where first: continue
            default: return nil
            }
        }
        return nil
    }

    private func runSemantic(path: String, serverID: String?, sequence: Int) async {
        guard !Task.isCancelled, let target = requestTarget(path: path), tracked[path]?.serverID == serverID else { return }
        guard let rpc = await Self.readyConnection(target.server), !Task.isCancelled,
              let caps = await target.server.capabilities else { return }
        guard let legend = caps.semanticTokens else {
            reportSupport(false, path: path, sequence: sequence)
            return
        }
        reportSupport(true, path: path, sequence: sequence)
        await target.sync.waitUntilSent()
        guard !Task.isCancelled, let now = requestTarget(path: path), semantic[path]?.sequence == sequence else { return }
        let snapshot = now.snapshot
        let base = semantic[path]?.base
        var method = "textDocument/semanticTokens/full"
        var isDelta = false
        var params: [String: JSONValue] = ["textDocument": .object(["uri": .string(target.uri.absoluteString)])]
        if caps.semanticTokensDelta, let base {
            method += "/delta"
            isDelta = true
            params["previousResultId"] = .string(base.resultID)
        }
        let reply: JSONValue
        do {
            reply = try await rpc.request(method, .object(params))
        } catch {
            // A cancelled request says nothing about the server's state; any other failure (a timeout, ContentModified,
            // an error on a stale id) means the base may be wrong. It is dropped, and a failed delta, if still wanted, is
            // asked again once as a full request (a failed full request waits for the next edit).
            if !Task.isCancelled, !(error is CancellationError) {
                semantic[path]?.base = nil
                if isDelta, semantic[path]?.sequence == sequence { requestSemanticTokens(path: path) }
            }
            return
        }
        await semanticGate?()
        let previous = isDelta ? base?.data : nil
        let keep = caps.semanticTokensDelta, encoding = caps.positionEncoding
        let processed = await Task.detached(priority: .userInitiated) {
            SemanticTokens.process(reply, previous: previous, legend: legend, snapshot: snapshot, encoding: encoding, keepData: keep)
        }.value
        guard let processed else {
            // A delta that did not fit (or a malformed reply): forget the base and ask for the whole thing.
            semantic[path]?.base = nil
            if isDelta, semantic[path]?.sequence == sequence { requestSemanticTokens(path: path) }
            return
        }
        // The server's cache moved with this reply whether or not the colours are still wanted, so the base follows it.
        if let id = processed.resultID, let data = processed.data { semantic[path]?.base = SemanticBase(resultID: id, data: data) }
        else { semantic[path]?.base = nil }
        guard !isShutDown, semantic[path]?.sequence == sequence, tracked[path]?.snapshot.version == snapshot.version else { return }
        continuation.yield(.semanticTokens(path: path, version: Int(snapshot.version), runs: processed.runs))
    }

    // MARK: - Servers

    private func stop(_ list: [Entry]) async {
        for entry in list {
            entry.failPendingEdits("the language server was stopped")
            entry.observer?.cancel()
            entry.inbox?.finish()
            entry.diagnosticsTask?.cancel()
            for task in entry.pullTasks.values { task.cancel() }
            entry.pullTasks = [:]
        }
        await withTaskGroup(of: Void.self) { group in
            for entry in list {
                let starter = entry.starter, server = entry.server, sync = entry.sync
                starter?.cancel()
                group.addTask {
                    await server.shutdown()
                    // A start that had not begun yet may have launched the server after the shutdown above.
                    await starter?.value
                    if await server.state != .stopped { await server.shutdown() }
                    // Nothing will start this server again: free the pump and whoever waits for it to have sent.
                    await sync.shutdown()
                }
            }
        }
        for entry in list {
            continuation.yield(.status(path: entry.representative, serverID: entry.config.id, serverName: entry.config.name, state: .stopped))
        }
    }

    /// Command lookups (the login shell, `xcrun`) can take seconds, so they run off this actor; only hits are kept here.
    private var resolvedCommands: [String: String] = [:]
    private var resolveGeneration = 0

    private func resolveCommand(_ command: String) async -> String? {
        if let hit = resolvedCommands[command] { return hit }
        let locator = locator, generation = resolveGeneration
        let found = await locator.resolveAsync(command)
        if let found, generation == resolveGeneration { resolvedCommands[command] = found }
        return found
    }

    /// Test hook: the number of commands whose path is cached.
    func resolvedCommandCount() -> Int { resolvedCommands.count }

    /// The running entry for `config`, created (and started in the background) on first use. Nil when the
    /// server's command cannot be found, or when the state changed while it was looked up.
    private func entry(for config: ServerConfig, path: String) async -> Entry? {
        if let existing = entries[config.id] { return existing }
        if missing.contains(config.id) || failedLinters.contains(config.id) { return nil }
        let found = await resolveCommand(config.command)
        // The lookup suspended this actor: a reload, a quit or another caller may have changed the picture.
        guard !isShutDown, !restarting.contains(config.id), registry.all.contains(config) else { return nil }
        if let existing = entries[config.id] { return existing }
        guard let resolved = found else {
            if missing.insert(config.id).inserted {
                continuation.yield(.status(path: path, serverID: config.id, serverName: config.name,
                                           state: .notInstalled(command: config.command)))
            }
            return nil
        }
        let root = self.root, launcher = self.launcher
        let server = LanguageServer(config: config, root: root, launcher: { try launcher.make(config, resolved, root) })
        let sync = DocumentSync(server: server)
        let entry = Entry(config: config, server: server, sync: sync, representative: path)
        entries[config.id] = entry
        let cont = continuation, name = config.name, id = config.id
        entry.observer = Task { [weak self, weak entry] in
            var first = true
            for await state in await server.stateChanges {
                defer { first = false }
                if first && state == .stopped { continue }
                cont.yield(.status(path: path, serverID: id, serverName: name, state: state))
                if let entry { await self?.noteState(state, of: entry) }
            }
        }
        let (incoming, inbox) = AsyncStream<JSONValue>.makeStream()
        entry.inbox = inbox
        entry.diagnosticsTask = Task { [weak self, weak entry] in
            for await params in incoming {
                guard let self, let entry else { return }
                await self.publish(params, from: entry)
            }
        }
        entry.starter = Task { [weak self, weak entry] in
            let serverID = config.id
            await server.setOnNotification { [weak self] method, params in
                if method == "textDocument/publishDiagnostics", let params { inbox.yield(params) }
                if method == "workspace/semanticTokens/refresh" { Task { await self?.refreshSemantic(forServer: serverID) } }
            }
            await server.setOnApplyEdit { [weak self, weak entry] params in
                guard let self, let entry else { return .object(["applied": .bool(false), "failureReason": .string("client is closing")]) }
                return await self.handleApplyEdit(params, from: entry)
            }
            await server.setOnRestart { [weak self, weak entry] in
                await sync.reopenAll()
                if let self, let entry {
                    await self.pullAll(entry)
                    await self.resetSemantic(forServer: entry.config.id)
                }
            }
            if Task.isCancelled { return }
            await server.start()
        }
        return entry
    }

    /// How long a server's `workspace/applyEdit` waits for the UI before it is answered `applied: false`.
    static let applyEditTimeout: Duration = .seconds(10)

    private func handleApplyEdit(_ params: JSONValue?, from entry: Entry) async -> JSONValue {
        func refuse(_ reason: String) -> JSONValue { .object(["applied": .bool(false), "failureReason": .string(reason)]) }
        guard !isShutDown, entries[entry.config.id] === entry, let edit = params?["edit"] else { return refuse("nothing to apply") }
        let path = entry.lastCommandPath.flatMap { tracked[$0] != nil ? $0 : nil }
            ?? tracked.keys.sorted().first { tracked[$0]?.members.contains(entry.config.id) == true } ?? entry.representative
        let key = UUID()
        // The reply object goes to the receiver only; this side keeps the gate, so a reply dropped unanswered resolves it.
        let gate = { () -> ApplyEditReply.Gate in
            let reply = ApplyEditReply()
            continuation.yield(.applyEdit(path: path, serverID: entry.config.id, label: params?["label"]?.stringValue, edit: edit, reply: reply))
            return reply.gate
        }()
        entry.pendingEdits[key] = gate
        let limit = Self.applyEditTimeout
        let timer = Task {
            try? await Task.sleep(for: limit)
            gate.resolve(applied: false, failureReason: "timed out")
        }
        let answer = await gate.wait()
        timer.cancel()
        entry.pendingEdits[key] = nil
        return answer
    }

    // MARK: - Diagnostics

    /// A server's state changed. One that went dead (failed, or missing) loses its diagnostics at once and the union
    /// of the others is yielded again; a failed linter is not launched again until the next `reload`.
    private func noteState(_ state: ServerState, of entry: Entry) async {
        guard entries[entry.config.id] === entry else { return }
        entry.state = state
        if state == .ready {
            let caps = await entry.server.capabilities
            // The lookup suspended this actor: the server may have gone down or been replaced meanwhile.
            guard entries[entry.config.id] === entry, entry.state == .ready else { return }
            entry.capabilities = caps
        } else {
            entry.capabilities = nil
            entry.failPendingEdits("the language server is no longer running")
        }
        for path in tracked.keys.sorted() where tracked[path]?.members.contains(entry.config.id) == true {
            reportFeatures(path: path)
        }
        guard entry.isDead else { return }
        if entry.config.role == .linter, case .failed = state { failedLinters.insert(entry.config.id) }
        for path in diagnostics.keys.sorted() where diagnostics[path]?[entry.config.id] != nil {
            clearDiagnostics(path: path, server: entry.config.id)
        }
    }

    /// A `publishDiagnostics` of `entry`'s server: mapped with the snapshot of the version it names and reported.
    private func publish(_ params: JSONValue, from entry: Entry) async {
        entry.pushed = true
        guard let text = params["uri"]?.stringValue, let url = (URL(string: text)).map(standard),
              let path = tracked.first(where: { $0.value.members.contains(entry.config.id) && uri($0.key) == url })?.key else { return }
        await deliver(params["diagnostics"]?.arrayValue ?? [], version: params["version"]?.intValue, path: path, entry: entry)
    }

    private func deliver(_ raw: [JSONValue], version: Int?, path: String, entry: Entry) async {
        guard !entry.isDead, entries[entry.config.id] === entry,
              let doc = tracked[path], doc.members.contains(entry.config.id) else { return }
        guard var items = await DiagnosticMapping.map(raw, version: version, sync: entry.sync, uri: uri(path),
                                                       current: doc.snapshot) else { return }   // evicted: cannot be placed
        guard !isShutDown, !entry.isDead, entries[entry.config.id] === entry,
              tracked[path]?.members.contains(entry.config.id) == true else { return }
        for i in items.indices where items[i].source == nil { items[i].source = entry.config.name }
        diagnostics[path, default: [:]][entry.config.id] = ServerSet(version: version ?? Int(doc.snapshot.version), items: items)
        trimLog(path: path)
        yieldUnion(path: path)
    }

    /// Once every live member has published, nothing older than the oldest set can be asked for again. (A member that
    /// publishes only on save keeps the log at its size limit; a dead or missing one is not waited for.)
    private func trimLog(path: String) {
        guard let doc = tracked[path], let sets = diagnostics[path] else { return }
        let live = doc.members.filter { isLive($0) }
        guard live.count >= 2, live.allSatisfy({ sets[$0] != nil }),
              let oldest = live.compactMap({ sets[$0]?.version }).min() else { return }
        tracked[path]?.log.trim(before: UInt64(max(0, oldest)))
    }

    /// Test hook: how many edits the log of `path` holds.
    func editLogCount(path: String) -> Int? { tracked[path]?.log.spans.count }

    private func clearDiagnostics(path: String, server id: String) {
        guard diagnostics[path]?[id] != nil else { return }
        diagnostics[path]?[id] = nil
        yieldUnion(path: path)
    }

    /// Every server's set for `path`, main first then the linters in order, at the newest version among them: an older
    /// set moves forward through the edits since (and is left out when the edit log no longer reaches it).
    private func yieldUnion(path: String) {
        guard let doc = tracked[path] else { return }
        let sets = diagnostics[path] ?? [:]
        let present = doc.members.compactMap { id in sets[id].map { (id, $0) } }
        guard let target = present.map(\.1.version).max() else {
            continuation.yield(.diagnostics(path: path, version: Int(doc.snapshot.version), items: []))
            return
        }
        var union: [LSPDiagnostic] = []
        for (_, set) in present {
            if set.version == target { union += set.items; continue }
            let from = UInt64(max(0, set.version)), to = UInt64(target)
            for item in set.items {
                guard let lower = doc.log.map(item.range.lowerBound, from: from, to: to, after: true),
                      let upper = doc.log.map(item.range.upperBound, from: from, to: to, after: false) else { continue }
                let range = lower..<max(lower, upper)
                guard !range.isEmpty else { continue }
                var moved = item
                moved.range = range
                union.append(moved)
            }
        }
        continuation.yield(.diagnostics(path: path, version: target, items: union))
    }

    /// The raw diagnostic objects `serverID` last published for `path` whose range, moved to the text of `path` now,
    /// overlaps or touches `range`. A set for older text moves forward through the edits since.
    func rawDiagnostics(path: String, serverID: String, overlapping range: Range<Int>) -> [JSONValue] {
        guard let doc = tracked[path], let set = diagnostics[path]?[serverID] else { return [] }
        let target = Int(doc.snapshot.version)
        var out: [JSONValue] = []
        for item in set.items {
            var at = item.range
            if set.version != target {
                let from = UInt64(max(0, set.version)), to = UInt64(target)
                guard let lower = doc.log.map(item.range.lowerBound, from: from, to: to, after: true),
                      let upper = doc.log.map(item.range.upperBound, from: from, to: to, after: false) else { continue }
                at = lower..<max(lower, upper)
            }
            let overlaps = at.lowerBound < range.upperBound && range.lowerBound < at.upperBound
                || (range.isEmpty && at.lowerBound <= range.lowerBound && range.lowerBound <= at.upperBound)
            if overlaps, let raw = item.raw { out.append(raw) }
        }
        return out
    }

    /// Records the document a command runs for, so a `workspace/applyEdit` it triggers names it.
    func noteCommand(path: String, serverID: String) { entries[serverID]?.lastCommandPath = path }

    /// Pull diagnostics: only for a server that advertises `diagnosticProvider` and has not pushed, 300 ms after the
    /// last change of the document.
    private func schedulePull(path: String, entry: Entry) {
        guard !entry.pushed else { return }
        entry.pullTasks[path]?.cancel()
        entry.pullTasks[path] = Task { [weak self, weak entry] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, let entry else { return }
            await self.pull(path: path, entry: entry)
        }
    }

    /// After a restart the new server has pushed nothing yet: ask again for every document of `entry`.
    private func pullAll(_ entry: Entry) {
        for (path, doc) in tracked where doc.members.contains(entry.config.id) { schedulePull(path: path, entry: entry) }
    }

    private func pull(path: String, entry: Entry) async {
        guard !entry.pushed, let doc = tracked[path], doc.members.contains(entry.config.id) else { return }
        // Wait for the server (no polling: `connection()` resumes when it is ready), then ask only a server that
        // offers pull, and only once it has the text it will be asked about.
        guard let rpc = try? await entry.server.connection(), !Task.isCancelled,
              let caps = await entry.server.capabilities, caps.pullDiagnostics else { return }
        await entry.sync.waitUntilSent()
        guard !Task.isCancelled, !entry.pushed, let snapshot = tracked[path]?.snapshot else { return }
        let params: JSONValue = .object(["textDocument": .object(["uri": .string(uri(path).absoluteString)])])
        guard let report = try? await rpc.request("textDocument/diagnostic", params), !Task.isCancelled,
              report["kind"]?.stringValue != "unchanged", !entry.pushed,
              let items = report["items"]?.arrayValue else { return }
        await deliver(items, version: Int(snapshot.version), path: path, entry: entry)
    }

    // MARK: - Requests

    /// What a request about `path` needs: a running server, its sync and the document's URI, and the text the manager
    /// last passed on. Nil when no server holds the document.
    struct RequestTarget: Sendable {
        var id: String
        var role: ServerRole
        var server: LanguageServer
        var sync: DocumentSync
        var uri: URL
        var snapshot: CodeSnapshot
        var root: URL
        /// The capabilities cached when the server became ready; nil until then.
        var capabilities: ServerCapabilities?
        /// The language id of the server's configuration.
        var languageID: String = ""
        /// The server's display name.
        var name: String = ""
    }

    private func makeTarget(_ entry: Entry, path: String, doc: Tracked) -> RequestTarget {
        RequestTarget(id: entry.config.id, role: entry.config.role, server: entry.server, sync: entry.sync, uri: uri(path),
                      snapshot: doc.snapshot, root: root, capabilities: entry.capabilities,
                      languageID: entry.config.languageID, name: entry.config.name)
    }

    /// The main server's target for `path`.
    func requestTarget(path: String) -> RequestTarget? {
        guard let doc = tracked[path], let id = doc.serverID, let entry = entries[id] else { return nil }
        return makeTarget(entry, path: path, doc: doc)
    }

    /// The live servers of `path` whose role is in `roles`: the main server first, then its linters; dead ones skipped.
    func requestTargets(path: String, roles: Set<ServerRole>) -> [RequestTarget] {
        guard let doc = tracked[path] else { return [] }
        var list: [RequestTarget] = []
        if let id = doc.serverID, let entry = entries[id], !entry.isDead, roles.contains(entry.config.role) {
            list.append(makeTarget(entry, path: path, doc: doc))
        }
        for id in doc.linterIDs {
            if let entry = entries[id], !entry.isDead, roles.contains(entry.config.role) { list.append(makeTarget(entry, path: path, doc: doc)) }
        }
        return list
    }

    /// The text the manager last passed on for `path`.
    func currentSnapshot(path: String) -> CodeSnapshot? { tracked[path]?.snapshot }

    /// The buffer version of the text the manager last passed on for `path`; nil when it does not track the path.
    public func syncedVersion(path: String) -> Int? { tracked[path].map { Int($0.snapshot.version) } }

    /// This Mac's standardisation for a local project; a project on a host normalises lexically.
    private func standard(_ url: URL) -> URL {
        // host-local: `standardizedFileURL` consults this Mac's disk, so only a local project (`fs.isLocal`) gets it.
        fs.isLocal ? url.standardizedFileURL : url.standardized
    }

    private func uri(_ path: String) -> URL {
        if path.hasPrefix("/") { return standard(URL.hostPath(path)) }
        return standard(root.appendingHostPath(path))
    }
}
