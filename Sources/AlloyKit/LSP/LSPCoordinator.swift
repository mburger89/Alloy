import AlloyCore
import AlloyHighlight
import AlloyLSP
import Foundation
import MetalUI

/// The window's bridge to the language servers of one workspace. Panel views report their document's life
/// (open, edits, save, close) here on the main actor; every report is queued onto one ordered stream and handled by
/// the `LSPManager` off the main actor. The manager (and so every server) exists only once a file a server
/// handles is first opened. Only ``status`` is observable.
@MainActor
public final class LSPCoordinator {
    private enum Command: Sendable {
        case open(String, CodeSnapshot)
        case change(String, DocumentChange)
        case saved(String)
        case semantic(String, probe: Bool)
        case close(String)
        case reload(ServerRegistry)
        /// Resumes once every command before it was handled, so a request sees the text reported so far.
        case barrier(CheckedContinuation<Void, Never>)
        case shutdown(CheckedContinuation<Void, Never>)
    }

    public let status = LSPStatusModel()
    /// The latest diagnostics per open document. Only its counts are observable.
    public let diagnostics = DiagnosticStore()
    private let root: URL
    let builtIn: [ServerConfig]
    let locator: ServerLocator
    /// The project host's filesystem; `hostFS.isLocal` for a project on this Mac.
    let hostFS: any HostFileSystem
    private let launcher: ServerLauncher
    private var registry: ServerRegistry
    /// The user's overrides and the enabled plugins' servers; the registry is built from both (user fields win).
    private var userOverrides: [String: ServerConfigOverride]
    private var pluginServers: [String: ServerConfigOverride]
    private var manager: LSPManager?
    private var commands: AsyncStream<Command>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var pump: Task<Void, Never>?
    /// Documents currently reported open, for the status model.
    var openPaths: Set<String> = []   // internal for tests that feed results without a manager
    /// The latest state per server id (not name: two configs may share a display name).
    private var serverStates: [String: ServerState] = [:]
    /// The linters the manager says actually run for a path (after its config probe); unknown until it has reported.
    private var effectiveLinters: [String: Set<String>] = [:]
    private var shutDown = false
    /// Tells the panel's views that a document was saved (they flush their pending edits first, to keep order).
    var savedHandler: ((String) -> Void)?
    /// Tells the panel's views to report their documents again after a settings change.
    var reloadHandler: (() -> Void)?
    /// Tells the panel's views that the diagnostics of a document changed (to paint them).
    var diagnosticsHandler: ((String) -> Void)?
    /// Hands the panel's views the semantic tokens of a document (decoded off the main actor): path, buffer version, runs.
    var semanticHandler: ((String, Int, [(Range<Int>, SyntaxToken)]) -> Void)?
    /// Tells the panel's views whether the server of a document offers semantic tokens.
    var semanticSupportHandler: ((String, Bool) -> Void)?
    /// Tells the panel's views that the features the servers of a document offer changed.
    var featuresHandler: ((String) -> Void)?
    private var featureSets: [String: FeatureSet] = [:]
    /// Applies a server's `workspace/applyEdit` (document path, server id, label, edit) and answers `reply`. Without one
    /// the request is answered `applied: false`.
    var applyEditHandler: (@MainActor (String, String, String?, JSONValue, ApplyEditReply) -> Void)?

    public init(root: URL, builtIn: [ServerConfig] = ServerRegistry.builtIn,
                overrides: [String: ServerConfigOverride] = [:], pluginServers: [String: ServerConfigOverride] = [:],
                locator: ServerLocator, launcher: ServerLauncher, hostFS: any HostFileSystem) {
        self.hostFS = hostFS
        self.root = root
        self.builtIn = builtIn
        self.locator = locator
        self.launcher = launcher
        userOverrides = overrides
        self.pluginServers = pluginServers
        registry = ServerRegistry(builtIn: builtIn, overrides: ServerConfigOverride.layered(plugin: pluginServers, user: overrides))
    }

    /// Creates the coordinator for `workspace` and wires the workspace's save, settings and quit hooks to it.
    @discardableResult
    public static func install(on workspace: Workspace, builtIn: [ServerConfig] = ServerRegistry.builtIn,
                               locator: ServerLocator? = nil, launcher: ServerLauncher) -> LSPCoordinator {
        let host = workspace.host
        let isLocal = host.id == .local
        let locator = locator ?? (isLocal ? .live : ServerLocator(processes: host.processes))
        let coordinator = LSPCoordinator(root: workspace.projectRoot, builtIn: builtIn,
                                         overrides: workspace.settings.languageServers,
                                         pluginServers: (workspace.pluginServices as? PluginCoordinator)?.effectiveServers ?? [:],
                                         locator: locator, launcher: launcher, hostFS: host.fs)
        workspace.languageServices = coordinator
        workspace.onSaved = { [weak coordinator] path in coordinator?.documentSaved(path) }
        workspace.onLanguageServersChanged = { [weak coordinator] overrides in coordinator?.reload(overrides: overrides) }
        workspace.addStopHook { [weak coordinator] in await coordinator?.shutdown() }
        return coordinator
    }

    /// The production wiring: real processes, found through the login shell's PATH. A project on another host is refused
    /// (nothing is installed, nothing spawns): its servers would start on this Mac, in a folder that is not the project's,
    /// as `Workspace` refuses a local agent process for one.
    @discardableResult
    public static func installLive(on workspace: Workspace, loginPATH: @escaping @Sendable () -> String?) throws -> LSPCoordinator {
        guard !workspace.remoteToolsOff else { throw RemoteFeatureRefused.languageServers }
        return install(on: workspace, launcher: .live(loginPATH: loginPATH))
    }

    /// Whether the manager (and so any server machinery) exists yet.
    var hasManager: Bool { manager != nil }

    /// Whether a server (the main one or a linter) handles `path`.
    func wants(_ path: String) -> Bool { !shutDown && Self.handles(registry, path) }

    private static func handles(_ registry: ServerRegistry, _ path: String) -> Bool {
        registry.server(forPath: path) != nil || !registry.linters(forPath: path).isEmpty
    }

    // MARK: - Document reports (main actor, cheap)

    func opened(path: String, snapshot: CodeSnapshot) {
        guard wants(path) else { return }
        send(.open(path, snapshot), creating: true)
        openPaths.insert(path)
        applyKnownState(to: path)
    }

    func changed(path: String, change: DocumentChange) {
        guard openPaths.contains(path) else { return }
        send(.change(path, change))
    }

    /// Asks the server for the document's semantic tokens (after the edits reported so far). A request in flight is
    /// superseded; the answer arrives through ``semanticHandler``.
    /// A `probe` also learns whether the server offers tokens at all (see ``semanticSupportHandler``).
    func requestSemanticTokens(path: String, probe: Bool = false) {
        guard openPaths.contains(path) else { return }
        send(.semantic(path, probe: probe))
    }

    func closed(path: String) {
        guard openPaths.remove(path) != nil else { return }
        effectiveLinters[path] = nil
        let hadFeatures = featureSets.removeValue(forKey: path) != nil
        status.remove(path: path)
        diagnostics.remove(path: path)
        send(.close(path))
        if hadFeatures { featuresHandler?(path) }
    }

    private func documentSaved(_ path: String) {
        guard openPaths.contains(path) else { return }
        if let savedHandler { savedHandler(path) } else { send(.saved(path)) }
    }

    /// The view flushed its edits; the save follows them.
    func flushedSaved(path: String) {
        guard openPaths.contains(path) else { return }
        send(.saved(path))
    }

    /// The registry the coordinator routes with (tests read the effective servers from it).
    var effectiveRegistry: ServerRegistry { registry }

    /// The LSP language id of a path when a server covers it.
    func languageID(forPath path: String) -> String? { registry.languageID(forPath: path) }

    /// Replaces the servers enabled plugins contribute and rebuilds the registry (a no-op when they did not change).
    func setPluginServers(_ servers: [String: ServerConfigOverride]) {
        guard servers != pluginServers else { return }
        pluginServers = servers
        reload(overrides: userOverrides)
    }

    func reload(overrides: [String: ServerConfigOverride]) {
        userOverrides = overrides
        let before = Dictionary(uniqueKeysWithValues: openPaths.map { ($0, registry.server(forPath: $0)?.id) })
        registry = ServerRegistry(builtIn: builtIn, overrides: ServerConfigOverride.layered(plugin: pluginServers, user: overrides))
        // A path that now belongs to another server (or none) keeps nothing of the old one's. (Keyed by path here, not by
        // a late `.stopped` of the old instance, which could arrive after the new server published.)
        for path in openPaths where (before[path] ?? nil) != nil && registry.server(forPath: path)?.id != (before[path] ?? nil) {
            if diagnostics.remove(path: path) { diagnosticsHandler?(path) }
        }
        for path in openPaths where !Self.handles(registry, path) {
            openPaths.remove(path)
            effectiveLinters[path] = nil
            if featureSets.removeValue(forKey: path) != nil { featuresHandler?(path) }
            status.remove(path: path)
            if diagnostics.remove(path: path) { diagnosticsHandler?(path) }
        }
        for path in openPaths where registry.server(forPath: path) == nil && status.byPath[path] != nil {
            status.removeMain(path: path)   // only linters apply now
        }
        for path in openPaths {
            let current = Set(registry.linters(forPath: path).map(\.id))
            for entry in status.linters[path] ?? [] where !current.contains(entry.id) { status.removeLinter(path: path, id: entry.id) }
        }
        // A linter that now applies to an open path may already have a known state.
        for path in openPaths { applyKnownState(to: path) }
        send(.reload(registry))
        reloadHandler?()
    }

    /// Stops every server and waits for them to exit. Nothing is reported afterwards.
    func shutdown() async {
        shutDown = true
        featuresHandler = nil
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            guard commands != nil else { done.resume(); return }
            send(.shutdown(done))
        }
        commands?.finish()
        commands = nil
        resultsTask?.cancel()
        status.removeAll()
        diagnostics.removeAll()
        openPaths = []
        effectiveLinters = [:]
        featureSets = [:]
    }

    // MARK: - Requests

    /// The features the servers of `path` offer; empty when unknown.
    func features(for path: String) -> FeatureSet { featureSets[path] ?? FeatureSet() }

    /// Where the symbol at `utf8Offset` of `snapshot` is defined, once the server has every edit reported so far. Cancel
    /// the calling task to abandon the request (the server is told).
    func definition(path: String, utf8Offset: Int, snapshot: CodeSnapshot) async -> DefinitionOutcome {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.definitionOutcome(path: path, utf8Offset: utf8Offset, snapshot: snapshot)
    }

    /// The folding ranges of `snapshot`, once the server has every edit reported so far. Cancel the calling task to
    /// abandon the request (the server is told).
    func foldingRanges(path: String, snapshot: CodeSnapshot) async -> FoldingOutcome {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.foldingRanges(path: path, snapshot: snapshot)
    }

    /// What the symbol at `utf8Offset` of `snapshot` is, once the server has every edit reported so far. Cancel the
    /// calling task to abandon the request (the server is told).
    func hover(path: String, utf8Offset: Int, snapshot: CodeSnapshot) async -> LSPOutcome<HoverInfo?> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.hover(path: path, utf8Offset: utf8Offset, snapshot: snapshot)
    }

    /// The completions at `utf8Offset` of `snapshot`, once the server has every edit reported so far. Cancel the calling task
    /// to abandon the request (the server is told).
    func completion(path: String, utf8Offset: Int, snapshot: CodeSnapshot, trigger: CompletionTrigger) async -> LSPOutcome<CompletionList> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.completion(path: path, utf8Offset: utf8Offset, snapshot: snapshot, trigger: trigger)
    }

    /// The signature help at `utf8Offset` of `snapshot`, once the server has every edit reported so far.
    func signatureHelp(path: String, utf8Offset: Int, snapshot: CodeSnapshot, trigger: SignatureTrigger) async -> LSPOutcome<SignatureInfo?> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.signatureHelp(path: path, utf8Offset: utf8Offset, snapshot: snapshot, trigger: trigger)
    }

    /// The code actions at `range` of `snapshot` from the main server and the linters, once the servers have every edit
    /// reported so far.
    func codeActions(path: String, range: Range<Int>, snapshot: CodeSnapshot, automatic: Bool) async -> LSPOutcome<[CodeActionItem]> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.codeActions(path: path, range: range, snapshot: snapshot, automatic: automatic)
    }

    /// Whether the symbol at `utf8Offset` of `snapshot` can be renamed, and which text it covers.
    func prepareRename(path: String, utf8Offset: Int, snapshot: CodeSnapshot) async -> LSPOutcome<PrepareRenameInfo?> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.prepareRename(path: path, utf8Offset: utf8Offset, snapshot: snapshot)
    }

    /// The workspace edit renaming the symbol at `utf8Offset` of `snapshot` to `newName`.
    func rename(path: String, utf8Offset: Int, newName: String, snapshot: CodeSnapshot) async -> LSPOutcome<RenameAnswer?> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.rename(path: path, utf8Offset: utf8Offset, newName: newName, snapshot: snapshot)
    }

    /// `item` with the `edit` the server fills in late.
    func resolveCodeAction(path: String, item: CodeActionItem, snapshot: CodeSnapshot) async -> LSPOutcome<CodeActionItem> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.resolveCodeAction(path: path, item: item, snapshot: snapshot)
    }

    /// Runs a server command; an edit it asks for arrives through ``applyEditHandler``.
    func executeCommand(path: String, serverID: String, command: CodeActionCommand, snapshot: CodeSnapshot) async -> LSPOutcome<Void> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.executeCommand(path: path, serverID: serverID, command: command, snapshot: snapshot)
    }

    /// The position encoding of server `serverID` for `path`; UTF-16 when unknown.
    func positionEncoding(path: String, serverID: String) async -> PositionEncoding {
        guard openPaths.contains(path), commands != nil, let manager else { return .utf16 }
        return await manager.positionEncoding(path: path, serverID: serverID) ?? .utf16
    }

    /// `item` with its documentation, detail and additional edits filled in by the server.
    func resolveCompletion(path: String, item: CompletionItem, snapshot: CodeSnapshot) async -> LSPOutcome<CompletionItem> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.resolveCompletion(path: path, item: item, snapshot: snapshot)
    }

    /// The outline of `snapshot`, once the server has every edit reported so far. Cancel the calling task to abandon it.
    func documentSymbols(path: String, snapshot: CodeSnapshot) async -> LSPOutcome<[DocSymbol]> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.documentSymbols(path: path, snapshot: snapshot)
    }

    /// The uses of the symbol at `utf8Offset` of `snapshot`, once the server has every edit reported so far. Cancel the
    /// calling task to abandon the request (the server is told).
    func references(path: String, utf8Offset: Int, snapshot: CodeSnapshot) async -> LSPOutcome<ReferenceResult> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.references(path: path, utf8Offset: utf8Offset, snapshot: snapshot)
    }

    /// Which server would format `path` (or a range of it), once the server has every edit reported so far.
    func formatChoice(path: String, formatters: [String: String], rangeOnly: Bool) async -> FormatTargetChoice? {
        guard openPaths.contains(path), commands != nil, let manager else { return nil }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return nil }
        return await manager.formatChoice(path: path, formatters: formatters, rangeOnly: rangeOnly)
    }

    /// The edits `serverID` suggests to format `snapshot` (or the byte `range` of it), once the server has every edit
    /// reported so far. Cancel the calling task to abandon the request (the server is told).
    func format(path: String, snapshot: CodeSnapshot, range: Range<Int>?, serverID: String,
                timeout: Duration) async -> LSPOutcome<[ByteEdit]> {
        guard openPaths.contains(path), commands != nil, let manager else { return .unavailable }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        guard !Task.isCancelled else { return .unavailable }
        return await manager.format(path: path, snapshot: snapshot, range: range, serverID: serverID, timeout: timeout)
    }

    /// The buffer version of the text the language server of `path` was last given, once every edit reported so far was
    /// handled; 0 when no server tracks the path.
    func syncedVersion(path: String) async -> Int {
        guard openPaths.contains(path), commands != nil, let manager else { return 0 }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in send(.barrier(done)) }
        return await manager.syncedVersion(path: path) ?? 0
    }

    // MARK: - Pipeline

    private func send(_ command: Command, creating: Bool = false) {
        if commands == nil {
            guard creating, !shutDown else { return }
            start()
        }
        commands?.yield(command)
    }

    /// Makes the manager, its command pump and its result reader.
    private func start() {
        let manager = LSPManager(root: root, registry: registry, locator: locator, launcher: launcher,
                                 probe: hostFS.isLocal ? .live : ConfigProbe(fs: hostFS), fs: hostFS)
        self.manager = manager
        let (stream, continuation) = AsyncStream<Command>.makeStream()
        commands = continuation
        pump = Task.detached {
            for await command in stream {
                switch command {
                case .open(let path, let snapshot): await manager.documentOpened(path: path, snapshot: snapshot)
                case .change(let path, let change): await manager.documentChanged(path: path, change: change)
                case .saved(let path): await manager.documentSaved(path: path)
                case .semantic(let path, let probe): await manager.requestSemanticTokens(path: path, probe: probe)
                case .close(let path): await manager.documentClosed(path: path)
                case .reload(let registry): await manager.reload(registry: registry)
                case .barrier(let done): done.resume()
                case .shutdown(let done):
                    await manager.shutdownAll()
                    done.resume()
                }
            }
        }
        resultsTask = Task { [weak self] in
            for await result in manager.results { self?.handle(result) }
        }
    }

    func handle(_ result: LSPResult) {
        guard !shutDown else { return }
        switch result {
        case .diagnostics(let path, let version, let items):
            guard openPaths.contains(path) else { return }
            diagnostics.set(path: path, version: version, items: items)
            diagnosticsHandler?(path)
        case .semanticTokens(let path, let version, let runs):
            guard openPaths.contains(path) else { return }
            semanticHandler?(path, version, runs)
        case .semanticSupport(let path, let supported):
            guard openPaths.contains(path) else { return }
            semanticSupportHandler?(path, supported)
        case .features(let path, let set):
            guard openPaths.contains(path), featureSets[path] ?? FeatureSet() != set else { return }
            featureSets[path] = set
            featuresHandler?(path)
        case .applyEdit(let path, let serverID, let label, let edit, let reply):
            guard let applyEditHandler else {
                reply.answer(applied: false, failureReason: "the editor is not ready to apply server edits")
                return
            }
            applyEditHandler(path, serverID, label, edit, reply)
        case .linters(let path, let ids):
            guard openPaths.contains(path) else { return }
            effectiveLinters[path] = Set(ids)
            for entry in status.linters[path] ?? [] where !ids.contains(entry.id) { status.removeLinter(path: path, id: entry.id) }
            for linter in registry.linters(forPath: path) where ids.contains(linter.id) {
                if let state = serverStates[linter.id] { status.setLinter(path: path, id: linter.id, name: linter.name, state: state) }
            }
        case .status(_, let id, let name, let state):
            if state == .stopped { serverStates[id] = nil } else { serverStates[id] = state }
            for path in openPaths where runsLinter(id, on: path) {
                if state == .stopped { status.removeLinter(path: path, id: id) } else { status.setLinter(path: path, id: id, name: name, state: state) }
            }
            for path in openPaths where registry.server(forPath: path)?.id == id {
                // Only the main server's row goes; the linters stay in the header while it restarts.
                if state == .stopped { status.removeMain(path: path) } else { status.set(path: path, name: name, state: state) }
                // A failed server's findings are dropped by the manager (the linters' stay), not here.
            }
        }
    }

    /// Whether linter `id` is listed for `path`: configured, and (once the manager has reported) actually running there.
    private func runsLinter(_ id: String, on path: String) -> Bool {
        guard registry.linters(forPath: path).contains(where: { $0.id == id }) else { return false }
        return effectiveLinters[path]?.contains(id) ?? true
    }

    private func applyKnownState(to path: String) {
        for linter in registry.linters(forPath: path) where runsLinter(linter.id, on: path) {
            if let state = serverStates[linter.id] { status.setLinter(path: path, id: linter.id, name: linter.name, state: state) }
        }
        guard let server = registry.server(forPath: path), let state = serverStates[server.id] else { return }
        status.set(path: path, name: server.name, state: state)
    }
}
