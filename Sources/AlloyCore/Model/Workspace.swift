import Foundation
import MetalUICodeBuffer
import Observation

private enum PendingControlKind { case initialize, setModel(String), setMode(String), setEffort(String?) }

public typealias TransportFactory = @Sendable (LaunchConfiguration) -> any SessionTransport

struct SessionRecord: Codable {
    var id: UUID
    var name: String
    var colorIndex: Int
    var hasConversation: Bool = false
    /// Nil in a record from before it was kept: it then follows `hasConversation`.
    var hasTurn: Bool?
    var cliSessionID: String?
    var model: String?
    /// The CLI effort level (`--effort`); nil is the CLI default.
    var effort: String?
    var permissionMode: String?
    /// The last command list the CLI gave, so `/` suggests on a restored session before its process starts.
    var slashCommands: [SlashCommandInfo]?
    /// A fork's source conversation until the fork has its own id (see `Session.forkSource`).
    var forkSource: String?
    /// The source's last message when the fork was made (`Session.forkPoint`).
    var forkPoint: String?
    /// What the session is for; nil (a record from before themes) means coding.
    var purpose: SessionPurpose?
    /// What runs the session; a record without one (every record from before ACP) is a Claude session.
    var backend: SessionBackend = .claude
    /// The agent's own session id for an ACP session, so a restart can resume or load it.
    var acpSessionID: String?
    /// The tool scopes a session on another host launched with (`MCPToolScope.recordName`), so one found running after a restart keeps
    /// them; nil for a local session and for a record from before.
    var launchScopes: [String]?
    /// When the user closed the session; a closed record is not restored into the sidebar but stays listed under Closed Sessions.
    var closedAt: Date?

    init(id: UUID, name: String, colorIndex: Int, hasConversation: Bool,
         cliSessionID: String? = nil, model: String? = nil, permissionMode: String? = nil,
         slashCommands: [SlashCommandInfo]? = nil, forkSource: String? = nil, forkPoint: String? = nil,
         purpose: SessionPurpose? = nil, effort: String? = nil, backend: SessionBackend = .claude,
         acpSessionID: String? = nil, hasTurn: Bool? = nil, launchScopes: [String]? = nil) {
        self.launchScopes = launchScopes
        self.hasTurn = hasTurn
        self.backend = backend
        self.acpSessionID = acpSessionID
        self.effort = effort
        self.purpose = purpose
        self.forkSource = forkSource
        self.forkPoint = forkPoint
        self.id = id; self.name = name; self.colorIndex = colorIndex; self.hasConversation = hasConversation
        self.cliSessionID = cliSessionID; self.model = model; self.permissionMode = permissionMode
        self.slashCommands = slashCommands
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        colorIndex = try c.decode(Int.self, forKey: .colorIndex)
        hasConversation = try c.decodeIfPresent(Bool.self, forKey: .hasConversation) ?? false
        hasTurn = try c.decodeIfPresent(Bool.self, forKey: .hasTurn)
        cliSessionID = try c.decodeIfPresent(String.self, forKey: .cliSessionID)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        permissionMode = try c.decodeIfPresent(String.self, forKey: .permissionMode)
        slashCommands = try c.decodeIfPresent([SlashCommandInfo].self, forKey: .slashCommands)
        forkSource = try c.decodeIfPresent(String.self, forKey: .forkSource)
        forkPoint = try c.decodeIfPresent(String.self, forKey: .forkPoint)
        purpose = try c.decodeIfPresent(SessionPurpose.self, forKey: .purpose)
        backend = try c.decodeIfPresent(SessionBackend.self, forKey: .backend) ?? .claude
        acpSessionID = try c.decodeIfPresent(String.self, forKey: .acpSessionID)
        launchScopes = try c.decodeIfPresent([String].self, forKey: .launchScopes)
        closedAt = try c.decodeIfPresent(Date.self, forKey: .closedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, colorIndex, hasConversation, hasTurn, cliSessionID, model, effort, permissionMode, slashCommands
        case forkSource, forkPoint, purpose, backend, acpSessionID, launchScopes, closedAt
    }

    /// The keys a Claude record has always had; `backend` and `acpSessionID` are written only for ACP sessions.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(colorIndex, forKey: .colorIndex)
        try c.encode(hasConversation, forKey: .hasConversation)
        try c.encodeIfPresent(hasTurn, forKey: .hasTurn)
        try c.encodeIfPresent(cliSessionID, forKey: .cliSessionID)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(effort, forKey: .effort)
        try c.encodeIfPresent(permissionMode, forKey: .permissionMode)
        try c.encodeIfPresent(slashCommands, forKey: .slashCommands)
        try c.encodeIfPresent(forkSource, forKey: .forkSource)
        try c.encodeIfPresent(forkPoint, forKey: .forkPoint)
        try c.encodeIfPresent(purpose, forKey: .purpose)
        if backend != .claude { try c.encode(backend, forKey: .backend) }
        try c.encodeIfPresent(acpSessionID, forKey: .acpSessionID)
        try c.encodeIfPresent(launchScopes, forKey: .launchScopes)
        try c.encodeIfPresent(closedAt, forKey: .closedAt)
    }
}

@MainActor @Observable
public final class Workspace {
    public let projectRoot: URL
    /// The checked-out branch, or the short hash of a detached HEAD; nil outside a git repository. Read from
    /// `.git/HEAD` at open and again on each HEAD change.
    public internal(set) var branchName: String?
    /// How long the shared knowledge pool waits for another connection's write lock (tests shorten it).
    let poolBusyTimeoutMS: Int
    /// The project's files for `@file` and quick open; refreshed on demand.
    public let fileIndex: FileIndex
    /// The file tree of Code mode, built from ``fileIndex``.
    public let fileTree = FileTreeModel()
    /// True while Code mode shows the tree; file events refresh it only then.
    @ObservationIgnored public var fileTreeActive = false { didSet { if fileTreeActive, !oldValue { updateFileTreeMarks() } } }
    /// The tree's selected row (a repo-relative path).
    public var fileTreeSelection: String?
    /// The tree's open prompt (New File…, New Folder…, Rename…, a delete to confirm); the tree view shows it.
    public internal(set) var treePrompt: TreePrompt?
    /// Moves an item of this Mac's disk to the Trash. Tests replace it, so no test touches the real Trash.
    @ObservationIgnored public var trashLocalItem: @Sendable (URL) async throws -> Void = { url in
        #if os(macOS)
        // host-local: only a project on this Mac moves to the Trash (a remote host deletes after a question)
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
    /// The project search's model. Nothing but the Search tab observes it.
    @ObservationIgnored public let search = SearchModel()
    /// A file event that changes the file list arrived while no tree view listens (or the index was never scanned):
    /// the next search awaits one `fileIndex.refresh()` first. One Bool write per event batch, no task.
    @ObservationIgnored var fileIndexStale = true
    /// The last project search that ran; saved in `ui-state.json`.
    @ObservationIgnored public var lastSearch: SearchQuery?
    /// The editor find bar's option toggles, kept for this window's session (never saved).
    public var editorFindOptions = EditorFindOptions()
    /// Whether the Search tab shows its replace row (Replace in Files reveals it).
    public var searchReplaceRevealed = false
    /// Set by the tree view while one is shown: scrolls the tree to a row. Reveal calls it in the same transaction as
    /// the expansion and the selection.
    @ObservationIgnored public var fileTreeScroll: ((String) -> Void)?
    /// How many tree views are shown. A rebuilt sidebar shows its new tree before the old one goes (MetalUI runs a
    /// build's onAppear before its onDisappear), so a count, not a flag, says whether any is.
    @ObservationIgnored var fileTreeViewCount = 0
    @ObservationIgnored var fileTreeDebounceTask: Task<Void, Never>?
    @ObservationIgnored var fileTreeRefreshCount = 0
    public private(set) var sessions: [Session] = []
    /// The edit ledger. Observation is hand-written so a ledger batch (`withLedgerBatch`) notifies observers once, when
    /// it ends, instead of once per file: each notification costs the window a full frame, and a replace across
    /// hundreds of files waited for one frame per file.
    @ObservationIgnored private var storedLedger: ProjectLedger
    @ObservationIgnored private var ledgerNotifyPending = false
    public internal(set) var ledger: ProjectLedger {
        get { access(keyPath: \.ledger); return storedLedger }
        set { ledgerWillChange(); storedLedger = newValue; ledgerDidChange() }
        _modify { ledgerWillChange(); yield &storedLedger; ledgerDidChange() }
    }
    private func ledgerWillChange() { if ledgerBatchDepth > 0 { ledgerNotifyPending = true } else { withMutation(keyPath: \.ledger) {} } }
    private func ledgerDidChange() { if ledgerBatchDepth == 0, fileTreeActive { updateFileTreeMarks() } }
    /// Set to a session the user just started (+, ⌘N, the menu): its composer takes the keyboard focus when it shows,
    /// then clears this.
    public var composerFocusRequest: Session.ID?
    /// A New Window: chat ready with no project folder yet. Set once, right after the workspace is made (``enterScratchMode()``).
    public internal(set) var isScratch = false
    /// True once the first prompt made the scratch folder; a scratch window that has not is unused and has written nothing.
    public internal(set) var scratchFolderCreated = false
    /// Runs once, on the main actor, when the first prompt has made the scratch folder: the entry point records it in Recents and
    /// starts what a project needs (file watching, git, language servers).
    @ObservationIgnored public var onScratchFolderCreated: (@MainActor (URL) -> Void)?
    /// Picks the empty chat's intro line while no session is selected, once per window.
    public let introSeed = UUID()
    /// The one folder creation every concurrent first launch of a scratch window waits on.
    @ObservationIgnored var scratchCreation: Task<String?, Never>?
    /// The shortcut hints an empty chat shows, in order: titles and the keys the registry has for them now, with their commands.
    /// Set by the command center the workspace is bound to; nil when none is.
    @ObservationIgnored public var emptyChatHints: (@MainActor () -> [EmptyChatHint])?
    public var selectedSessionID: Session.ID? {
        didSet {
            guard let id = selectedSessionID, id != oldValue, historyPending.contains(id) else { return }
            Task { await loadHistory(id) }
        }
    }
    /// The project-relative path shown in the file panel (set by a click on a changed file or by the command line).
    /// Alias of `activeTab` that keeps Plan 1 call sites: setting a path opens (and activates) it.
    public var openFilePath: String? {
        get { activeTab(in: defaultPane) }
        set {
            if mode == .code {
                if let path = newValue { let pane = defaultPane; track { [weak self] in await self?.open(path, in: pane) } }
                return
            }
            guard let path = newValue else { activeTab = nil; return }
            if !tabs.contains(path) { tabs.append(path) }
            activeTab = path
            track { [weak self] in await self?.open(path) }
        }
    }
    /// Open files in open order.
    public internal(set) var tabs: [String] = []
    /// Code mode's editor groups (each a tab list; Chat's tabs stay in `tabs`).
    public let codeLayout = CodeLayout()
    /// Per pane and path; a missing entry is the pane's default (see `presentation(of:in:)`).
    var presentations: [PaneID: [String: Presentation]] = [:]
    /// Panes too narrow for two readable columns (their view reports it). A narrow pane shows Side by side as Inline;
    /// the stored choice is kept and returns once the pane is wide enough.
    public internal(set) var narrowPanes: Set<PaneID> = []
    /// Panes whose header is too narrow for the language-server notice and the three-way picker (their header reports
    /// it). Only the notice and the picker read this, so a change re-runs those and not the header.
    public internal(set) var compactPanes: Set<PaneID> = []
    /// The header instance that last reported each pane's flag (see `setPaneNarrow`).
    var narrowOwners: [PaneID: PaneFlagOwner] = [:]
    var compactOwners: [PaneID: PaneFlagOwner] = [:]
    /// Each pane's selection state per held path (see Workspace+Selection.swift).
    /// Rises when a pane's selection state is dropped (and so may be replaced); the panels read it so they rebuild their code view.
    public internal(set) var selectionRevision = 0
    @ObservationIgnored var paneSelections: [PaneID: [String: CodeSelectionState]] = [:]
    /// Each pane's fold state per held path, living and dying with `paneSelections` (see Workspace+Folds.swift).
    @ObservationIgnored var paneFolds: [PaneID: [String: CodeFoldState]] = [:]
    /// The fold choice last applied per path and the buffer version it was computed against.
    @ObservationIgnored var latestFold: [String: (choice: FoldChoice, version: UInt64)] = [:]
    /// Folds restored from `ui-state.json`, held until ranges for the file arrive.
    @ObservationIgnored var pendingFolds: [PaneID: [String: [FoldLines]]] = [:]
    /// The "Stopped at 10,000 cursors" notice each pane is showing, until its selection changes (see MultiCursor.swift).
    @ObservationIgnored var capNotices: [PaneID: (token: UUID, notice: Notice)] = [:]
    /// Panes by when they last took focus, newest first.
    @ObservationIgnored var paneFocusLog: [PaneID] = []
    /// The tab the code panel shows.
    public var activeTab: String? {
        didSet {
            // Leaving a tab saves it.
            guard !activeTabChangeIsSilent, let old = oldValue, old != activeTab, documents[old]?.isDirty == true else { return }
            track { [weak self] in try? await self?.save(old) }
        }
    }
    /// True while `setChatActive(_:saving:)` changes `activeTab` without the leave-saves rule.
    @ObservationIgnored var activeTabChangeIsSilent = false
    /// True while the code panel holds keyboard focus (the panel reports it); following edits never interrupts it.
    public var focusedCodePane: PaneID?
    /// A pane whose active editor should take the keyboard as soon as its view is up (set after a quick-open); the view
    /// that takes it clears it.
    public var pendingEditorFocus: PaneID?
    /// True while Chat's code view holds focus.
    public var codePanelFocused: Bool {
        get { focusedCodePane == .chat }
        set { focusedCodePane = newValue ? .chat : nil }
    }

    /// What holds the keyboard in this workspace's window, as an opaque identity; nil for nothing. Set by the UI layer, so
    /// something that takes the keyboard late (a terminal whose shell is still starting) can tell that the user moved on.
    @ObservationIgnored public var focusedElement: (@MainActor () -> AnyHashable?)?

    /// A code view of `pane` gained (`true`) or lost focus. A loss clears the flag only while it still names `pane`,
    /// so a blur arriving after another view's gain leaves that view focused.
    public func codeFocusChanged(_ focused: Bool, pane: PaneID) {
        if focused { focusedCodePane = pane; noteFocus(pane) } else if focusedCodePane == pane { focusedCodePane = nil }
    }
    /// Why a tab has no document ("Binary file", unreadable, outside the project).
    public internal(set) var tabMessages: [String: String] = [:]
    var documents: [String: EditorDocument] = [:]
    /// Untitled documents (File > New File) by their reserved key, with the number their title shows. Membership is the
    /// only test for "is Untitled"; the key's text is never parsed. See Workspace+Untitled.swift.
    public internal(set) var untitledNumbers: [String: Int] = [:]
    /// The "Save changes?" question for an Untitled tab with text, while it is showing (the screen presents it).
    public internal(set) var untitledPrompt: UntitledPrompt?
    /// Runs the first-save flow (the save dialog, then `saveUntitled`) for an Untitled key; true once it is saved. Set by
    /// the command center; nil means Save… cannot run, so it counts as cancelled.
    @ObservationIgnored public var saveUntitledHandler: (@MainActor (String) async -> Bool)?
    /// How many times a save has written a file (for tests).
    @ObservationIgnored public private(set) var writeCount = 0
    /// Saves in flight, by path; a second save of the same file waits for the first.
    @ObservationIgnored var saving: [String: Task<Void, Error>] = [:]
    /// Counts finished saves per path, so a read can tell that a save finished while it ran.
    @ObservationIgnored var saveEpoch: [String: Int] = [:]
    /// The ledger writes, one after another; each answers whether its snapshot reached the store.
    @ObservationIgnored private var ledgerWrite: Task<Bool, Never>?
    /// The remote store's sessions writes, one after another (a local host writes them inline).
    @ObservationIgnored private var sessionsWrite: Task<Void, Never>?
    /// A remote host's store files, read ahead by `prepareStore()` for the synchronous loader.
    @ObservationIgnored var prefetchedStore: [URL: Data] = [:]
    @ObservationIgnored var storePrefetched = false
    @ObservationIgnored private var storePrepare: Task<Void, Never>?
    /// Set once the store has loaded: a later load (`reloadStoreAfterTakeover`) merges and leaves the knowledge pool alone.
    @ObservationIgnored private var storeLoadedBefore = false
    /// A remote store file that could not be read or decoded: never written over until it is dealt with.
    @ObservationIgnored var blockedStoreFiles: Set<URL> = []
    /// A remote store file found corrupt, to be moved aside before `prepareStore()` returns.
    @ObservationIgnored var corruptStoreFiles: [URL] = []
    /// A persist asked for before the remote store was loaded; it runs once the store is.
    @ObservationIgnored var storePersistDeferred = false
    /// Open `withLedgerBatch` scopes; while any is open `persistLedger` only notes that a write is due.
    @ObservationIgnored private var ledgerBatchDepth = 0
    @ObservationIgnored private var ledgerDirty = false
    /// Ledger snapshots queued for writing (for tests).
    @ObservationIgnored public private(set) var ledgerPersistCount = 0
    /// Runs off the main actor just before a replace writes a closed file (tests move the file's stamp here).
    @ObservationIgnored var replaceWriteGate: (@Sendable (String) async -> Void)?
    /// The group of a replace edit an open document has not yet written: the save pass that writes tags its ledger
    /// edit with it (a pass that only merges disk changes leaves it for the next one).
    @ObservationIgnored var pendingGroup: [String: UUID] = [:]
    /// The newest compaction-generations write (`generations.json`).
    @ObservationIgnored var generationsWrite: Task<Void, Never>?
    @ObservationIgnored var toldWrite: Task<Void, Never>?
    /// Session-written notes on files and topics (Plan 5a).
    public internal(set) var notes = NotesStore()
    /// Lookups that found something plus reads the notes served: answers the notes gave instead of a file read.
    public internal(set) var notesServed = 0
    /// How long served notes wait before their use is written (one pool write per burst).
    @ObservationIgnored var servedFlushDelay: TimeInterval = 5
    /// The pending debounced write of use marks; nil when none is scheduled.
    @ObservationIgnored var servedFlush: Task<Void, Never>?
    /// Whole-store passes made by expiry and use marks (tests assert a lookup makes none).
    @ObservationIgnored var noteStoreWalks = 0
    /// Notes served since the last flush (id to time); applied to `notes` by `applyServedMarks()`.
    @ObservationIgnored var servedMarks: [UUID: Date] = [:]
    /// The three shared-notes tools the local server offers.
    @ObservationIgnored public private(set) var notesTools: [MCPTool] = []
    /// The shared knowledge pool (notes and reads across projects); nil until the first load, and for good when it
    /// could not open (knowledge then stays in memory for the run).
    #if canImport(SQLite3)
    @ObservationIgnored var pool: KnowledgePool?
    #endif
    /// The projects whose files this workspace's notes tools may name, refreshed with the view.
    @ObservationIgnored var knowledgeScope: KnowledgeScope
    /// The pool's `data_version` at the last load, and what the pool held for the rows in view (the diff baselines).
    @ObservationIgnored var poolVersion: Int64 = 0
    @ObservationIgnored var syncedNotes: [UUID: Note] = [:]
    @ObservationIgnored var syncedReads: [ReadGroup: [ReadEntry]] = [:]
    @ObservationIgnored var generationsSnapshot: [String: Int] = [:]
    /// Read groups changed since the last sync (the only ones `persistReads` looks at), and whether a pool failure was reported.
    @ObservationIgnored var dirtyReads: Set<ReadGroup> = []
    @ObservationIgnored var poolErrorReported = false
    /// The loopback MCP server; nil until the workspace has loaded, or when it could not start.
    #if canImport(Network)
    @ObservationIgnored var localServer: LocalServer?
    #endif
    @ObservationIgnored private var serverStart: Task<Void, Never>?
    /// Where sessions reach the local server, once it runs. Task 5 builds `--mcp-config` from this and `mcpToken(for:)`.
    public internal(set) var serverURL: URL?
    /// Tokens minted at launch, by session; revoked when the session stops or exits.
    @ObservationIgnored var mcpTokens: [UUID: String] = [:]
    /// The tool scopes each session of a project on another host launched with, minus revoked ones: `remoteToolCall` answers from
    /// these, so a running session keeps the tools it started with whatever the settings say later (as a local session's token does).
    @ObservationIgnored var remoteLaunchScopes: [UUID: Set<MCPToolScope>] = [:]
    /// Per session on another host: what its reloaded transcript already shows, so the live stream does not show it again.
    @ObservationIgnored var remoteReplayFilters: [UUID: RemoteReplayFilter] = [:]
    /// The window of a project on another host sets this when its daemon runs agents; agents are off in the UI until then.
    public var remoteAgentsAvailable = false
    /// The window of a project on another host sets this when its daemon has ptys (the "pty" feature); terminals are off until then.
    public var remoteTerminalsAvailable = false
    /// The window's terminal store was given a spawner that is not host-routed (set by `TerminalPanelStore`): terminals are off for a remote project.
    public var remoteTerminalsUnrouted = false
    /// True when the daemon has no login session on its host (`hello.agentsAvailable == false`): one login there turns agents on.
    /// False for a daemon that has one but lacks the "agents" feature (an older daemon).
    public var remoteAgentsNeedLogin = false
    /// Run by `restore()` once the recorded sessions are rebuilt and before it returns: a remote window imports what agents wrote
    /// while it was away and attaches the sessions still running on the host.
    @ObservationIgnored public var remoteAfterRestore: (@MainActor () async -> Void)?
    /// Run by a remote window once the while-away import is done and before the running sessions are attached (the window starts its
    /// watches here).
    /// Runs after a store load the link held back past the restore (its sessions are shown now): the window asks the host again for the
    /// sessions it could not attach before.
    @ObservationIgnored public var remoteAfterStoreLoad: (@MainActor () -> Void)?
    #if DEBUG
    /// TEST ONLY: a session this window never heard of (as one the other Mac started, before the store loaded).
    func forgetSessionForTest(_ id: Session.ID) { sessions.removeAll { $0.id == id }; records.removeAll { $0.id == id } }
    #endif
    @ObservationIgnored public var remoteAfterImport: (@MainActor () -> Void)?
    /// A remote window's: the ledger can be written now: a write of it succeeded, or the outermost ledger batch ended. An import that
    /// could not clear the host's log for want of a written ledger tries again on this.
    @ObservationIgnored public var remoteLedgerWritable: (@MainActor () -> Void)?
    /// Every file a session read, with the file's stamp at that moment (Plan 5a).
    public internal(set) var readIndex = ReadIndex()
    /// What each session was last told about each file (`told.json`), so a file is noted to a session once.
    public internal(set) var told: [UUID: [String: ToldEntry]] = [:]
    /// The files each user bubble's "shared" chip lists, by block id. A side table, so `ChatBlock.user` is unchanged.
    public internal(set) var sharedFiles: [UUID: [SharedFile]] = [:]
    /// Told.json writes: the newest unwritten snapshot, and whether a write task that will take it is queued.
    @ObservationIgnored var toldSnapshot: [String: [String: ToldEntry]]?
    @ObservationIgnored var toldWriteQueued = false
    /// Changed paths awaiting one batched note check (see `noteFileChanged`), and whether that check is scheduled.
    @ObservationIgnored var pendingNoteChecks: Set<String> = []
    @ObservationIgnored var noteCheckQueued = false
    /// How many batched note checks have run; tests watch it.
    @ObservationIgnored var noteCheckRuns = 0
    /// Sessions whose outgoing message is having its shared context computed; later sends wait their turn, so
    /// messages keep their order.
    /// Told-updates of messages built but not yet delivered. They count as told for the next message of the session
    /// (so two quick sends don't repeat a file), and become `told` only when their message is delivered.
    @ObservationIgnored var inflightTold: [PendingTold] = []
    /// Delivered messages (by their uuid) whose told-updates wait for the CLI's echo.
    @ObservationIgnored var awaitingEcho: [UUID: PendingTold] = [:]
    @ObservationIgnored var contextBusy: Set<UUID> = []
    @ObservationIgnored var contextWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    /// Reads that were redundant when issued, across all sessions.
    public internal(set) var redundantReads = 0
    /// Bumped on each compaction and `/clear`; a read before the bump no longer counts as in the session's context.
    @ObservationIgnored var compactionGeneration: [UUID: Int] = [:]
    /// Task 4 fills this with "does the notes store hold a current note for this path and stamp".
    @ObservationIgnored var hasCurrentNote: @MainActor (String, FileStamp) -> Bool = { _, _ in false }
    /// Who has pending and applied changes where (Plan 5b); the hook handler asks it.
    @ObservationIgnored lazy var overlapIndex = OverlapIndex(
        ledger: { [weak self] in self?.ledger.files[$0] }, document: { [weak self] in self?.documents[$0] },
        now: { [weak self] in self?.now() ?? Date() })
    /// What each session was told about overlaps (`overlapTold.json`): key -> the compaction generation it was told at.
    @ObservationIgnored var overlapTold: [UUID: [String: Int]] = [:]
    @ObservationIgnored var overlapToldSnapshot: [String: [String: Int]]?
    @ObservationIgnored var overlapToldWriteQueued = false
    @ObservationIgnored var overlapToldWrite: Task<Void, Never>?
    /// Tug-of-war alerts for Task 7's UI. Live-only by design: they are never written to disk, so a restart
    /// starts with none (an alert is about the last ten minutes of edits, which a restart makes stale).
    public internal(set) var tugAlerts: [TugAlert] = []
    @ObservationIgnored var tug = TugState()
    /// Overlap warnings the sessions were told about, for the markers and the notice (see `coordinationWarnings`).
    /// Live-only, like the tug alerts.
    var overlapWarnings: [OverlapWarningRecord] = []
    /// When each overlap chat notice was last shown, by receiving session and text (see `overlapNoticeWindow`).
    @ObservationIgnored var overlapNoticeShown: [OverlapNoticeKey: Date] = [:]
    /// The tools each live session was launched with in `--allowedTools`; a permission request for one is answered allow.
    @ObservationIgnored var launchAllowedTools: [Session.ID: Set<String>] = [:]
    /// Warnings whose notice strip the user dismissed or followed.
    public internal(set) var dismissedWarnings: Set<DismissedWarning> = []
    /// Wakes when the earliest warning expires, so the screen drops it without a per-frame timer. Not tracked, so
    /// `settle()` never waits for it; `stopAll()` cancels it.
    @ObservationIgnored var warningSleeper: Task<Void, Never>?
    @ObservationIgnored var warningSleeperExpiry: Date?
    /// Advisory claims on regions of files (`claims.json`).
    @ObservationIgnored public internal(set) var claims: [Claim] = []
    @ObservationIgnored var claimsSnapshot: [Claim]?
    @ObservationIgnored var claimsWriteQueued = false
    @ObservationIgnored var claimsWrite: Task<Void, Never>?
    /// The four coordination tools the local server offers next to the notes tools.
    @ObservationIgnored public private(set) var coordinationTools: [MCPTool] = []
    /// The UI the theme tools reach (Plan 7b); set by the app's theme controller.
    @ObservationIgnored public weak var themeWorkshop: ThemeWorkshop?
    /// The five theme tools, offered only to theme sessions.
    @ObservationIgnored public private(set) var themeTools: [MCPTool] = []
    /// Session messages delivered within the last minute, for the rate limits.
    @ObservationIgnored var messageLog: [(from: UUID, to: UUID, at: Date)] = []
    /// The project root as hook paths may spell it: standardised and symlink-resolved (computed once, in `init`).
    @ObservationIgnored var hookRootForms: [String] = []
    /// The host's real path of the project root once known (a project on another host), for the ledger of a store loaded later.
    @ObservationIgnored var remoteRealRoot: String?
    /// Hook `file_path` -> project-relative path, so a repeated path costs a lookup.
    @ObservationIgnored var hookPathCache: [String: String] = [:]
    /// Read tool_use ids already judged, so a repeated delivery of a block is not counted twice.
    @ObservationIgnored var judgedReads: Set<String> = []
    /// Read tool_use id -> file_path, until the result arrives (a subagent's result has no structured file info).
    @ObservationIgnored var warnedReadFormat = false
    @ObservationIgnored var pendingReadPaths: [String: String] = [:]
    @ObservationIgnored var decorationBuildCount = 0
    @ObservationIgnored var sideBySideBuildCount = 0
    @ObservationIgnored private var mergeBusy: Set<String> = []
    @ObservationIgnored private var mergeQueue: [String: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored let autosaveClock: any AutosaveClock
    /// Runs before the write of a deliberate save (`save(_:format:)` with `format`); installed by the UI. It bounds its own time.
    @ObservationIgnored public var formatBeforeSave: (@MainActor (EditorDocument) async -> Void)?
    /// Chat or Code (see Workspace+UIState.swift). Set through `setMode`, which also schedules the `ui-state.json` write.
    public internal(set) var mode: WorkspaceMode = .chat
    /// True once `restoreUIState` has finished (also with no, a corrupt or a newer file). Split views read their saved sizes when
    /// first built, so Code mode builds its split only after this; it never goes back to false.
    public internal(set) var uiStateRestored = false
    /// The terminal panel's tabs and focus (see Workspace+Terminal.swift). A change schedules the `ui-state.json` write.
    /// Streams of remote shells this window closed whose hang-up never got through (see `UIState.terminalPendingKills`). Changing it
    /// schedules the `ui-state.json` write.
    public var terminalPendingKills: [UUID] = [] {
        didSet { if terminalPendingKills != oldValue { scheduleUIStateWrite() } }
    }
    public var terminalLayout = TerminalLayout() {
        didSet {
            guard terminalLayout != oldValue else { return }
            if terminalVisible != terminalLayout.visible { terminalVisible = terminalLayout.visible }
            scheduleUIStateWrite()
            onTerminalLayoutChanged?(terminalLayout)
        }
    }
    /// Called after a real layout change (toggle, tab, select, split, restore); `markSpawned` does not count, so spawning from
    /// this hook cannot re-fire it. The terminal panel store spawns `panesToSpawn()` here.
    @ObservationIgnored public var onTerminalLayoutChanged: (@MainActor (TerminalLayout) -> Void)?
    /// Called once `restoreUIState` has installed the saved layout. A remote window's terminal store adopts the server's shells
    /// here, after the saved tabs are known (a restore replaces whatever the layout held before it).
    @ObservationIgnored public var onUIStateRestored: (@MainActor () -> Void)?
    /// Mirrors `terminalLayout.visible` as a property of its own, so a view that reads only this does not rerun on tab changes.
    public internal(set) var terminalVisible = false
    /// Set by the terminal manager: how many terminals run a foreground process. Nil means none.
    @ObservationIgnored public var busyTerminalCount: (@MainActor () -> Int)?
    /// The object that installed `busyTerminalCount` and `onTerminalHidden`; a later one only installs while this is gone.
    @ObservationIgnored public weak var terminalHooksOwner: AnyObject?
    /// Opens a terminal tab titled `title` and types `line` into its shell; installed by the hooks-owning terminal store.
    @ObservationIgnored public var runTerminalTask: (@MainActor (_ title: String, _ line: String) -> Void)?
    /// Run after the terminal panel hides, so its owner can drop focus state.
    @ObservationIgnored public var onTerminalHidden: (@MainActor () -> Void)?
    /// Set by the terminal panel: a command just showed a terminal or opened a tab, and it takes keyboard focus.
    @ObservationIgnored public var onTerminalFocusRequested: (@MainActor () -> Void)?
    /// The terminal-focus action table the tab commands consult (see `Workspace+TerminalFocus.swift`).
    @ObservationIgnored public var terminalFocusActions: TerminalFocusActions?
    /// The ids of the commands run most recently, newest first. Read when the palette opens; never observed.
    @ObservationIgnored public internal(set) var recentCommands: [String] = []
    @ObservationIgnored var savedPaneSizes: [String: [Double]] = [:]
    @ObservationIgnored var uiStateTimer: Task<Void, Never>?
    @ObservationIgnored var uiStateWriteCount = 0
    /// False once a newer Alloy's `ui-state.json` was read: that file is never overwritten by this run.
    @ObservationIgnored var uiStateWritable = true
    @ObservationIgnored private var autosaveStore: Autosave?
    var autosave: Autosave {
        if let a = autosaveStore { return a }
        let a = Autosave(clock: autosaveClock) { [weak self] path in try? await self?.save(path) }
        autosaveStore = a
        return a
    }
    /// Messages about the user's work for the UI to show (for example a session edit that overlapped unsaved typing).
    public internal(set) var notices: [Notice] = []

    /// A row the Table should select and scroll to, per path (the newest request wins). Written by
    /// ``open(_:revealLine:mode:in:)`` when the pane shows the CSV as a table; the table that owns the request takes it.
    public var tableReveal: [String: TableReveal] = [:]
    @ObservationIgnored private var opening: Set<String> = []
    /// Callers of `open` that arrived while the same path was being read; resumed when that read finished.
    @ObservationIgnored private var openWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// One close in flight: per pane and path, so two panes can close the same file independently.
    struct CloseKey: Hashable { let pane: PaneID; let path: String }
    @ObservationIgnored private var closing: Set<CloseKey> = []
    /// Paths opened again while their close was writing; that close then aborts.
    @ObservationIgnored private var reopened: Set<CloseKey> = []
    @ObservationIgnored var syncGeneration: [String: Int] = [:]
    /// Workspace-wide, so a reopened file never reuses a generation an earlier refresh still holds.
    @ObservationIgnored private var syncCounter = 0
    /// Fire-and-forget work (alias opens, session-edit syncs) that `settle()` awaits.
    @ObservationIgnored private var background: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var backgroundCounter = 0
    /// When the watcher last delivered an event for a project-relative path, on the injected clock.
    @ObservationIgnored var recentArrival: [String: Double] = [:]
    /// `lastSessionEditor` answers by path, valid for the ledger version they were scanned at (see PanelActions.swift).
    @ObservationIgnored var editorCache: [String: (version: Int, author: Author?)] = [:]
    /// How many times a ledger was actually scanned for its last session editor (tests read it).
    @ObservationIgnored package var editorScans = 0
    /// Called with the changed paths under `.git/` (absolute), coalesced like other outside changes. Task 5 sets it.
    @ObservationIgnored public var gitChanged: (([String]) -> Void)?
    /// Called with the project-relative, non-`.git` paths of an outside-change batch (before the open-document filter).
    @ObservationIgnored public var worktreeChanged: (([String]) -> Void)?
    /// The machine the project lives on.
    public let host: any ProjectHost
    /// Whether that machine can be used now: `.local` for good on this Mac; see Workspace+Remote.swift.
    public internal(set) var remoteAvailability: RemoteAvailability = .local
    /// What a remote workspace holds back while its host cannot be used (see Workspace+Remote.swift).
    @ObservationIgnored var remoteState = RemoteSuspension()
    // Outside-edit watcher state (see OutsideEdits.swift).
    @ObservationIgnored let changeFactory: (URL) -> any FileChangeSource
    @ObservationIgnored var watchTask: Task<Void, Never>?
    /// Changed paths waiting for the coalescing window, with the clock time each first arrived.
    @ObservationIgnored var pendingOutside: [String: Double] = [:]
    @ObservationIgnored var eventRoots: [String] = []
    /// Paths whose deletion (with unsaved typing) the user has been told about, until the file is seen again.
    @ObservationIgnored var deletedNotified: Set<String> = []
    /// Per session, when its shell tool calls ran (see `diskChangeAuthor(at:)`).
    @ObservationIgnored var shellWindows: [Session.ID: [ShellWindow]] = [:]
    /// The bytes a refresh in flight is bringing into the buffer, by path.
    @ObservationIgnored var syncTarget: [String: (generation: Int, bytes: [UInt8])] = [:]
    @ObservationIgnored var outsideDebounce: Task<Void, Never>?
    /// The 500 ms window after a HEAD, branch or index change before ledger files are compared with HEAD.
    @ObservationIgnored var gitDebounce: Task<Void, Never>?
    @ObservationIgnored var lastBaselineEvent: Double?
    /// The git directory when it lies outside the project root (a worktree's, or a repository above the root), and
    /// the second watcher on it.
    @ObservationIgnored var externalGitDir: String?
    @ObservationIgnored var gitWatchTask: Task<Void, Never>?
    @ObservationIgnored var abandonedWaiters: Set<UUID> = []
    @ObservationIgnored var toolResultWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Runs `body` in the background; `settle()` waits for it, and the entry is dropped when it finishes.
    @discardableResult
    public func track(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        backgroundCounter += 1
        let id = backgroundCounter
        let task = Task { @MainActor [weak self] in
            await body()
            self?.background.removeValue(forKey: id)
        }
        background[id] = task
        return task
    }
    /// Test counters: files the watcher read, git processes it started, shell activity windows held.
    @ObservationIgnored var outsideReadCount = 0
    @ObservationIgnored var gitSpawnCount = 0
    /// How many tracked background tasks are still registered (for tests).
    var backgroundCount: Int { background.count }

    /// Test-only gates (nil in production): `refreshGate` runs before a refresh computes its diff, with the path
    /// and the new bytes; `closeGate` runs in `close` after the snapshot is taken and before the write.
    @ObservationIgnored var refreshGate: (@Sendable (String, [UInt8]) async -> Void)?
    @ObservationIgnored var closeGate: (@Sendable (String) async -> Void)?
    /// Test-only: runs in a revert's off-main work after it read the disk and before it computes the revert.
    @ObservationIgnored var revertGate: (@Sendable (String) async -> Void)?
    /// Test-only: runs in a revert's off-main write, after the ledger check and before the file is written.
    @ObservationIgnored var revertWriteGate: (@Sendable (String) async -> Void)?
    /// Test-only gate: `requestOpen` runs it after it is asked to open, before it looks up the edit's line.
    @ObservationIgnored var firstLineGate: (@Sendable (UUID) async -> Void)?
    /// Counts `requestOpen` calls; only the newest one opens (an older one still looking up its line is dropped).
    @ObservationIgnored var openRequestTicket = 0

    /// Waits for the alias opens and session-edit syncs started so far (for tests and orderly shutdown).
    public func settle() async {
        while !background.isEmpty {
            for t in Array(background.values) { await t.value }
        }
        _ = await ledgerWrite?.value
        await sessionsWrite?.value
        await generationsWrite?.value
        #if canImport(SQLite3)
        pool?.flush()
        #endif
        await toldWrite?.value
        await overlapToldWrite?.value
        await claimsWrite?.value
        await serverStart?.value
    }
    public var changedFiles: [ChangedFile] { ledger.changedFiles() }
    /// Persistence problems for the UI to show (corrupt files moved aside, failed saves).
    public private(set) var errors: [String] = []

    /// Per edit, the diff lines its chat block shows (the edit's runs plus two lines of context). Computed
    /// when the edit is recorded; frozen across keep and revert.
    public internal(set) var editDiffs: [UUID: [DiffLine]] = [:]
    /// Why a revert was refused, until a later revert or keep of that edit succeeds.
    public internal(set) var revertConflicts: [UUID: String] = [:]
    /// How many full-file `diffLines()` computations have run (for tests).
    @ObservationIgnored public private(set) var diffComputations = 0
    @ObservationIgnored private var diffCache: [String: (version: Int, lines: [DiffLine])] = [:]
    @ObservationIgnored private var recordIndex: [UUID: EditRecord] = [:]

    @ObservationIgnored package let appSupport: URL
    public private(set) var settings: AlloySettings
    /// The settings as this process last read or wrote them: a save writes only what changed since (`saveMerging`).
    @ObservationIgnored private var settingsBase: AlloySettings
    @ObservationIgnored package private(set) var settingsGeneration = 0
    /// The `claude` path auto-detection finds, once `detectClaude()` has run.
    public private(set) var detectedClaudePath: String?
    /// What `detectAgents()` found per agent id; empty until it has run.
    public internal(set) var detectedAgents: [String: AgentStatus] = [:]
    /// Set by the app: "Add agent..." in the New Session menu opens Settings with it.
    @ObservationIgnored public var onAddAgent: (@MainActor () -> Void)?
    @ObservationIgnored private let locate: @Sendable (String?) async throws -> URL
    @ObservationIgnored private let makeTransport: TransportFactory
    @ObservationIgnored let makeACPTransport: ACPTransportFactory?
    @ObservationIgnored let baseAgentDefinitions: @Sendable () -> [AgentDefinition]
    @ObservationIgnored let agentSecrets: any AgentSecretStore
    @ObservationIgnored let agentDetector: AgentDetector
    /// The login shell's PATH, merged into every child's environment (a GUI launch has a minimal PATH).
    @ObservationIgnored let loginPATH: @Sendable () -> String?
    @ObservationIgnored var cachedLoginPATH: String??
    @ObservationIgnored let now: () -> Date
    /// Writes the file (data, target, the stamp it was last known by). A non-nil stamp that no longer matches the file, checked
    /// before writing and right before the rename, leaves the file alone and the result is true; nil writes unconditionally.
    @ObservationIgnored let writeFile: @Sendable (Data, URL, FileStamp?) async throws -> Bool
    @ObservationIgnored var live: [UUID: (transport: any SessionTransport, task: Task<Void, Never>)] = [:]
    /// Sessions whose `stop()` arrived while they were still launching.
    @ObservationIgnored var stoppedDuringLaunch: Set<UUID> = []
    /// Sessions the user stopped (`stop(_:)`) and that have not been launched or attached since. For a project on another host this
    /// is the only thing that ends a session there: closing the window or quitting detaches (`stopAll`) and never sets it.
    @ObservationIgnored var userStoppedSessions: Set<UUID> = []
    /// Messages sent before the transport was live, delivered (in order) once it is.
    @ObservationIgnored private var queued: [UUID: [(message: OutgoingMessage, uuid: UUID, context: String?, pending: PendingTold?)]] = [:]
    /// Sessions that must relaunch at their next idle point because a launch setting changed.
    @ObservationIgnored private var pendingRelaunch: Set<UUID> = []
    /// Whether any session is waiting to be relaunched at its next idle point.
    package var hasPendingRelaunch: Bool { !pendingRelaunch.isEmpty }
    /// Sessions whose process is being replaced; sends meanwhile join the queue.
    @ObservationIgnored private var relaunching: Set<UUID> = []
    /// Sessions that were handed a user message whose turn has not begun or ended: the session still reads idle
    /// until the CLI's init arrives, but a relaunch now would cut the turn off.
    /// The conversation a fork made in this run shows as its earlier history.
    @ObservationIgnored private var forkHistorySource: [UUID: String] = [:]
    @ObservationIgnored private var forkHistoryPoint: [UUID: String] = [:]
    @ObservationIgnored private var turnPending: Set<UUID> = []
    /// Forks waiting for their source's next idle point. The flag tells whether the source reached idle (true) or
    /// ended some other way (false: stopped, exited or the app is quitting).
    @ObservationIgnored private var idleWaiters: [UUID: [CheckedContinuation<Bool, Never>]] = [:]
    /// Control requests Alloy issued and has not seen answered, by `request_id`.
    @ObservationIgnored private var pendingControls: [String: (session: UUID, kind: PendingControlKind)] = [:]
    /// The original input of each open question or plan prompt, which the answer must echo back.
    /// ACP: open approvals for writes to protected paths (`acp-fs-N` request ids; see Workspace+ACPFiles.swift).
    @ObservationIgnored var acpFsApprovals: [String: (session: UUID, continuation: CheckedContinuation<Bool, Never>)] = [:]
    @ObservationIgnored var acpFsCounter = 0
    /// Remote workspaces: the path policy of agent file requests the server forwards (made once), and which of their writes
    /// are already in the ledger (see Workspace+RemoteAgentFiles.swift).
    @ObservationIgnored var acpForwardedPolicy: ACPPathPolicy?
    @ObservationIgnored var whileAwayKeys = WhileAwayKeys()
    /// ACP: overlap warnings from an agent's file writes, told to it with its next prompt.
    @ObservationIgnored var acpOverlapContext: [UUID: [String]] = [:]
    /// Text typed into a new terminal pane once its shell runs (the sign-in of an ACP agent).
    @ObservationIgnored var terminalStartupInput: [UUID: String] = [:]
    @ObservationIgnored var promptInputs: [String: (session: UUID, input: JSONValue)] = [:]
    /// Sessions whose queued messages are being delivered; new sends join the queue to keep order.
    @ObservationIgnored private var draining: Set<UUID> = []
    /// Sessions whose process exited while their queued messages were still being delivered.
    @ObservationIgnored private var exitedWhileDraining: Set<UUID> = []
    /// Called after a save wrote a document to disk and marked it saved, with the project-relative path.
    @ObservationIgnored public var onSaved: (@MainActor (String) -> Void)?
    /// Called when a document finishes opening, is saved, or is closed by its last holder (the plugin coordinator listens).
    @ObservationIgnored public var onDocumentEvent: (@MainActor (DocumentEvent) -> Void)?
    /// Called for session and tool events plugins may hear of (the plugin coordinator listens). Handlers only enqueue.
    @ObservationIgnored public var onSessionEvent: (@MainActor (SessionPluginEvent) -> Void)?
    /// Sessions whose current process run already reported `ended`.
    @ObservationIgnored var sessionRunEnded: Set<UUID> = []
    /// The project-relative paths of the open documents, sorted.
    public var openDocumentPaths: [String] { documents.keys.filter { untitledNumbers[$0] == nil }.sorted() }
    /// Called when a settings update changed the language-server overrides.
    @ObservationIgnored public var onLanguageServersChanged: (@MainActor ([String: ServerConfigOverride]) -> Void)?
    /// Run concurrently at the end of `stopAll()`: whatever else must stop before the app quits (the language
    /// servers, the terminals). Each hook runs once; `stopAll()` clears the list as it takes it.
    @ObservationIgnored public private(set) var onStopHooks: [@MainActor () async -> Void] = []
    public func addStopHook(_ hook: @escaping @MainActor () async -> Void) { onStopHooks.append(hook) }
    /// How many stop hooks are installed (tests check that rebinding adds none).
    package var stopHookCount: Int { onStopHooks.count }
    /// Called from `updateSettings` when the user's key overrides changed; the command registry resolves them into the keymap.
    @ObservationIgnored public var onKeybindingsChanged: (@MainActor ([String: String]) -> Void)?
    /// Go to Definition for the active tab's caret (set by the code panel; the menu and F12 call it).
    @ObservationIgnored public var goToDefinition: (@MainActor () -> Void)?
    /// The code-intelligence commands the code panel offers (hover, symbols, references, format); empty until it installs them.
    @ObservationIgnored public var intelHooks = IntelHooks()
    /// An opaque slot for the UI layer's language-server coordinator (AlloyCore cannot name that type).
    @ObservationIgnored public var languageServices: AnyObject?
    /// Called at the end of a persisting `updateSettings`, so a window can hand the saved settings to its other repos.
    @ObservationIgnored public var onSettingsSaved: (@MainActor (AlloySettings) -> Void)?
    /// Called after a settings update changed the git settings.
    @ObservationIgnored public var onGitSettingsChanged: (@MainActor (GitSettings) -> Void)?
    /// An opaque slot for the UI layer's git coordinator.
    @ObservationIgnored public var gitServices: AnyObject?
    /// An opaque slot for the UI layer's plugin coordinator.
    @ObservationIgnored public var pluginServices: AnyObject?
    /// Called after a settings update changed the `plugins` entries.
    @ObservationIgnored public var onPluginsChanged: (@MainActor ([String: PluginSetting]) -> Void)?
    /// The clock the workspace's timers use; the git service shares it so tests drive both by hand.
    public var scheduleClock: any AutosaveClock { autosaveClock }
    /// The unsent commit message of the Git tab.
    @ObservationIgnored public var persistedCommitDraft: String? { didSet { if persistedCommitDraft != oldValue { scheduleUIStateWrite() } } }
    /// Set by `stopAll()` and never cleared: from then on nothing launches a process.
    public private(set) var isShuttingDown = false
    /// Launches between their start and end; `stopAll()` waits for them to drain.
    @ObservationIgnored private var launchesInFlight = 0
    @ObservationIgnored var sessionLaunchFiles: SessionLaunchFiles { SessionLaunchFiles(supportDirectory: appSupport) }
    private static let sweptLaunchRoots = UnfairLock(initialState: Set<String>())
    /// Clears a crashed run's leftovers once per process and support directory, before this process writes any.
    static func sweepLaunchFilesOnce(_ files: SessionLaunchFiles) {
        if sweptLaunchRoots.withLock({ $0.insert(files.root.path).inserted }) { files.removeAll() }
    }
    @ObservationIgnored private var launchWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var restored = false
    @ObservationIgnored private let home: URL
    /// Restored sessions with a conversation whose earlier history has not been read yet.
    @ObservationIgnored var historyPending: Set<UUID> = []
    /// Whether the session's earlier conversation is still to be loaded into its transcript.
    public func isHistoryPending(_ id: Session.ID) -> Bool { historyPending.contains(id) }
    @ObservationIgnored var historyLoads: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var loaded = false
    @ObservationIgnored var records: [SessionRecord] = []
    @ObservationIgnored private var cachedExecutable: URL?
    /// What the CLI's settings files say its model and permission mode will be; the composer shows these before the first turn. Set once at open.
    public var claudeDefaults = ClaudeSettingsDefaults.none

    public init(projectRoot: URL, appSupport: URL, settings: AlloySettings,
                host: any ProjectHost,
                locate: (@Sendable (String?) async throws -> URL)? = nil,
                makeTransport: @escaping TransportFactory = { ClaudeProcess(configuration: $0) },
                makeACPTransport: ACPTransportFactory? = nil,
                agentDefinitions: @escaping @Sendable () -> [AgentDefinition] = { AgentPresets.all },
                agentSecrets: any AgentSecretStore = systemSecretStore(),
                agentDetector: AgentDetector = AgentDetector(),
                loginPATH: @escaping @Sendable () -> String? = { nil },
                now: @escaping () -> Date = Date.init,
                writeFile: (@Sendable (Data, URL, FileStamp?) async throws -> Bool)? = nil,
                home: URL? = nil,
                autosaveClock: any AutosaveClock = SystemAutosaveClock(),
                changes: ((URL) -> any FileChangeSource)? = nil,
                poolBusyTimeoutMS: Int = 1000) {
        self.poolBusyTimeoutMS = poolBusyTimeoutMS
        self.autosaveClock = autosaveClock
        self.host = host
        assert((host.id == .local) == host.fs.isLocal && host.fs.isLocal == host.processes.isLocal,
               "host.id, host.fs.isLocal and host.processes.isLocal must agree")
        self.changeFactory = changes ?? { host.changes(root: $0) }
        // host-local: guarded by host.id == .local (a project on another host takes the host branch)
        self.home = home ?? (host.id == .local ? FileManager.default.homeDirectoryForCurrentUser : host.processes.home)
        self.fileIndex = FileIndex(root: projectRoot, host: host)
        self.projectRoot = projectRoot; self.appSupport = appSupport; self.settings = settings; settingsBase = settings
        self.locate = locate ?? Self.hostLocate(host); self.loginPATH = loginPATH; self.makeTransport = makeTransport; self.now = now; self.writeFile = writeFile ?? Self.hostWriteFile(host)
        self.makeACPTransport = makeACPTransport; self.baseAgentDefinitions = agentDefinitions
        self.agentSecrets = agentSecrets; self.agentDetector = agentDetector
        self.storedLedger = ProjectLedger(projectRoot: projectRoot, resolvesOnDisk: host.id == .local)
        self.knowledgeScope = KnowledgeScope(ownRoot: projectRoot.path, resolvesOnDisk: host.id == .local)
        self.hasCurrentNote = { [weak self] path, stamp in
            self?.notes.notes(for: .file(path)).contains { $0.stamp == stamp } ?? false
        }
        self.notesTools = NotesTools.make(workspace: self)
        self.coordinationTools = CoordinationTools.make(workspace: self)
        self.themeTools = ThemeTools.make(workspace: self)
        self.hookRootForms = host.id == .local ? Self.hookRootForms(of: projectRoot) : [Self.lexicalPath(projectRoot.path)]
        self.branchName = host.id == .local ? Self.readBranchName(projectRoot: projectRoot) : nil   // remote: loaded by watchExternalGitDirectory
        codeLayout.onChatCollapsedChange = { [weak self] in self?.scheduleUIStateWrite() }
        codeLayout.onSidebarTabChange = { [weak self] in self?.scheduleUIStateWrite() }
        search.attach(self)
        codeLayout.onFocus = { [weak self] id in self?.noteFocus(.group(id)); self?.followActiveTabInTree() }
        fileTree.snapshotDidChange = { [weak self] in
            guard let self, let path = fileTreeSelection, !fileTree.snapshot.contains(path) else { return }
            fileTreeSelection = nil
        }
        if host.id != .local { remoteAvailability = .online }
    }

    // MARK: Local server

    /// The MCP tools enabled plugins offer; kept for the next server start and pushed to a running one.
    @ObservationIgnored private var pluginMCPTools: [any MCPTool] = []
    /// The plugin scopes a session launched now holds (set by the plugin coordinator; none without plugins).
    @ObservationIgnored public var pluginToolScopes: @MainActor () -> Set<MCPToolScope> = { [] }

    /// Every tool a session can reach: what the local server serves, and what `remoteToolCall` answers from.
    var allMCPTools: [any MCPTool] { notesTools + coordinationTools + themeTools + pluginMCPTools }

    /// The tool scopes a session of this workspace holds: shared notes when sharing is on, the theme tools for a theme session,
    /// and the plugins' own.
    func toolScopes(for s: Session) -> Set<MCPToolScope> {
        var scopes: Set<MCPToolScope> = settings.shareKnowledge ? [.shared] : []
        if s.purpose == .theme { scopes.insert(.theme) }
        scopes.formUnion(pluginToolScopes())
        return scopes
    }

    public func setPluginMCPTools(_ tools: [any MCPTool]) async {
        pluginMCPTools = tools
        #if canImport(Network)
        await localServer?.setPluginTools(tools)
        #endif
    }

    /// Takes `.plugin(id)` from every live token at once.
    public func revokePluginScope(_ id: String) async {
        for session in Array(remoteLaunchScopes.keys) { remoteLaunchScopes[session]?.remove(.plugin(id)) }
        #if canImport(Network)
        await localServer?.removeScope(.plugin(id))
        #endif
    }

    /// Test seam: makes the next server start fail, as a busy or denied listener would.
    @ObservationIgnored package var failServerStartForTesting = false

    /// Starts the loopback MCP server once. A failure is reported and the editor carries on without notes.
    func startServer() async {
        if let serverStart { await serverStart.value; return }
        guard !isShuttingDown else { return }
        #if canImport(Network)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let server = LocalServer(tools: allMCPTools, onListenerFailure: { [weak self] error in
                Task { @MainActor in await self?.listenerFailed(error) }
            }, report: { [weak self] message in
                Task { @MainActor in self?.report(message) }
            })
            await server.setHookHandler { [weak self] request, caller in
                await self?.answerHook(request, caller) ?? HookReply()
            }
            do {
                if failServerStartForTesting { throw CocoaError(.fileWriteUnknown) }
                let url = try await server.start()
                if isShuttingDown { await server.stop(); return }
                localServer = server
                serverURL = url
                // The plugin tools may have changed while the listener was starting.
                if !pluginMCPTools.isEmpty { await server.setPluginTools(pluginMCPTools) }
            } catch {
                report("Shared notes are unavailable: \(error.localizedDescription)")
            }
        }
        serverStart = task
        await task.value
        #else
        // No Network.framework here: the loopback MCP listener is the laptop's, a Linux host never starts one.
        report("Shared notes are unavailable: no local MCP server on this platform")
        #endif
    }

    /// The listener died after it was ready. Its port is free again, so nothing may keep pointing sessions at it: a
    /// process that took the port would be handed each new session's bearer token and could answer pre-approved tool
    /// calls. New launches go without sharing; sessions already running keep a dead URL until their next relaunch.
    package func listenerFailed(_ error: Error) async {
        report("Shared notes stopped working: \(error.localizedDescription)")
        #if canImport(Network)
        let server = localServer
        localServer = nil
        #endif
        serverURL = nil
        mcpTokens.removeAll()
        #if canImport(Network)
        await server?.stop()
        #endif
    }

    /// The bearer token for a session, minted on first use. Nil when the server is not running.
    func mcpToken(for id: UUID, scopes: Set<MCPToolScope>) async -> String? {
        await startServer()
        await revocations[id]?.value
        #if canImport(Network)
        guard !isShuttingDown, let server = localServer else { return nil }
        let token = await server.token(for: id, scopes: scopes)
        mcpTokens[id] = token
        return token
        #else
        return nil
        #endif
    }

    /// Revocations in flight; a relaunch of the same session waits for its own, so a new token is never revoked.
    @ObservationIgnored private var revocations: [UUID: Task<Void, Never>] = [:]

    private func revokeToken(for id: UUID) {
        remoteLaunchScopes.removeValue(forKey: id)
        remoteReplayFilters.removeValue(forKey: id)
        #if canImport(Network)
        guard mcpTokens.removeValue(forKey: id) != nil, let server = localServer else { return }
        let previous = revocations[id]
        revocations[id] = track { [weak self] in
            await previous?.value
            await server.revoke(session: id)
            if self?.mcpTokens[id] == nil { self?.revocations.removeValue(forKey: id) }
        }
        #endif
    }

    // MARK: Sessions

    @discardableResult
    public func newSession(name: String) async -> Session { await newSession(name: name, purpose: .coding) }

    /// `/theme [description]`: a new session that makes a theme with the user, on `backend` (the default agent when nil). Its first message is the description
    /// (or a stock opening line), because a stream-json session sits silent until it gets one.
    @discardableResult
    public func newThemeSession(description: String?, backend: SessionBackend? = nil) async -> Session {
        let trimmed = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let shown = trimmed.count > 40 ? String(trimmed.prefix(40)) + "\u{2026}" : trimmed
        let s = await newSession(name: trimmed.isEmpty ? "Theme: new" : "Theme: \(shown)", purpose: .theme,
                                 backend: backend ?? defaultBackend)
        guard session(s.id) != nil else { return s }
        selectedSessionID = s.id
        let first = trimmed.isEmpty ? "Help me make an Alloy theme." : trimmed
        await send(OutgoingMessage(text: first, images: [], priority: nil), to: s.id, routeSlash: false)
        return s
    }

    /// New Session with an agent: a session run by an ACP agent (or Claude) and selected.
    @discardableResult
    public func newSession(name: String, backend: SessionBackend) async -> Session {
        await newSession(name: name, purpose: .coding, select: true, backend: backend)
    }

    /// The "+" button and ⌘N: creates a session and switches to it. `newSession` alone selects only when nothing is
    /// selected (restore and theme paths rely on that).
    @discardableResult
    public func newSessionFromUser(name: String) async -> Session {
        await newSession(name: name, purpose: .coding, select: true)
    }

    @discardableResult
    func newSession(name: String, purpose: SessionPurpose, select: Bool = false,
                    backend: SessionBackend = .claude, dormant: Bool = false) async -> Session {
        if host.id == .local { ensureLoaded() } else { await prepareStore() }
        let s = Session(id: UUID(), name: allowedName(name, for: nil), colorIndex: records.count % 12, projectRoot: projectRoot,
                        purpose: purpose, backend: backend, agentName: agentDisplayName(for: backend))
        if Self.isReserved(name) { s.transcript.appendNotice(kind: .commandOutput, text: Self.reservedNotice(for: s.name)) }
        if isShuttingDown {
            // Not registered and never launched; the caller gets a stopped session.
            s.status = .exited(status: 0, message: "Stopped")
            return s
        }
        sessions.append(s)
        if select || selectedSessionID == nil { selectedSessionID = s.id }
        persistSessions()
        // A scratch window's agent starts at the first prompt, when its folder exists: until then the session is dormant, as a
        // restored one is, and the first send wakes it.
        // `dormant` asks for the same (the auto-created first session of an opened project).
        if scratchPending || dormant { s.status = .dormant; return s }
        await launch(s, resume: false)
        return s
    }

    /// Resolved once, off the main actor (the login-shell lookup can take seconds), then cached.
    private func resolveExecutable() async throws -> URL {
        if let cachedExecutable { return cachedExecutable }
        let locate = self.locate
        let path = settings.effectiveClaudePath()
        let loginPATH = self.loginPATH
        let generation = settingsGeneration
        let (url, login) = try await Task.detached { (try await locate(path), loginPATH()) }.value
        // Settings changed while locating: this result is for the old path, so use it once but do not cache it.
        if generation == settingsGeneration {
            cachedExecutable = url
            cachedLoginPATH = .some(login)
        }
        return url
    }

    /// Saves to Alloy's own settings file and applies to launches from now on. Running sessions are untouched.
    /// With `persist: false` the settings take effect in memory only (a slider drag's live steps); call ``persistSettings()`` when the edit ends.
    /// A save keeps what other processes wrote meanwhile, and those values take effect here too.
    public func updateSettings(_ new: AlloySettings, persist: Bool = true) throws {
        var s = new
        if persist {
            s = try s.saveMerging(base: settingsBase, appSupport: appSupport)
            settingsBase = s
            settingsSaveCount += 1
            settingsUnsaved = false
        } else {
            settingsUnsaved = true
        }
        let launchOptionsChanged = s.shareKnowledge != settings.shareKnowledge
            || s.askBeforeSharedNotes != settings.askBeforeSharedNotes
            || s.shareAcrossProjects != settings.shareAcrossProjects
        let visibilityChanged = s.shareKnowledge != settings.shareKnowledge || s.shareAcrossProjects != settings.shareAcrossProjects
        let serversChanged = s.languageServers != settings.languageServers
        let gitChanged = s.git != settings.git
        let pluginsChanged = s.plugins != settings.plugins
        let keybindingsChanged = s.keybindings != settings.keybindings
        let changedAgents = Set(s.agents.filter { n in settings.agents.first { $0.id == n.id } != n }.map(\.id))
        settings = s
        if gitChanged { onGitSettingsChanged?(s.git) }
        if keybindingsChanged { onKeybindingsChanged?(s.keybindings) }
        themeWorkshop?.settingsDidChange()
        if serversChanged { onLanguageServersChanged?(s.languageServers) }
        if pluginsChanged { onPluginsChanged?(s.plugins) }
        if visibilityChanged { reloadKnowledgeAfterSettingsChange() }
        settingsGeneration += 1
        cachedExecutable = nil
        // Live sessions pick up the new launch options at their next idle point; dormant ones at their next wake.
        if launchOptionsChanged {
            for session in sessions where live[session.id] != nil || session.status == .starting { relaunchWhenIdle(session.id) }
        }
        // A changed custom agent applies to its live sessions at their next idle point, like the launch options above.
        if !changedAgents.isEmpty {
            for session in sessions where live[session.id] != nil || session.status == .starting {
                if case .acp(let id) = session.backend, changedAgents.contains(id) { relaunchWhenIdle(session.id) }
            }
        }
        if persist { onSettingsSaved?(s) }
    }

    /// Settings another workspace of this process has just saved: they take effect here without a write.
    public func adoptSavedSettings(_ s: AlloySettings) throws {
        settingsBase = s
        try updateSettings(s, persist: false)
        settingsUnsaved = false
    }

    /// How many times the settings were written to disk; tests count drag saves with it.
    @ObservationIgnored public private(set) var settingsSaveCount = 0
    @ObservationIgnored private var settingsUnsaved = false

    /// Writes settings changed with `persist: false` to disk, once. Nothing to write is a no-op.
    public func persistSettings() throws {
        guard settingsUnsaved else { return }
        try updateSettings(settings)
    }

    /// Replaces the session's process with a fresh `--resume` one carrying the current settings, once the session
    /// is idle. A running turn is never cut off. A dormant session needs nothing: its next wake uses the settings.
    public func relaunchWhenIdle(_ id: Session.ID) {
        guard let s = session(id), live[id] != nil || s.status == .starting else { return }
        pendingRelaunch.insert(id)
        if s.status == .idle { track { [weak self] in await self?.applyPendingRelaunch(id) } }
    }

    private func isAtRest(_ s: Session) -> Bool { s.status == .idle && s.queued.isEmpty && !turnPending.contains(s.id) }

    private func applyPendingRelaunch(_ id: Session.ID) async {
        guard pendingRelaunch.contains(id), let s = session(id), !isShuttingDown, isAtRest(s), live[id] != nil,
              !draining.contains(id), !relaunching.contains(id), queued[id]?.isEmpty ?? true else { return }
        pendingRelaunch.remove(id)
        relaunching.insert(id)
        defer { relaunching.remove(id) }
        // From here sends join the queue (a starting session's way), and the queue survives the swap.
        s.status = .starting
        exitedWhileDraining.remove(id)
        forgetPending(for: id)
        releaseAwaitingEcho(for: id)
        revokeToken(for: id)
        if let entry = live.removeValue(forKey: id) {
            entry.task.cancel()
            shellWindows.removeValue(forKey: id)
            // Waited for, so two processes never resume one conversation at once. The CLI restores the model and
            // the permission mode on `--resume` (probed), so nothing is re-sent.
            await endForReplacement(entry.transport)
        }
        turnPending.remove(id)
        s.transcript.finalizeStreaming()
        s.transcript.interruptRunningTools()
        await checkForkPoint(s)
        await launch(s, resume: s.hasTurn || s.forkSource != nil, forkFrom: s.forkSource, forkAt: s.forkPoint)
        if live[id] != nil { s.transcript.appendNotice(kind: .commandOutput, text: "Settings applied") }
    }

    /// Replaces an ACP session's agent process with a fresh one that restores the conversation (resume, else load, else
    /// new): Restart after the watchdog, and the return from a terminal sign-in. Messages that waited in the old
    /// transport behind the turn are told about, not resent.
    public func restartACP(_ id: Session.ID) async {
        guard let s = session(id), s.backend.isACP, !isShuttingDown, !relaunching.contains(id) else { return }
        relaunching.insert(id)
        defer { relaunching.remove(id) }
        s.status = .starting
        exitedWhileDraining.remove(id)
        forgetPending(for: id)
        releaseAwaitingEcho(for: id)
        revokeToken(for: id)
        cancelACPFsApprovals(session: id)
        if let entry = live.removeValue(forKey: id) {
            entry.task.cancel()
            shellWindows.removeValue(forKey: id)
            await endForReplacement(entry.transport)
        }
        turnPending.remove(id)
        s.transcript.finalizeStreaming()
        s.transcript.interruptRunningTools()
        s.transcript.cancelPendingPermissions()
        s.transcript.abandonQueued()
        await launch(s, resume: true)
    }

    /// Called as events arrive: lets work that waited for the session's idle point go.
    private func sessionMayBeIdle(_ s: Session) {
        guard isAtRest(s) else { return }
        if let waiters = idleWaiters.removeValue(forKey: s.id) { for w in waiters { w.resume(returning: true) } }
        if pendingRelaunch.contains(s.id) { track { [weak self] in await self?.applyPendingRelaunch(s.id) } }
    }

    private func releaseIdleWaiters(_ id: UUID, reachedIdle: Bool) {
        if let waiters = idleWaiters.removeValue(forKey: id) { for w in waiters { w.resume(returning: reachedIdle) } }
    }

    // MARK: Fork

    /// Starts a new session from a copy of the session's conversation (`--resume <id> --fork-session`). The source
    /// keeps going on its own. Returns nil, with a notice in the source's chat, when there is nothing to fork.
    /// A running source is forked at its next idle point.
    @discardableResult
    public func fork(_ id: Session.ID, name: String?) async -> Session? {
        await afterEarlierSends(id)
        guard let source = session(id), !isShuttingDown else { return nil }
        guard source.hasConversation else {
            source.transcript.appendNotice(kind: .error, text: "Nothing to fork yet")
            return nil
        }
        if source.status == .working || source.status == .awaitingPermission || !source.queued.isEmpty {
            source.transcript.appendNotice(kind: .commandOutput, text: "Forking when idle\u{2026}")
            let go = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                idleWaiters[id, default: []].append(c)
            }
            guard go, !isShuttingDown, session(id) != nil else {
                if !isShuttingDown { source.transcript.appendNotice(kind: .error, text: "Fork cancelled") }
                return nil
            }
        }
        if host.id != .local {
            await prepareStore()
            guard !isShuttingDown, session(id) != nil else { return nil }
        } else { ensureLoaded() }
        // A source that never ran a turn has no conversation file for the CLI to resume or fork (its init only
        // announced an id): the fork is simply a fresh session with the source's settings.
        if !source.hasTurn, source.forkSource == nil {
            let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fork = Session(id: UUID(), name: trimmed.isEmpty ? "\(source.name) (fork)" : allowedName(trimmed, for: nil),
                               colorIndex: records.count % 12, projectRoot: projectRoot,
                               model: source.model, permissionMode: source.permissionMode, purpose: source.purpose,
                               effort: source.effort)
            if Self.isReserved(trimmed) { fork.transcript.appendNotice(kind: .commandOutput, text: Self.reservedNotice(for: fork.name)) }
            sessions.append(fork)
            selectedSessionID = fork.id
            persistSessions()
            await launch(fork, resume: false)
            return fork
        }
        // The point the fork starts from. An unsent fork being forked again keeps its own point (it has no file yet).
        let point: String?
        if source.forkSource != nil { point = source.forkPoint } else {
            let url = await transcriptURL(source.cliSessionID)
            point = await transcriptProbe(url) { TranscriptFile.lastMessageUUID(in: $0) } ?? nil
            if isShuttingDown || session(id) == nil { return nil }
        }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fork = Session(id: UUID(), name: trimmed.isEmpty ? "\(source.name) (fork)" : allowedName(trimmed, for: nil),
                           colorIndex: records.count % 12, projectRoot: projectRoot,
                           hasConversation: true, model: source.model, permissionMode: source.permissionMode,
                           forkSource: source.forkSource ?? source.cliSessionID, forkPoint: point, purpose: source.purpose, effort: source.effort)
        if Self.isReserved(trimmed) { fork.transcript.appendNotice(kind: .commandOutput, text: Self.reservedNotice(for: fork.name)) }
        sessions.append(fork)
        // Before the selection: selecting a session with pending history is what loads it, at the fork point.
        historyPending.insert(fork.id)
        forkHistorySource[fork.id] = fork.forkSource
        forkHistoryPoint[fork.id] = fork.forkPoint
        selectedSessionID = fork.id
        readIndex.copy(from: source.id, to: fork.id, generation: compactionGeneration[fork.id, default: 0],
                       fromGeneration: compactionGeneration[source.id, default: 0])
        for e in readIndex.entries(of: fork.id) { markReadDirty(session: fork.id, key: e.path) }
        persistReads()
        copyTold(from: source.id, to: fork.id)
        copyOverlapTold(from: source.id, to: fork.id)
        persistSessions()
        await launch(fork, resume: true, forkFrom: fork.forkSource, forkAt: fork.forkPoint)
        return fork
    }

    /// Fork launches that passed `--resume-session-at` and have not shown their init yet.
    @ObservationIgnored private var launchedAtForkPoint: Set<UUID> = []

    /// Whether a CLI's exit text says it refused the fork point (the flag itself, or a uuid it does not know:
    /// "No message found with message.uuid of: ...").
    private static func rejectsForkPoint(_ stderr: String) -> Bool {
        let t = stderr.lowercased()
        return t.contains("resume-session-at") || t.contains("unknown option") || t.contains("no message found")
    }

    /// The CLI refused the fork point before the fork's first init: drop it and launch once more from the source's
    /// latest point. The retry carries no point, so it cannot loop.
    private func retryWithoutForkPoint(_ s: Session) async {
        guard !isShuttingDown, session(s.id) != nil, s.forkPoint != nil, s.forkSource != nil, case .exited = s.status else { return }
        s.forkPoint = nil
        persistSessions()
        s.transcript.appendNotice(kind: .commandOutput,
                                  text: "Couldn't fork at the exact point; the fork starts from the source's latest point.")
        s.status = .starting
        await launch(s, resume: true, forkFrom: s.forkSource, forkAt: nil)
    }

    /// Before an unsent fork launches: the CLI refuses a `--resume-session-at` uuid its source file does not hold, so a
    /// point that is gone is dropped (the fork then starts from the source's latest point) and the user is told.
    private func checkForkPoint(_ s: Session) async {
        guard let source = s.forkSource, let point = s.forkPoint else { return }
        let url = await transcriptURL(source)
        // A missing file is wake's concern.
        guard let there = await transcriptProbe(url, { TranscriptFile.contains($0, uuid: point) }) else { return }
        guard !there, s.forkPoint == point else { return }
        s.forkPoint = nil
        s.transcript.appendNotice(kind: .commandOutput, text: "This fork's source has moved on; the fork now starts from its latest point.")
        persistSessions()
    }

    /// The CLI's transcript file of `cliSessionID`. It lives on the machine that runs the agent, so for a project on
    /// another host the slug comes from the host's real path and the home is the host's.
    private func transcriptURL(_ cliSessionID: String) async -> URL {
        if host.id == .local { return TranscriptFile.url(cliSessionID: cliSessionID, projectRoot: projectRoot, home: home) }
        // The root the host answered at attach (or the one already learned); a lookup per history load only when neither is known.
        let real: String
        if let known = host.attachedRealRoot(of: projectRoot) ?? remoteRealRoot { real = known } else { real = await host.fs.realpath(projectRoot).path }
        return TranscriptFile.url(cliSessionID: cliSessionID, realProjectPath: real, home: home)
    }

    /// `probe` over a transcript file's bytes; nil when the file cannot be read. This Mac maps and probes it in one
    /// detached task off the main actor (a transcript can be large); another host reads it through `host.fs` first.
    private func transcriptProbe<T: Sendable>(_ url: URL, _ probe: @escaping @Sendable (Data) -> T) async -> T? {
        if host.id == .local {
            return await Task.detached { () -> T? in
                // host-local: guarded by host.id == .local (a project on another host takes the host branch)
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                return probe(data)
            }.value
        }
        guard let data = try? await host.fs.read(url, limit: nil) else { return nil }
        return await Task.detached { probe(data) }.value
    }

    /// Fills `detectedClaudePath` with what auto-detection finds (no override), for the settings placeholder.
    /// Runs the lookup once; later calls keep the first answer.
    public func detectClaude() async {
        if detectedClaudePath != nil { return }
        let locate = self.locate
        detectedClaudePath = await Task.detached { (try? await locate(nil))?.path }.value
    }

    private func launch(_ s: Session, resume: Bool, forkFrom: String? = nil, forkAt: String? = nil) async {
        if isShuttingDown { markStopped(s); return }
        launchesInFlight += 1
        exitedWhileDraining.remove(s.id)
        // A launch starts the stream afresh: no filter of an earlier attach applies, and an earlier stop is over.
        remoteReplayFilters.removeValue(forKey: s.id)
        userStoppedSessions.remove(s.id)
        defer {
            stoppedDuringLaunch.remove(s.id)
            userStoppedSessions.remove(s.id)
            exitedWhileDraining.remove(s.id)
            launchesInFlight -= 1
            if launchesInFlight == 0 {
                let waiters = launchWaiters
                launchWaiters.removeAll()
                for w in waiters { w.resume() }
            }
        }
        if scratchPending, !(await createScratchFolder(for: s)) { return }
        if case .acp(let agentID) = s.backend {
            await launchACP(s, agentID: agentID)
            return
        }
        let exe: URL
        do { exe = try await resolveExecutable() } catch let e as ClaudeNotFound {
            failLaunch(s, claudeNotFoundMessage(tried: e.tried), hint: claudeHint)
            return
        } catch {
            failLaunch(s, "Could not locate claude: \(error.localizedDescription)", hint: claudeHint)
            return
        }
        // The scopes the session had before this launch froze today's (a session that turns out to be running keeps the ones it launched with).
        let priorRemoteScopes = remoteLaunchScopes[s.id]
        // Sharing needs the server and this session's token; without either the session launches as if sharing were off.
        let scopes = toolScopes(for: s)
        let shared = scopes.contains(.shared), theme = scopes.contains(.theme)
        // A session on another host gets its server from that host (`AlloyToolsRequest`): no token is minted here.
        let remote = host.id != .local
        let token = scopes.isEmpty || remote ? nil : await mcpToken(for: s.id, scopes: scopes)
        if stoppedDuringLaunch.contains(s.id) || isShuttingDown { markStopped(s); return }
        s.beginProcess()
        sessionRunEnded.remove(s.id)
        // The CLI keeps the model on a fork but starts it in the default permission mode (probed): a fork's
        // process gets the mode the fork inherited, whether it is new, woken or relaunched before its first turn.
        if forkFrom != nil, let mode = s.permissionMode.flatMap(PermissionMode.init(rawValue:)),
           !(deferredControls[s.id] ?? []).contains(where: { if case .mode = $0 { true } else { false } }) {
            deferredControls[s.id, default: []].insert(.mode(mode), at: 0)
        }
        var configuration = LaunchConfiguration(executable: exe, projectDirectory: projectRoot,
                                                sessionID: s.id, resume: resume,
                                                resumeID: resume ? (forkFrom ?? s.cliSessionID) : nil,
                                                loginPATH: cachedLoginPATH ?? nil)
        configuration.forkSession = forkFrom != nil
        configuration.effort = s.effort
        configuration.resumeSessionAt = forkFrom != nil ? forkAt : nil
        if configuration.resumeSessionAt != nil { launchedAtForkPoint.insert(s.id) } else { launchedAtForkPoint.remove(s.id) }
        if remote, !scopes.isEmpty {
            // The host writes the launch files (with its own token) and tunnels the tools back here; nothing is written or minted on
            // this Mac. The scopes are the same a local launch would get, frozen for the session.
            remoteLaunchScopes[s.id] = scopes
            persistSessions()
            var prompts: [String] = []
            if shared { prompts.append(Guidance.text(shareKnowledge: settings.shareKnowledge, shareAcrossProjects: settings.shareAcrossProjects)) }
            if theme { prompts.append(ThemeGuidance.text) }
            configuration.alloyTools = AlloyToolsRequest(mcp: true, hooks: shared, guidance: prompts.isEmpty ? nil : prompts.joined(separator: "\n\n"))
            configuration.allowedTools = settings.askBeforeSharedNotes ? []
                : (shared ? Guidance.alloyToolNames : []) + (theme ? Guidance.themeToolNames : [])
        } else if let token, let url = serverURL {
            // The token goes to the CLI in 0600 files, never in the arguments. A write failure fails the launch
            // visibly: falling back to inline JSON would put the token in `ps`.
            do {
                let files = sessionLaunchFiles
                Self.sweepLaunchFilesOnce(files)
                let paths = try files.write(sessionID: s.id, mcpConfig: MCPServer.config(url: url, token: token),
                                            settings: shared ? Hooks.settingsJSON(url: url, token: token) : nil)
                configuration.mcpConfigArgument = paths.mcpConfigPath
                configuration.settingsArgument = paths.settingsPath
            } catch {
                failLaunch(s, "Could not prepare claude's launch files: \(error.localizedDescription)")
                return
            }
            var prompts: [String] = []
            if shared { prompts.append(Guidance.text(shareKnowledge: settings.shareKnowledge, shareAcrossProjects: settings.shareAcrossProjects)) }
            if theme { prompts.append(ThemeGuidance.text) }
            configuration.appendSystemPrompt = prompts.joined(separator: "\n\n")
            configuration.allowedTools = settings.askBeforeSharedNotes ? []
                : (shared ? Guidance.alloyToolNames : []) + (theme ? Guidance.themeToolNames : [])
        } else if theme, !remote {
            s.transcript.appendNotice(kind: .error, text: "Theme tools are unavailable: Alloy's local server is not running.")
        }
        launchAllowedTools[s.id] = Set(configuration.allowedTools)
        let transport = makeTransport(configuration)
        if host.id != .local, transport is any LocalProcessTransport {
            failLaunch(s, Self.remoteAgentsUnavailable)
            return
        }
        let stream: AsyncStream<ProcessEvent>
        do { stream = try await transport.start() } catch {
            failLaunch(s, "Could not start claude: \(error.localizedDescription)", hint: claudeHint)
            return
        }
        if stoppedDuringLaunch.contains(s.id) || isShuttingDown {
            await release(transport, sessionID: s.id)
            markStopped(s)
            return
        }
        // A session of another host that this launch found already running is attached like a restored one (its chat is reloaded, and it
        // is not initialised again); the local path is exactly as before.
        let attachedRunning = host.id != .local ? await attachedToRunning(transport) : false
        if attachedRunning {
            restorePriorRemoteScopes(priorRemoteScopes, for: s)
            guard await reloadAttachedChat(s, transport: transport) else { return }
        }
        await runSession(s, transport: transport, stream: stream, initialStatus: .idle, initializing: !attachedRunning)
    }

    /// After the chat was rebuilt from the transcript, which lacks the messages that woke or waited for this session (they wait in `queued`):
    /// they show again, as they did when they were sent.
    func reshowQueuedMessages(of s: Session) {
        // A bubble the rebuilt chat already shows (a send that landed after the rebuild began, or a message the transcript holds) is not shown twice.
        for m in queued[s.id] ?? [] where !s.transcript.contains(id: m.uuid) {
            if let origin = m.message.origin {
                s.transcript.appendSessionMessage(id: m.uuid, direction: origin.isSystem ? .system : .from, peer: AlreadyRead.oneLine(origin.senderName),
                                                  peerID: origin.sender, text: origin.body, queued: nil, wire: m.message.text)
            } else {
                s.transcript.appendUser(text: m.message.text, imageCount: m.message.images.count, id: m.uuid, queued: nil)
            }
        }
    }

    /// Delivers, in order, the messages sent while a session was being attached (it was starting, so they queued). Joined by sends that
    /// land meanwhile, like `runSession`'s loop; nothing is left in the queue when it ends.
    func deliverQueuedAfterAttach(_ s: Session, transport: any SessionTransport) async {
        guard queued[s.id]?.isEmpty == false else { return }
        draining.insert(s.id)
        defer { draining.remove(s.id) }
        await drainQueuedMessages(of: s, via: transport)
    }

    /// Delivers the session's queued messages in order, including those that join meanwhile. Stopped while delivering: the rest is dropped
    /// silently. Exited: the rest is dropped and the user told once. Nothing is left queued when it ends. The caller holds `draining`.
    private func drainQueuedMessages(of s: Session, via transport: any SessionTransport) async {
        while let m = queued[s.id]?.first {
            queued[s.id]?.removeFirst()
            guard live[s.id] != nil else {
                settleTold(m.pending, sent: false)
                discardQueue(for: s.id)
                if exitedWhileDraining.remove(s.id) != nil {
                    s.transcript.appendNotice(kind: .error, text: "Message not sent: session ended")
                }
                break
            }
            await deliverUser(.user(content: Self.content(m.message, context: m.context), uuid: m.uuid, priority: nil),
                              uuid: m.uuid, pending: m.pending, via: transport, to: s)
        }
        discardQueue(for: s.id)
    }

    /// An attach that failed (the session ended between the list and the attach, or the link dropped) leaves the messages sent meanwhile
    /// undelivered: they are let go of and the user is told, so none is stranded silently (the bubble stays; sending again wakes the session).
    func noteQueuedMessagesNotSent(of s: Session) {
        guard discardQueue(for: s.id) else { return }
        s.transcript.appendNotice(kind: .error, text: "Message not sent: could not attach to the running session. Send it again.")
    }

    /// A launch that attached to a running session puts back the scopes the session launched with (the launch froze today's before it knew).
    func restorePriorRemoteScopes(_ prior: Set<MCPToolScope>?, for s: Session) {
        guard remoteLaunchScopes[s.id] != prior else { return }
        if let prior { remoteLaunchScopes[s.id] = prior } else { remoteLaunchScopes.removeValue(forKey: s.id) }
        persistSessions()
    }

    /// A transport of a session on another host that attached to one the host already runs.
    func attachedToRunning(_ transport: any SessionTransport) async -> Bool {
        guard let remote = transport as? any DetachingTransport else { return false }
        return await remote.attachedToRunningSession()
    }

    /// Reloads the chat of a session a launch attached to (as `attachRemoteSession` does). False when a stop or a quit came meanwhile:
    /// the transport is then let go of (or stopped, for the user's Stop) and the session marked stopped.
    func reloadAttachedChat(_ s: Session, transport: any SessionTransport) async -> Bool {
        if s.hasConversation {
            await reloadChat(s)
            reshowQueuedMessages(of: s)
        }
        if stoppedDuringLaunch.contains(s.id) || isShuttingDown {
            await release(transport, sessionID: s.id)
            markStopped(s)
            return false
        }
        return true
    }

    /// Registers a started transport, forwards its events, and delivers what waited for it. Shared by both backends. `initializing`
    /// false: the session was already running (its host initialised it), so nothing is sent to set it up.
    func runSession(_ s: Session, transport: any SessionTransport, stream: AsyncStream<ProcessEvent>,
                    initialStatus: SessionStatus, initializing: Bool = true) async {
        // stream-json emits init only after the first message, so a started Claude session is idle; an ACP session
        // is starting until its handshake completes.
        s.status = initialStatus
        let task = consume(stream, of: s)
        live[s.id] = (transport, task)
        draining.insert(s.id)
        defer { draining.remove(s.id) }
        // First on the wire, so the command list arrives before the user types a slash.
        if initializing { await sendControl(.initialize, kind: .initialize, via: transport, to: s) }
        // Model or mode changes asked for before the process was up go out before any queued message, so
        // "/plan" then "do X" on a dormant session runs "do X" in plan mode.
        while let c = deferredControls[s.id]?.first, live[s.id] != nil {
            deferredControls[s.id]?.removeFirst()
            switch c {
            case .model(let m): await sendControl(.setModel(m), kind: .setModel(m), via: transport, to: s)
            case .mode(let m): await sendControl(.setPermissionMode(m.rawValue), kind: .setMode(m.rawValue), via: transport, to: s)
            }
        }
        deferredControls.removeValue(forKey: s.id)
        // The last await before `draining` is released: a send that lands while a message is delivered joins
        // this loop, and nothing can land in the queue after it ends.
        await drainQueuedMessages(of: s, via: transport)
        // A setting that changed while this launch ran takes effect at the first idle point after it.
        if pendingRelaunch.contains(s.id) { track { [weak self] in await self?.applyPendingRelaunch(s.id) } }
    }

    private enum PendingControl { case model(String), mode(PermissionMode) }
    @ObservationIgnored private var deferredControls: [Session.ID: [PendingControl]] = [:]

    /// A control asked for while no process runs: wake a dormant session, and apply it once the process is up.
    private func deferControl(_ c: PendingControl, for s: Session) async {
        guard s.status == .dormant || s.status == .starting else {
            if live[s.id] == nil { noteSessionEnded(s) }
            return
        }
        deferredControls[s.id, default: []].append(c)
        if s.status == .dormant { await wake(s.id) }
    }

    /// The one "Session has ended" notice a message or control sent to a dead session leaves.
    private func noteSessionEnded(_ s: Session) {
        let ended = s.transcript.blocks.contains { if case .notice(_, .error, "Session has ended") = $0 { return true } else { return false } }
        if !ended { s.transcript.appendNotice(kind: .error, text: "Session has ended") }
    }

    /// What to do when Claude cannot be found or started; shown with every Claude launch failure.
    public static let claudeInstallHint = "Install Claude Code and run `claude` once to sign in, or set its path in Settings"

    /// The server's name in a remote project; nil on this Mac.
    private var claudeServer: String? { if case .remote(let alias) = host.id { alias } else { nil } }

    /// ``claudeInstallHint``, or for a remote project what to do on its server.
    private var claudeHint: String {
        guard let server = claudeServer else { return Self.claudeInstallHint }
        return "Install Claude Code on \(server) and run `claude` there once to sign in"
    }

    private func claudeNotFoundMessage(tried: [String]) -> String {
        let list = tried.filter { !$0.isEmpty }.joined(separator: ", ")
        let listed = list.isEmpty ? "" : " Tried: \(list)."
        if let server = claudeServer { return "claude not found on \(server).\(listed)" }
        return "claude not found.\(listed) Set a path in Alloy settings or ALLOY_CLAUDE_PATH."
    }

    /// Marks the launch failed. The reason (with `hint`, when given) is the session's status text, an error notice in
    /// its transcript, and the chat's failure row, whether or not a message was waiting.
    func failLaunch(_ s: Session, _ message: String, hint: String? = nil) {
        revokeToken(for: s.id)
        sessionLaunchFiles.remove(sessionID: s.id)
        if stoppedDuringLaunch.contains(s.id) { markStopped(s); return }
        noteThemeSessionEnded(s.id)
        let full = [message, hint].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        s.status = .failedToLaunch(full)
        deferredControls.removeValue(forKey: s.id)
        s.transcript.appendNotice(kind: .error, text: full)
        if discardQueue(for: s.id) {
            s.transcript.appendNotice(kind: .error,
                                      text: "Message not sent: \(s.backend.isACP ? s.agentName : "Claude") could not start")
        }
    }

    /// Tells the theme workshop a theme session's process is gone, so it can drop that session's preview.
    private func noteThemeSessionEnded(_ id: UUID) {
        guard session(id)?.purpose == .theme else { return }
        themeWorkshop?.themeSessionEnded(id)
    }

    /// The id plugins hear for a session's backend: `claude`, or the ACP agent definition id.
    func pluginAgent(of s: Session) -> String { s.backend.agentID ?? "claude" }

    /// Reports the end of the session's process run to plugins, once per run.
    func noteRunEnded(_ s: Session) {
        guard sessionRunEnded.insert(s.id).inserted else { return }
        onSessionEvent?(.ended(sessionID: s.id, agent: pluginAgent(of: s)))
    }

    func markStopped(_ s: Session) {
        noteRunEnded(s)
        noteThemeSessionEnded(s.id)
        pendingRelaunch.remove(s.id)
        turnPending.remove(s.id)
        revokeToken(for: s.id)
        sessionLaunchFiles.remove(sessionID: s.id)
        forgetPending(for: s.id)
        dropClaims(session: s.id)
        releaseAwaitingEcho(for: s.id)
        discardQueue(for: s.id)
        deferredControls.removeValue(forKey: s.id)
        s.transcript.finalizeStreaming()
        s.transcript.interruptRunningTools()
        s.status = .exited(status: 0, message: "Stopped")
    }

    func handle(_ event: ProcessEvent, session s: Session) {
        // A session on another host that the user is stopping: its exit, which the host publishes before it answers the stop, is `stop`'s
        // to show ("Stopped"), not an "exited" notice.
        if host.id != .local, userStoppedSessions.contains(s.id), case .exited = event { return }
        let persisted = persistedState(s)
        if case .message(.controlResponse(let rid, let result)) = event {
            // Only answers to requests Alloy issued; anything else is not ours.
            if let pending = pendingControls[rid], pending.session == s.id {
                pendingControls.removeValue(forKey: rid)
                route(result, to: pending.kind, session: s)
            }
            return
        }
        // Plan mode asks about tools that were launched pre-approved; Alloy's own tools are answered here, with no card.
        if case .message(.controlRequest(let req)) = event, case .canUseTool(let name, let input, _, _, _) = req.kind,
           launchAllowedTools[s.id]?.contains(name) == true, let t = live[s.id]?.transport {
            Task { @MainActor [weak self] in await self?.deliver(.allow(requestID: req.requestID, updatedInput: input), via: t, to: s) }
            return
        }
        s.handle(event)
        switch event {
        case .message(.systemInit), .message(.result), .exited: turnPending.remove(s.id)
        default: break
        }
        if case .message(.result(let r)) = event {
            onSessionEvent?(.turnEnded(sessionID: s.id, isError: r.isError, agent: pluginAgent(of: s)))
        }
        sessionMayBeIdle(s)
        trackShellWindows(event, session: s)
        trackReads(event, session: s)
        if case .message(.userEcho(_, _, let uuid, _)) = event { noteEcho(uuid: uuid, session: s); noteTugEcho(uuid: uuid) }
        if case .message(.controlRequest(let req)) = event, case .canUseTool(let name, let input, _, _, _) = req.kind,
           name == "AskUserQuestion" || name == "ExitPlanMode" {
            promptInputs[req.requestID] = (s.id, input)
        }
        if case .message(.controlCancel(let rid)) = event { promptInputs.removeValue(forKey: rid) }
        if case .exited = event {
            noteRunEnded(s)
            pendingRelaunch.remove(s.id)
            cancelACPFsApprovals(session: s.id)
            noteThemeSessionEnded(s.id)
            releaseIdleWaiters(s.id, reachedIdle: false)
            revokeToken(for: s.id)
            sessionLaunchFiles.remove(sessionID: s.id)
            forgetPending(for: s.id)
            dropClaims(session: s.id)
            releaseAwaitingEcho(for: s.id)
            if case .exited(_, let tail) = event, launchedAtForkPoint.remove(s.id) != nil, s.forkPoint != nil,
               Self.rejectsForkPoint(tail) {
                track { [weak self] in await self?.retryWithoutForkPoint(s) }
            }
            live.removeValue(forKey: s.id)
            if draining.contains(s.id) { exitedWhileDraining.insert(s.id) }
            resumeToolResultWaiters()
        }
        if case .message(.controlRequest(let req)) = event, case .other(let subtype, let body) = req.kind, s.backend.isACP,
           handleACPRequest(subtype: subtype, body: body, session: s) { return }
        // Control requests Alloy does not handle get an error answer, so the CLI never waits for one.
        if case .message(.controlRequest(let req)) = event, case .other = req.kind, let t = live[s.id]?.transport {
            let reply = OutboundMessage.controlError(requestID: req.requestID, message: "Unsupported by Alloy")
            Task { @MainActor [weak self] in await self?.deliver(reply, via: t, to: s) }
        }
        if persistedState(s) != persisted { persistSessions() }
        if case .message(.toolResult(let r)) = event {
            // The tool finished (or failed): its proposal is over even if the PostToolUse hook never arrived.
            overlapIndex.resolve(toolUseID: r.toolUseID)
            if r.isError { dropWarnings(ofFailedTool: r.toolUseID) }
            // A result for a session on another host that the ledger already holds an edit for (a replay racing the store reload after
            // "Reopen here": the other Mac recorded it) is not recorded again: its stale `originalFile` would record a spurious outside
            // revert and a duplicate. The chat still shows the tool's outcome and the edits the ledger has.
            if host.id != .local, ledger.hasEdit(ofToolUse: r.toolUseID, for: r.result) {
                let have = Set(s.transcript.blocks.compactMap { b -> [UUID]? in if case .tool(let t) = b, t.toolUseID == r.toolUseID { t.editIDs } else { nil } }.flatMap { $0 })
                let known = ledger.edits(ofToolUse: r.toolUseID)
                let missing = known.filter { !have.contains($0.id) }
                if !missing.isEmpty { s.transcript.attach(editIDs: missing.map(\.id), toToolUseID: r.toolUseID) }
                for ref in missing where editDiffs[ref.id] == nil { editDiffs[ref.id] = DiffSlice.visible(diffLines(path: ref.path), editIDs: [ref.id]) }
                resumeToolResultWaiters()
                return
            }
            let fileCount = ledger.files.count
            let recs = ledger.record(r.result, author: .session(s.id), toolUseID: r.toolUseID, date: now())
            if !recs.isEmpty {
                // Only this session's own edits belong to its tool block; an `.outside` record made by drift
                // detection (the user's own change) stays in the ledger but not in the chat.
                let mine = recs.filter { $0.author == .session(s.id) }
                let path = recs[0].path
                reindex(path)
                noteFileChanged(path)
                syncOpenBuffer(path, by: s)
                if let newest = mine.last { followEdit(newest, by: s) }
                if !mine.isEmpty {
                    s.transcript.attach(editIDs: mine.map(\.id), toToolUseID: r.toolUseID)
                    let lines = diffLines(path: path)
                    for rec in mine { editDiffs[rec.id] = DiffSlice.visible(lines, editIDs: [rec.id]) }
                }
            }
            if !recs.isEmpty || ledger.files.count != fileCount { persistLedger() }
            if !recs.isEmpty, !overlapTold.isEmpty { persistOverlapTold() }
            resumeToolResultWaiters()
        }
    }

    public func send(_ text: String, to id: Session.ID) async {
        await send(OutgoingMessage(text: text, images: [], priority: nil), to: id)
    }

    public func send(_ message: OutgoingMessage, to id: Session.ID) async {
        await send(message, to: id, routeSlash: true)
    }

    /// `routeSlash: false` sends the text verbatim, skipping slash-command routing (a theme's first message is the
    /// user's description, which may itself start with `/`).
    func send(_ message: OutgoingMessage, to id: Session.ID, routeSlash: Bool) async {
        guard let s = session(id) else { return }
        if isShuttingDown {
            s.transcript.appendNotice(kind: .error, text: "Message not sent: Alloy is quitting")
            return
        }
        switch routeSlash && message.images.isEmpty && message.origin == nil ? SlashCommands.route(message.text) : .passThrough {
        case .passThrough: break
        case .setModel(let name): await setModel(name, for: id); return
        case .setMode(let mode): await setPermissionMode(mode, for: id); return
        case .setEffort(let level): await setEffort(level, for: id); return
        case .showModelPicker: s.requestModelPicker = true; return
        case .fork where s.backend.isACP:
            s.transcript.appendNotice(kind: .commandOutput, text: "/fork is not available for \(s.agentName).")
            return
        case .fork(let name): await fork(id, name: name); return
        case .theme(let description): await newThemeSession(description: description, backend: s.backend); return
        case .localHelp:
            s.transcript.appendNotice(kind: .commandOutput, text: SlashCommands.helpText(s.slashCommands))
            return
        }
        // A launch that failed is retried by the next message. `.starting` is set before the first suspension, so a
        // second send meanwhile queues behind this launch instead of starting another.
        if case .failedToLaunch = s.status {
            s.status = .starting
            await checkForkPoint(s)
            await launch(s, resume: s.hasTurn || s.forkSource != nil, forkFrom: s.forkSource, forkAt: s.forkPoint)
            if case .failedToLaunch = s.status {
                s.transcript.appendNotice(kind: .error, text: "Message not sent: \(s.backend.isACP ? s.agentName : "Claude") could not start")
                return
            }
        }
        // A process that is gone (and not coming back) takes no message: say so without building anything.
        guard s.status == .dormant || s.status == .starting || live[id] != nil else {
            noteSessionEnded(s)
            return
        }
        // The bubble appears at once; building the shared context (an off-main hop over the candidate files) must
        // not delay the echo of what the user typed. A queue priority only means something while a turn runs.
        let uuid = message.uuid ?? UUID()
        let busy = s.status == .working || s.status == .awaitingPermission
        // An ACP agent takes one prompt at a time: a message sent mid-turn waits (in the transport) and shows queued.
        let priority = busy ? (message.priority ?? (s.backend.isACP ? .later : nil)) : nil
        let waitsForProcess = s.status == .dormant || s.status == .starting || draining.contains(id)
        func showBubble() {
            if let origin = message.origin {
                s.transcript.appendSessionMessage(id: uuid, direction: origin.isSystem ? .system : .from, peer: AlreadyRead.oneLine(origin.senderName), peerID: origin.sender,
                                                  text: origin.body, queued: waitsForProcess ? nil : priority, wire: message.text)
            } else {
                s.transcript.appendUser(text: message.text, imageCount: message.images.count, id: uuid, queued: waitsForProcess ? nil : priority)
            }
        }
        showBubble()
        // The shared-knowledge block is built once, here, so queued and live sends agree. The bubble keeps the typed
        // text; the block only joins the wire content. Sends of one session pass this point in order.
        await acquireContext(id)
        // A message from another session is not the user's: it names no files to share.
        let context = message.origin == nil ? await sharedContext(for: s, message: message.text) : nil
        releaseContext(id)
        var contextText = context?.text
        // A queued ACP message gets the notices that gathered by the time it is sent (the transport asks then).
        if message.origin == nil, !(s.backend.isACP && busy), let overlap = takeACPOverlapContext(for: id) {
            contextText = [overlap, contextText].compactMap { $0 }.joined(separator: "\n\n")
        }
        if isShuttingDown {
            settleTold(context?.pending, sent: false)
            s.transcript.appendNotice(kind: .error, text: "Message not sent: Alloy is quitting")
            return
        }
        // The chat was rebuilt from the transcript while the context was built (an attach, a gap reload): the bubble went with the old one.
        if !s.transcript.contains(id: uuid) { showBubble() }
        // Context is computed now, at send time, even for a queued or dormant session; a message that never goes
        // out leaves `told` alone, so the next send tells again.
        if let context { sharedFiles[uuid] = context.files }
        if s.status == .dormant {
            // First message to a restored session: queue it and start the process (resuming when it has a conversation).
            queued[id, default: []].append((message, uuid, contextText, context?.pending))
            await wake(id)
            return
        }
        if draining.contains(id), live[id] != nil {
            queued[id, default: []].append((message, uuid, contextText, context?.pending))
            return
        }
        guard let t = live[id]?.transport else {
            if s.status == .starting {
                queued[id, default: []].append((message, uuid, contextText, context?.pending))
                return
            }
            // Exited while the context was built: the bubble is already shown, so say it did not go out.
            settleTold(context?.pending, sent: false)
            s.transcript.appendNotice(kind: .error, text: "Message not sent: session ended")
            noteSessionEnded(s)
            return
        }
        await deliverUser(.user(content: Self.content(message, context: contextText), uuid: uuid, priority: priority),
                          uuid: uuid, pending: context?.pending, via: t, to: s)
    }

    /// Sends a user message. What it tells the session becomes `told` when the CLI echoes the message's uuid (it
    /// reports a message when it takes it up), not when the transport takes the bytes: the CLI can still drop a queued
    /// message or exit first. Until then the claim stays in `inflightTold`, so quick follow-ups don't repeat it.
    private func deliverUser(_ m: OutboundMessage, uuid: UUID, pending: PendingTold?, via t: any SessionTransport, to s: Session) async {
        // Registered before the send: the echo can arrive while the send is still being awaited.
        if let pending { awaitingEcho[uuid] = pending }
        if !(await deliver(m, via: t, to: s)) {
            awaitingEcho.removeValue(forKey: uuid)
            settleTold(pending, sent: false)
        }
    }

    /// The CLI took up a message: what it told is now in the session's context.
    private func noteEcho(uuid: String?, session s: Session) {
        guard let uuid, let u = UUID(uuidString: uuid), let pending = awaitingEcho[u], pending.session == s.id else { return }
        awaitingEcho.removeValue(forKey: u)
        settleTold(pending, sent: true)
    }

    /// Messages that reached the transport but were never echoed (the process ended or was replaced) told nothing.
    private func releaseAwaitingEcho(for id: UUID) {
        for (uuid, pending) in awaitingEcho where pending.session == id {
            awaitingEcho.removeValue(forKey: uuid)
            settleTold(pending, sent: false)
        }
    }

    /// The shared-knowledge block (when there is one) as its own leading text part, then images, then the text.
    private static func content(_ m: OutgoingMessage, context: String?) -> [UserContent] {
        (context.map { [UserContent.text($0)] } ?? []) + m.images.map { .image(mediaType: $0.mediaType, base64: $0.base64) } + (m.text.isEmpty && !m.images.isEmpty ? [] : [.text(m.text)])
    }

    /// A blank name is ignored and the old one stays.
    public func rename(_ id: Session.ID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let s = session(id) else { return }
        s.name = allowedName(trimmed, for: id)
        if Self.isReserved(trimmed) { s.transcript.appendNotice(kind: .commandOutput, text: Self.reservedNotice(for: s.name)) }
        persistSessions()
    }

    static func reservedNotice(for chosen: String) -> String {
        "\"Alloy\" is reserved for Alloy's own messages; this session is named \"\(chosen)\""
    }

    /// `name`, or when it is the reserved one a free "Alloy session", "Alloy session 2", ... so `send_message` never
    /// meets two sessions of one name. `id` is the session being renamed, which does not clash with itself.
    func allowedName(_ name: String, for id: UUID?) -> String {
        guard Self.isReserved(name) else { return name }
        let taken = Set(sessions.filter { $0.id != id }.map { AlreadyRead.oneLine($0.name.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased() })
        var candidate = Self.unreserved(name), n = 1
        while taken.contains(candidate.lowercased()) { n += 1; candidate = "\(Messages.reservedName) session \(n)" }
        return candidate
    }

    // MARK: Control

    /// Drops everything still waiting on a session's process: control answers, open prompts and announced changes.
    private func forgetPending(for id: UUID) {
        pendingControls = pendingControls.filter { $0.value.session != id }
        promptInputs = promptInputs.filter { $0.value.session != id }
        overlapIndex.dropProposals(session: id)
    }

    private func sendControl(_ subtype: ControlSubtype, kind: PendingControlKind, via t: any SessionTransport, to s: Session) async {
        let rid = UUID().uuidString.lowercased()
        pendingControls[rid] = (s.id, kind)
        await deliver(.control(requestID: rid, subtype), via: t, to: s)
    }

    private func route(_ result: ControlResult, to kind: PendingControlKind, session s: Session) {
        switch (kind, result) {
        case (.initialize, .success(let body)):
            s.setCommands(InboundDecoder.commands(body["commands"]))
            // The CLI's reported mode is the truth, shown before the first turn's `system/init`.
            if let mode = body["current_permission_mode"]?.stringValue { s.permissionMode = mode }
        case (.initialize, .error(let message, _)):
            report("Could not load Claude's command list: \(message.isEmpty ? "initialize failed" : message)")
        case (.setModel(let requested), .success(let body)):
            let model = body["model"]?.stringValue ?? requested
            s.model = model
            s.transcript.appendNotice(kind: .modelChanged, text: "Model: \(model)")
        case (.setEffort(let level), .success):
            s.effort = level
            s.transcript.appendNotice(kind: .commandOutput, text: "Effort: \(level ?? "default")")
        case (.setMode, .success):
            // The `status` message that follows carries the new mode and the notice.
            break
        case (.setModel, .error(let message, _)), (.setMode, .error(let message, _)), (.setEffort, .error(let message, _)):
            s.transcript.appendNotice(kind: .error, text: message.isEmpty ? "Request failed" : message)
        }
        persistSessions()
    }

    private func persistedState(_ s: Session) -> [String?] {
        [s.hasConversation ? "1" : "0", s.hasTurn ? "1" : "0", s.cliSessionID, s.forkSource, s.forkPoint, s.model, s.effort, s.permissionMode,
         s.slashCommands.map { "\($0.name):\($0.description)" }.joined(separator: "\n"), s.acpSessionID]
    }

    /// Waits until the session's earlier sends have passed the point where they are built and handed on, so a control
    /// typed after a message reaches the CLI after it.
    private func afterEarlierSends(_ id: UUID) async {
        await acquireContext(id)
        releaseContext(id)
    }

    public func setModel(_ model: String, for id: Session.ID) async {
        await afterEarlierSends(id)
        guard !isShuttingDown, let s = session(id) else { return }
        guard let t = live[id]?.transport else { await deferControl(.model(model), for: s); return }
        await sendControl(.setModel(model), kind: .setModel(model), via: t, to: s)
    }

    /// Sets the CLI's effort level. A live session is told and keeps the level once the CLI accepts it; any other
    /// session just stores it for its next launch (`--effort`), and a launch already under way is redone with it.
    public func setEffort(_ level: String?, for id: Session.ID) async {
        await afterEarlierSends(id)
        guard !isShuttingDown, let s = session(id) else { return }
        guard let t = live[id]?.transport else {
            s.effort = level
            persistSessions()
            if s.status == .starting { relaunchWhenIdle(id) }
            return
        }
        await sendControl(.setEffort(level), kind: .setEffort(level), via: t, to: s)
    }

    public func setPermissionMode(_ mode: PermissionMode, for id: Session.ID) async {
        await afterEarlierSends(id)
        guard !isShuttingDown, let s = session(id) else { return }
        guard let t = live[id]?.transport else { await deferControl(.mode(mode), for: s); return }
        await sendControl(.setPermissionMode(mode.rawValue), kind: .setMode(mode.rawValue), via: t, to: s)
    }

    /// Selects an ACP agent's mode by its own id (agents name modes differently from Claude's permission modes).
    public func setAgentMode(_ mode: String, for id: Session.ID) async {
        await afterEarlierSends(id)
        guard !isShuttingDown, let s = session(id), let t = live[id]?.transport else { return }
        await sendControl(.setPermissionMode(mode), kind: .setMode(mode), via: t, to: s)
    }

    public func answerQuestion(session id: Session.ID, requestID: String, answers: [String: String]) async {
        guard !isShuttingDown, let s = session(id), let t = live[id]?.transport,
              let input = promptInputs[requestID]?.input, pendingPrompt(s, requestID: requestID, plan: false) else { return }
        promptInputs.removeValue(forKey: requestID)
        var updated = input.objectValue ?? [:]
        updated["answers"] = .object(answers.mapValues { .string($0) })
        s.transcript.resolveQuestion(requestID: requestID, answers: answers)
        if s.status == .awaitingPermission, !s.hasPendingPermission { s.status = .working }
        await deliver(.allow(requestID: requestID, updatedInput: .object(updated), updatedPermissions: nil), via: t, to: s)
    }

    public func answerPlan(session id: Session.ID, requestID: String, approve: Bool, modeAfter: PermissionMode,
                           feedback: String?) async {
        guard !isShuttingDown, let s = session(id), let t = live[id]?.transport,
              let input = promptInputs[requestID]?.input, pendingPrompt(s, requestID: requestID, plan: true) else { return }
        promptInputs.removeValue(forKey: requestID)
        let trimmed = feedback?.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = trimmed?.isEmpty == false ? trimmed : nil
        s.transcript.resolvePlan(requestID: requestID, approved: approve, feedback: note)
        if s.status == .awaitingPermission, !s.hasPendingPermission { s.status = .working }
        if approve {
            let mode = JSONValue.object(["type": .string("setMode"), "mode": .string(modeAfter.rawValue),
                                         "destination": .string("session")])
            await deliver(.allow(requestID: requestID, updatedInput: input, updatedPermissions: [mode]), via: t, to: s)
        } else {
            let message = note.map { "Revise: \($0)" } ?? "Revise the plan."
            await deliver(.deny(requestID: requestID, message: message), via: t, to: s)
        }
    }

    private func pendingPrompt(_ s: Session, requestID: String, plan: Bool) -> Bool {
        s.transcript.blocks.contains {
            switch $0 {
            case .question(let q): !plan && q.requestID == requestID && q.state == .pending
            case .plan(let p): plan && p.requestID == requestID && p.state == .pending
            default: false
            }
        }
    }

    /// Starts a dormant (restored) session's process now: `--resume` when it has a conversation, fresh otherwise.
    public func wake(_ id: Session.ID) async {
        guard !isShuttingDown, let s = session(id), s.status == .dormant else { return }
        if let source = s.forkSource {
            // An unsent fork resumes its source; if that conversation is gone the CLI would only fail obscurely.
            let url = await transcriptURL(source)
            // host-local: guarded by host.id == .local (a project on another host takes the host branch)
            let exists = host.id == .local ? await Task.detached { FileManager.default.fileExists(atPath: url.path) }.value
                                           : await host.fs.kind(url) != .missing
            guard s.status == .dormant else { return }
            if !exists {
                failLaunch(s, "Fork source no longer exists")
                return
            }
        }
        s.status = .starting
        await checkForkPoint(s)
        await launch(s, resume: s.hasTurn || s.forkSource != nil, forkFrom: s.forkSource, forkAt: s.forkPoint)
    }

    public func answerPermission(session id: Session.ID, requestID: String, allow: Bool) async {
        // A protected-path write the agent asked for through `fs/write_text_file`: the file service waits on it, not the agent.
        if let waiting = acpFsApprovals[requestID], waiting.session == id, let s = session(id) {
            acpFsApprovals.removeValue(forKey: requestID)
            s.transcript.resolvePermission(requestID: requestID, allowed: allow)
            if s.status == .awaitingPermission, !s.hasPendingPermission { s.status = .working }
            waiting.continuation.resume(returning: allow)
            return
        }
        guard let s = session(id), let t = live[id]?.transport else { return }
        let pending = s.transcript.blocks.compactMap { b -> JSONValue? in
            if case .permission(let p) = b, p.requestID == requestID, p.state == .pending { return p.input } else { return nil }
        }.last
        guard let input = pending else { return }
        let toolUseID = s.transcript.blocks.compactMap { b -> String? in
            if case .permission(let p) = b, p.requestID == requestID { return p.toolUseID } else { return nil }
        }.last
        permissionAnswered(toolUseID: toolUseID, allow: allow, session: id)
        s.transcript.resolvePermission(requestID: requestID, allowed: allow)
        if s.status == .awaitingPermission, !s.hasPendingPermission { s.status = .working }
        await deliver(allow ? .allow(requestID: requestID, updatedInput: input)
                            : .deny(requestID: requestID, message: "Denied in Alloy"), via: t, to: s)
    }

    public func interrupt(_ id: Session.ID) async {
        cancelACPFsApprovals(session: id)
        guard let s = session(id), let t = live[id]?.transport else { return }
        // Stop means stop: what waited behind the turn must not start when it ends. The messages leave the chat and
        // go back to the composer, so nothing the user typed is lost.
        s.transcript.noteStopRequested()
        let recalled = s.transcript.recallQueued()
        if s.backend.isACP {
            // The transport drops what waited behind the turn.
            releaseAwaitingEcho(for: id)
        } else {
            // Claude's queue lives in the CLI: take each message back out of it before the interrupt reaches it.
            for message in recalled {
                if let pending = awaitingEcho.removeValue(forKey: message.id) { settleTold(pending, sent: false) }
                await deliver(.control(requestID: UUID().uuidString.lowercased(), .cancelAsyncMessage(message.id)), via: t, to: s)
            }
        }
        s.recalledMessages.append(contentsOf: recalled.map(\.text).filter { !$0.isEmpty })
        await deliver(.control(requestID: UUID().uuidString.lowercased(), .interrupt), via: t, to: s)
    }

    /// Returns false when the host did not take the stop (the agent still runs there), true otherwise.
    @discardableResult
    public func stop(_ id: Session.ID) async -> Bool {
        userStoppedSessions.insert(id)
        // A session on another host is stopped there FIRST, with nothing of it torn down: a stop the host did not take leaves the agent
        // running, so the session stays exactly as it was (scopes, replay filter, prompts, claims, queued echoes) and the chat says so
        // (a later send then goes to the same transport, never a second one on the same stream). Its events still flow meanwhile.
        var terminated = false
        if host.id != .local, let entry = live[id], let remote = entry.transport as? any DetachingTransport {
            await remote.terminate()
            terminated = true
            if let failure = await remote.terminationFailure() {
                userStoppedSessions.remove(id)
                if let s = session(id) {
                    _ = s.transcript.appendNotice(kind: .error, text: "Could not stop this session on the server: \(failure) It is still running; stop it again to retry.")
                }
                return false
            }
        }
        cancelACPFsApprovals(session: id)
        exitedWhileDraining.remove(id)
        deferredControls.removeValue(forKey: id)
        pendingRelaunch.remove(id)
        turnPending.remove(id)
        releaseIdleWaiters(id, reachedIdle: false)
        forgetPending(for: id)
        dropClaims(session: id)
        releaseAwaitingEcho(for: id)
        revokeToken(for: id)
        guard let entry = live.removeValue(forKey: id) else {
            if let s = session(id), s.status == .starting { stoppedDuringLaunch.insert(id); markStopped(s) }
            return true
        }
        entry.task.cancel()
        shellWindows.removeValue(forKey: id)
        noteThemeSessionEnded(id)
        if !terminated { await entry.transport.terminate() }
        sessionLaunchFiles.remove(sessionID: id)
        if let s = session(id) {
            noteRunEnded(s)
            s.transcript.finalizeStreaming()
            s.transcript.interruptRunningTools()
            s.transcript.cancelPendingPermissions()
            s.transcript.abandonQueued()
            if case .exited = s.status { return true }
            s.status = .exited(status: 0, message: "Stopped")
        }
        return true
    }

    /// For window close and quit: stops every session. Live processes get `stopAndWait` (SIGINT, SIGTERM,
    /// SIGKILL, bounded at about 3 s) concurrently, and this returns only once they have exited.
    public func stopAll() async {
        isShuttingDown = true
        if servedFlush != nil {
            flushServedNotes()
            #if canImport(SQLite3)
            pool?.flush()
            #endif
        }
        for id in Set(acpFsApprovals.values.map(\.session)) { cancelACPFsApprovals(session: id) }
        search.shutdown()
        await flushUIState()
        warningSleeper?.cancel(); warningSleeper = nil; warningSleeperExpiry = nil
        for id in Array(idleWaiters.keys) { releaseIdleWaiters(id, reachedIdle: false) }
        stopWatching()
        await serverStart?.value
        mcpTokens.removeAll()
        #if canImport(Network)
        if let server = localServer { await server.stop() }
        localServer = nil
        #endif
        let entries = live
        live.removeAll()
        for entry in entries.values { entry.task.cancel() }
        // A session still launching stops itself as soon as its process starts.
        // On another host that is a quit, not a stop: nothing marks the session stopped-by-the-user, so its launch only lets go.
        let detaching = host.id != .local
        for s in sessions where entries[s.id] == nil && s.status == .starting {
            if !detaching { stoppedDuringLaunch.insert(s.id) }
            markStopped(s)
        }
        // A session on another host keeps running there: quitting or closing the window detaches from it.
        await withTaskGroup(of: Void.self) { group in
            for entry in entries.values {
                let transport = entry.transport
                group.addTask {
                    if detaching, let detachable = transport as? any DetachingTransport { await detachable.detach() } else { await transport.stopAndWait(timeout: .seconds(3)) }
                }
            }
        }
        // Launches in flight see `isShuttingDown` and stop their own transport; wait for them, then sweep up
        // anything that still became live.
        if launchesInFlight > 0 {
            await withCheckedContinuation { launchWaiters.append($0) }
        }
        let late = live
        live.removeAll()
        for entry in late.values { entry.task.cancel() }
        await withTaskGroup(of: Void.self) { group in
            for entry in late.values {
                let transport = entry.transport
                group.addTask {
                    if detaching, let detachable = transport as? any DetachingTransport { await detachable.detach() } else { await transport.stopAndWait(timeout: .seconds(3)) }
                }
            }
        }
        for id in Array(entries.keys) + Array(late.keys) {
            sessionLaunchFiles.remove(sessionID: id)
            noteThemeSessionEnded(id)
            forgetPending(for: id)
            releaseAwaitingEcho(for: id)
            guard let s = session(id) else { continue }
            s.transcript.finalizeStreaming()
            s.transcript.interruptRunningTools()
            s.transcript.cancelPendingPermissions()
            s.transcript.abandonQueued()
            if case .exited = s.status { continue }
            s.status = .exited(status: 0, message: "Stopped")
        }
        let hooks = onStopHooks
        onStopHooks = []
        await withTaskGroup(of: Void.self) { group in
            for hook in hooks { group.addTask { await hook() } }
        }
    }

    /// Whether the transport took the message.
    @discardableResult
    func deliver(_ m: OutboundMessage, via t: any SessionTransport, to s: Session) async -> Bool {
        // Marked before the send: the CLI may begin the turn while the send is still being awaited.
        var isUser = false
        if case .user = m { isUser = true; turnPending.insert(s.id) }
        do { try await t.send(m) } catch {
            if isUser { turnPending.remove(s.id) }
            s.transcript.appendNotice(kind: .error, text: "Could not send to Claude: \(error.localizedDescription)")
            return false
        }
        return true
    }

    /// Empties a session's queue of undelivered messages, releasing what they were going to tell. True if any waited.
    @discardableResult
    func discardQueue(for id: UUID) -> Bool {
        guard let dropped = queued.removeValue(forKey: id) else { return false }
        for m in dropped { settleTold(m.pending, sent: false) }
        return true
    }

    func session(_ id: Session.ID) -> Session? { sessions.first { $0.id == id } }

    // MARK: Documents and tabs

    public func document(_ path: String) -> EditorDocument? { documents[path] }

    /// Opens `path` in a tab and activates it; an open tab is reused. The file is read off the main actor and
    /// the buffer is built here. `revealLine` (1-based) selects that line; `mode` sets the document's diff mode.
    public func open(_ path: String, revealLine: Int? = nil, mode: DiffMode? = nil, in pane: PaneID? = nil) async {
        let pane = pane ?? defaultPane
        addTab(path, in: pane)
        setActive(path, in: pane)
        if closing.contains(CloseKey(pane: pane, path: path)) { reopened.insert(CloseKey(pane: pane, path: path)) }
        if documents[path] == nil, tabMessages[path] == nil, opening.insert(path).inserted {
            let root = projectRoot.standardized(for: host).path
            let url = projectRoot.appendingHostPath(path).standardized(for: host)
            if !url.path.hasPrefix(root + "/") {
                tabMessages[path] = "This file is outside the project."
            } else {
                let result = await host.fs.readForEditing(url, limit: Self.previewLimit)
                if holds(path) {
                    install(result, path: path, url: url)
                    await reconcileOnOpen(path, result)
                }
            }
            opening.remove(path)
            for waiter in openWaiters.removeValue(forKey: path) ?? [] { waiter.resume() }
        } else if opening.contains(path) {
            // The same file is being read by an earlier call: continue once its document is installed.
            await withCheckedContinuation { openWaiters[path, default: []].append($0) }
        }
        if let doc = documents[path] {
            if let mode { setPresentation(Presentation(mode), of: path, in: pane) }
            if let line = revealLine {
                let snap = doc.buffer.snapshot()
                // The empty row after a final newline is not a line of the file.
                let last = snap.lineCount > 1 && snap.lineRange(snap.lineCount - 1).isEmpty ? snap.lineCount - 2 : snap.lineCount - 1
                let row = max(0, min(line - 1, last))
                if Presentation.offersTable(language: doc.language), presentation(of: path, in: pane) == .table {
                    // The table maps the line's offset to its row once its index exists.
                    tableReveal[path] = TableReveal(pane: pane, offset: snap.lineRange(row).lowerBound)
                } else {
                    selectionState(for: path, in: pane)?.select(snap.lineRange(row), reveal: true)
                }
            }
        }
    }

    /// Opens `path` like ``open(_:revealLine:mode:)`` and selects the UTF-8 byte range `range` computes from the loaded
    /// document's snapshot (clamped to the text, once the document is installed; an open of the same path already in
    /// flight is waited for). The range is not snapped to character boundaries. Nothing is selected when the file has no
    /// document.
    public func open(_ path: String, selecting range: (CodeSnapshot) -> Range<Int>, in pane: PaneID? = nil) async {
        let pane = pane ?? defaultPane
        await open(path, in: pane)
        guard activeTab(in: pane) == path, let doc = documents[path] else { return }
        let snap = doc.buffer.snapshot()
        let wanted = range(snap)
        let lower = min(max(wanted.lowerBound, 0), snap.utf8Count), upper = min(max(wanted.upperBound, lower), snap.utf8Count)
        selectionState(for: path, in: pane)?.select(lower..<upper, reveal: true)
    }

    func install(_ result: EditorFileRead, path: String, url: URL) {
        switch result {
        case .unreadable:
            tabMessages[path] = "Can't read \(path)."
            // A remote file may be unreadable only because the link is down: the reconnect reads it again.
            if host.id != .local { remoteState.unreadable.insert(path) }
        case .binary: tabMessages[path] = "Binary file"
        case .text(let bytes, let stamp, let truncated):
            let buffer = CodeBuffer(utf8: bytes)
            let state: DocState
            if truncated { state = .readOnly(reason: "File is larger than 16 MB") }
            else if buffer.hadInvalidUTF8 { state = .readOnly(reason: "File is not valid UTF-8") }
            else { state = .editable }
            if state != .editable { buffer.isReadOnly = true }
            let ext = (path as NSString).pathExtension.lowercased()
            let doc = EditorDocument(path: path, buffer: buffer, language: ext.isEmpty ? nil : ext,
                                     state: state, diskStamp: stamp)
            documents[path] = doc
            latestFold.removeValue(forKey: path)
            ensureSelectionStates(forInstalled: path)
            if state == .editable { autosave.watch(doc) { [weak self] d in self?.documents[d.path] === d } }
            if let reason = remoteReadOnlyReason { holdForRemote(doc, reason: reason) }
            onDocumentEvent?(.opened(path: path, version: Int(buffer.version)))
        }
    }

    /// Closes the tab, saving first when the buffer is dirty. The close is abandoned (tab kept) when the save
    /// fails, when the user typed during the write, or when the file was opened again meanwhile.
    public func close(_ path: String, in pane: PaneID? = nil) async {
        let pane = pane ?? defaultPane
        let key = CloseKey(pane: pane, path: path)
        guard tabs(in: pane).contains(path), closing.insert(key).inserted else { return }
        reopened.remove(key)
        defer { closing.remove(key); reopened.remove(key) }
        // An Untitled tab has no file to save to: closing it drops its text (the UI asks first, see UntitledPrompt).
        if untitledNumbers[path] != nil { dropUntitled(path, from: pane); return }
        if let doc = documents[path], doc.isDirty {
            do { try await save(path, format: true) } catch { return }
            if doc.isDirty || reopened.contains(key) { return }
        }
        guard tabs(in: pane).contains(path) else { return }
        removeTab(path, from: pane)
        releaseDocumentIfUnheld(path)
    }

    /// The document, its watch and its sync generation go only with the last holder.
    func releaseDocumentIfUnheld(_ path: String) {
        guard !holds(path) else { return }
        documents.removeValue(forKey: path)
        latestFold.removeValue(forKey: path)
        autosave.unwatch(path)
        tabMessages.removeValue(forKey: path)
        syncGeneration.removeValue(forKey: path)
        onDocumentEvent?(.closed(path: path))
    }

    /// Moves a tab as a drag does: `tabs.insert(tabs.remove(at: from), at: to)`. Out-of-range indexes do nothing.
    public func moveTab(from: Int, to: Int) {
        guard from != to, tabs.indices.contains(from), tabs.indices.contains(to) else { return }
        tabs.insert(tabs.remove(at: from), at: to)
    }

    /// Activates the next (`+1`) or previous (`-1`) tab, wrapping.
    public func cycleTab(_ step: Int) {
        if mode == .code { return cycleTab(step, in: defaultPane) }
        guard !tabs.isEmpty else { return }
        let current = activeTab.flatMap { tabs.firstIndex(of: $0) } ?? (step > 0 ? -1 : 0)
        activeTab = tabs[((current + step) % tabs.count + tabs.count) % tabs.count]
    }

    /// Activates the `number`th tab (1-based); no such tab does nothing.
    public func selectTab(number: Int) {
        if mode == .code { return selectTab(number: number, in: defaultPane) }
        guard tabs.indices.contains(number - 1) else { return }
        activeTab = tabs[number - 1]
    }

    // MARK: Saving

    /// Called when focus leaves the code view showing `path` (Task 6 wires it): saves the file.
    public func focusLeft(_ path: String) async { try? await save(path, format: true) }

    /// Saves every dirty open document.
    public func saveAll() async { await saveAll(skipping: []) }

    /// Saves every dirty open document except those in `skipping` (a closing window whose user discarded them).
    public func saveAll(skipping: Set<String>) async {
        for path in Array(documents.keys) where untitledNumbers[path] == nil && !skipping.contains(path) { try? await save(path) }
    }

    /// Writes the buffer to disk and records the change as the user's. The write is atomic and keeps the file's
    /// POSIX permissions. If the file changed on disk since Alloy last saw it and the ledger does not know that
    /// text, it is recorded as an `.outside` edit first. A failed write is reported and thrown. Saves of one
    /// file are serialised, and a save of a clean document does nothing.
    ///
    /// `format` is true only for deliberate saves (⌘S, focus leaving the editor, closing a tab): the injected
    /// `formatBeforeSave` hook then runs once, after the clean/editable check and before the write, and the buffer it
    /// leaves is what gets written. Autosave, tab switches and `saveAll` pass false and never format.
    public func save(_ path: String, format: Bool = false, group: UUID? = nil) async throws {
        // An Untitled buffer is never written: it has no file until the user picks one (saveUntitled).
        guard untitledNumbers[path] == nil else { return }
        // A remote window that is offline or taken over keeps the edit in memory and writes nothing.
        if let reason = remoteReadOnlyReason, documents[path]?.isDirty == true { throw RemoteReadOnly(reason: reason) }
        while let running = saving[path] { _ = try? await running.value }
        guard let doc = documents[path], doc.state == .editable, doc.isDirty else { return }
        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else { return }
            // Cleared by the task itself, so a waiter that wakes sees the save as finished at once.
            defer { saving.removeValue(forKey: path) }
            autosave.cancel(path)
            if format, let hook = formatBeforeSave { await hook(doc) }
            try await performSave(doc, group: group)
        }
        saving[path] = task
        try await task.value
    }

    /// ⌘S: saves the pane's active tab (the focused pane's by default) with formatting.
    public func saveActive(in pane: PaneID? = nil) async {
        let pane = pane ?? defaultPane
        guard let path = activeTab(in: pane) else { return }
        try? await save(path, format: true)
    }

    private func performSave(_ doc: EditorDocument, group: UUID? = nil) async throws {
        if host.id == .local { ensureLoaded() } else { await prepareStore() }
        let path = doc.path
        autosave.cancel(path)
        let url = projectRoot.appendingHostPath(path).standardized(for: host)
        var expected = doc.diskStamp
        defer { saveEpoch[path, default: 0] += 1; noteFoldsSaved(path: path) }
        // Each pass writes the buffer only if the file is still as Alloy last saw it. If something else wrote it
        // meanwhile (a session edit, another program), that text is merged into the buffer first and the pass
        // repeats, so neither the user's typing nor the other change is overwritten.
        for _ in 0..<4 {
            let snap = doc.buffer.snapshot()
            await closeGate?(path)
            let file = ledger.files[path], expectedStamp = expected, host = self.host, epoch = remoteEpoch
            let outcome: WriteOutcome
            do {
                outcome = try await Task.detached { try await Self.write(snap, to: url, expected: expectedStamp, ledger: file, host: host) }.value
            } catch {
                if Self.isHostFailure(error) {
                    // The link dropped or another Mac took the project: the edit stays in the buffer, dirty, and is
                    // saved again (through the stamp check) by the reconnect's flush. No timer retries it meanwhile.
                    noteHostFailure(error, epoch: epoch)
                    // `schedule` holds the path while paused (read-only now: the reconnect's flush saves it); a failure the
                    // connection had already moved past leaves the window online: one ordinary retry.
                    autosave.schedule(path)
                } else {
                    report("Can't save \(path): \(error.localizedDescription)")
                }
                throw error
            }
            switch outcome {
            case .changed(let text, let stamp, let known):
                var who: Session?
                if known {
                    // A text the ledger already holds is the last session edit's: name that session in any conflict notice.
                    if case .session(let id)? = ledger.files[path]?.edits.last?.author { who = session(id) }
                } else {
                    let author = saveChangeAuthor(path, stamp.modified)
                    await appendToLedger(path, saved: doc.savedSnapshot, edits: [(author, text)])
                    who = sessionFor(author)
                }
                guard await mergeDisk(Array(text.utf8), into: doc, who: who) else { return }
                expected = stamp
            case .wrote(let text, let stamp):
                writeCount += 1
                // A session edit reached the ledger while the write ran, so the write replaced it on disk. Merge the
                // ledger's text into the buffer and write again, so ledger, buffer and disk end up agreeing.
                if ledger.files[path]?.version != file?.version, let moved = ledger.files[path] {
                    let movedText = await Task.detached { moved.text.text }.value
                    guard await mergeDisk(Array(movedText.utf8), into: doc, who: nil) else { return }
                    expected = stamp
                    continue
                }
                await appendToLedger(path, saved: doc.savedSnapshot, edits: [(.user, text)],
                                     group: pendingGroup.removeValue(forKey: path) ?? group)
                doc.markSaved(snapshot: snap, stamp: stamp)
                onSaved?(path)
                onDocumentEvent?(.saved(path: path, version: Int(doc.buffer.version)))
                search.noteChanged(path)
                return
            }
        }
        let message = "\(path) kept changing while it was saved."
        report(message)
        throw NSError(domain: "Alloy", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private enum WriteOutcome: Sendable {
        case wrote(text: String, stamp: FileStamp)
        /// The file's stamp is not the expected one; nothing was written. `known` says the ledger holds that text.
        case changed(text: String, stamp: FileStamp, known: Bool)
    }

    /// Off-main half of a save: replaces the file atomically (temp file, original mode, `rename(2)`) through the host
    /// unless its stamp moved since `expected`; the host checks before writing and right before the rename. A file that
    /// vanished is written anew. The stamp is taken after the write.
    nonisolated private static func write(_ snap: CodeSnapshot, to url: URL, expected: FileStamp,
                                          ledger: FileLedger?, host: any ProjectHost) async throws -> WriteOutcome {
        let bytes = snap.utf8(in: 0..<snap.utf8Count)
        switch try await host.fs.replaceAtomically(Data(bytes), at: url, unlessMovedFrom: expected) {
        case .wrote(let stamp):
            return .wrote(text: String(decoding: bytes, as: UTF8.self), stamp: stamp)
        case .moved(let current):
            let data: Data
            do { data = try await host.fs.read(url, limit: nil) } catch {
                // A host that cannot be reached says nothing about the file: never merge it in as an empty one.
                if isHostFailure(error) { throw error }
                data = Data()
            }
            let text = String(decoding: data, as: UTF8.self)
            return .changed(text: text, stamp: current, known: ledger.map { TextDiff.same($0.text.text, text) } ?? false)
        }
    }

    nonisolated private static func replaceAtomically<T>(_ data: Data, at target: URL, abortIf: () -> T?) throws -> T? {
        try LocalFileSystem.replaceAtomicallySync(data, at: target, abortIf: abortIf)
    }

    /// The default `locate` for `host`. A local host runs today's lookup, error included; any other asks the host.
    nonisolated static func hostLocate(_ host: any ProjectHost) -> @Sendable (String?) async throws -> URL {
        if host.id == .local {
            return { override in
                try ClaudeLocator.locate(override: override, loginShellLookup: ClaudeLocator.loginShellLookup,
                                         // host-local: guarded by host.id == .local (a project on another host takes the host branch)
                                         isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
                                         // host-local: guarded by host.id == .local (a project on another host takes the host branch)
                                         home: NSHomeDirectory())
            }
        }
        return { override in
            guard let url = await host.processes.locate("claude", override: override, extraDirectories: []) else {
                throw ClaudeNotFound(tried: [override].compactMap { $0 })
            }
            return url
        }
    }

    /// The default `writeFile` for `host`: replace atomically, keeping the mode, unless the file's stamp is no longer
    /// `expected`; true means it was not written. A local host checks before writing and right before the rename, as
    /// the save path always did; any other asks the host to do both on its own disk.
    nonisolated static func hostWriteFile(_ host: any ProjectHost) -> @Sendable (Data, URL, FileStamp?) async throws -> Bool {
        if host.id == .local {
            return { data, url, expected in
                // host-local: guarded by host.id == .local (a project on another host takes the host branch)
                if let expected, FileStamp.read(url.path) != expected { return true }
                return try Workspace.writeKeepingMode(data, to: url,
                                                      // host-local: guarded by host.id == .local (a project on another host takes the host branch)
                                                      abortIf: { expected.map { FileStamp.read(url.path) != $0 } ?? false })
            }
        }
        return { data, url, expected in
            if case .moved = try await host.fs.replaceAtomically(data, at: url, unlessMovedFrom: expected) { return true }
            return false
        }
    }

    /// The default `writeFile`: the mode-keeping atomic replace of a resolved path.
    public nonisolated static func writeKeepingMode(_ data: Data, to target: URL, abortIf: () -> Bool = { false }) throws -> Bool {
        let aborted: Bool? = try replaceAtomically(data, at: target, abortIf: { abortIf() ? true : nil })
        return aborted ?? false
    }

    #if DEBUG
    /// TEST ONLY: how many edits authored `.outside` were handed to the ledger (a test says none may be recorded for an agent's write).
    @ObservationIgnored var outsideEditsRecorded = 0
    #endif

    /// Records `edits` in the file's ledger (created with `saved` as its baseline), computing the diffs off the
    /// main actor. If the ledger moved meanwhile the edits are applied again on the current state.
    func appendToLedger(_ path: String, saved: CodeSnapshot?, baseline: String? = nil, edits: [(Author, String)],
                        group: UUID? = nil) async {
        if host.id != .local { await prepareStore() }
        #if DEBUG
        outsideEditsRecorded += edits.filter { $0.0 == .outside }.count
        #endif
        let existing = ledger.files[path], date = now()
        let updated = await Task.detached {
            Self.applying(edits, to: existing, path: path, saved: saved, baseline: baseline, date: date, group: group)
        }.value
        let current = ledger.files[path]
        ledger.files[path] = current?.version == existing?.version && (current == nil) == (existing == nil)
            ? updated : Self.applying(edits, to: current, path: path, saved: saved, baseline: baseline, date: date, group: group)
        reindex(path)
        noteFileChanged(path)
        persistLedger()
        if edits.contains(where: { $0.0 == .outside }) { rearmBaselineCheckIfRecent() }
    }

    nonisolated private static func applying(_ edits: [(Author, String)], to existing: FileLedger?, path: String,
                                             saved: CodeSnapshot?, baseline: String?, date: Date,
                                             group: UUID? = nil) -> FileLedger {
        var f = existing ?? FileLedger(path: path, baseline: baseline
            ?? saved.map { String(decoding: $0.utf8(in: 0..<$0.utf8Count), as: UTF8.self) } ?? "")
        for (author, text) in edits { f.applyFullText(author: author, newText: text, toolUseID: nil, date: date, group: group) }
        return f
    }

    /// Merges `bytes`, the file's new text, into `doc`'s unsaved buffer (`DirtyMerge`) and tells the user of any
    /// conflict. Returns false when the document changed under the merge.
    private func mergeDisk(_ bytes: [UInt8], into doc: EditorDocument, who: Session?) async -> Bool {
        let path = doc.path
        // One merge per document at a time; a merge of text the buffer already took in (a second path reached the
        // same disk change) does nothing, so its hunks are not reported as conflicts.
        if !mergeBusy.insert(path).inserted { await withCheckedContinuation { mergeQueue[path, default: []].append($0) } }
        defer {
            if let next = mergeQueue[path]?.first {
                mergeQueue[path]?.removeFirst(); next.resume()
            } else { mergeBusy.remove(path) }
        }
        if doc.lastMergedBytes == bytes { return true }
        let savedVersion = doc.savedVersion, old = doc.savedSnapshot
        let (oldBytes, hunks) = await Task.detached { () -> ([UInt8], [SessionHunk]) in
            let o = old.utf8(in: 0..<old.utf8Count)
            return (o, DirtyMerge.hunks(oldDisk: String(decoding: o, as: UTF8.self),
                                        newDisk: String(decoding: bytes, as: UTF8.self)))
        }.value
        guard documents[path] === doc, doc.savedVersion == savedVersion else { return false }
        let edits = doc.mergeUnreliable ? nil : doc.editsSinceSave()
        let outcome = DirtyMerge.merge(buffer: doc.buffer, savedVersion: savedVersion, hunks: hunks, oldDisk: oldBytes,
                                       userEdits: edits)
        let whose = who.map { "\($0.name)'s edit" } ?? "another change to the file"
        for lines in outcome.conflicts {
            let text = "Your unsaved edit in \(path) overlaps \(whose) at lines \(lines.lowerBound)\u{2013}\(lines.upperBound); your text was kept."
            who?.transcript.appendNotice(kind: .warning, text: text)
            notify(path: path, kind: .warning, text: text)
        }
        doc.lastMergedBytes = bytes
        return true
    }
    static let noticeLimit = 100

    // MARK: Session edits to open files

    /// After a session's tool result the file on disk is new: refresh a clean open document from disk, off the
    /// main actor. A dirty buffer gets the session's change merged in (`DirtyMerge`) and is saved at once. The
    /// read waits for any save of the file in flight and is repeated if one finished meanwhile.
    func syncOpenBuffer(_ path: String, by session: Session?) {
        // While a remote host cannot be used the read would fail; the reconnect compares every open file's stamp.
        guard documents[path] != nil, !remoteState.suspended else { return }
        let url = projectRoot.appendingHostPath(path).standardized(for: host)
        syncCounter += 1
        let generation = syncCounter
        syncGeneration[path] = generation
        track { [weak self] in
            await self?.refresh(path, url: url, generation: generation, session: session)
        }
    }

    func readSettled(_ path: String, _ url: URL) async -> EditorFileRead {
        while true {
            while let running = saving[path] { _ = try? await running.value }
            let epoch = saveEpoch[path, default: 0]
            let result = await host.fs.readForEditing(url, limit: Self.previewLimit)
            if saving[path] == nil, saveEpoch[path, default: 0] == epoch { return result }
        }
    }

    private func refresh(_ path: String, url: URL, generation: Int, session: Session?) async {
        defer { if syncTarget[path]?.generation == generation { syncTarget.removeValue(forKey: path) } }
        // Repair invalid UTF-8 the way CodeBuffer(utf8:) does, so the bytes match what a fresh open would hold.
        for attempt in 0..<2 {
            let result = await readSettled(path, url)
            guard syncGeneration[path] == generation, let doc = documents[path] else { return }
            guard case .text(let bytes, let stamp, let truncated) = result else {
                report("Can't refresh \(path) from disk.")
                return
            }
            syncTarget[path] = (generation, bytes)
            if doc.isDirty {
                if await mergeIntoDirty(doc, bytes: bytes, stamp: stamp, generation: generation, session: session) { return }
                if attempt == 1 { report("\(path) changed while merging a session edit; kept the buffer.") }
                continue
            }
            let base = doc.buffer.snapshot()
            await refreshGate?(path, bytes)
            let edit = await Task.detached { Self.replacementEdit(old: base, newBytes: bytes) }.value
            // A newer refresh may have applied while this one computed: drop the older one silently.
            guard syncGeneration[path] == generation else { return }
            guard documents[path] === doc, doc.buffer.version == base.version, !doc.isDirty else {
                if attempt == 1 { report("\(path) changed while refreshing from disk; kept the buffer.") }
                continue
            }
            var readOnly = doc.buffer.isReadOnly
            if truncated, doc.state == .editable {
                doc.state = .readOnly(reason: "File is larger than 16 MB"); readOnly = true
            }
            doc.buffer.isReadOnly = false
            if let edit {
                do { _ = try doc.buffer.applyExternalEdits([edit], expectingVersion: base.version) }
                catch { doc.buffer.isReadOnly = readOnly; report("Can't refresh \(path): \(error)"); return }
            }
            doc.buffer.isReadOnly = readOnly
            doc.markSaved(snapshot: doc.buffer.snapshot(), stamp: stamp)
            // The ledger follows the disk: a change it was never told about becomes an `.outside` edit.
            if !truncated, doc.state == .editable, let file = ledger.files[path] {
                let text = String(decoding: bytes, as: UTF8.self)
                let differs = await Task.detached { !TextDiff.same(file.text.text, text) }.value
                if differs, ledger.files[path]?.version == file.version {
                    await appendToLedger(path, saved: doc.savedSnapshot, edits: [(saveChangeAuthor(path, stamp.modified), text)])
                }
            }
            return
        }
    }

    /// Merges a session's write into a buffer with unsaved typing, then saves. Returns false when the document
    /// changed under the merge and the caller should look again; true when the refresh is settled.
    private func mergeIntoDirty(_ doc: EditorDocument, bytes: [UInt8], stamp: FileStamp, generation: Int, session: Session?) async -> Bool {
        let path = doc.path
        await refreshGate?(path, bytes)
        guard syncGeneration[path] == generation else { return true }
        guard doc.isDirty else { return false }
        guard await mergeDisk(bytes, into: doc, who: session) else { return false }
        guard syncGeneration[path] == generation else { return true }
        // The buffer now holds this disk text, so the save must not treat it as a change to merge again.
        doc.diskStamp = stamp
        // If this save fails the disk holds text the buffer cannot be diffed against again: keep all user text.
        do { try await save(path) } catch { doc.mergeUnreliable = true }
        return true
    }

    /// The single edit turning `old` into `newBytes`: common prefix and suffix are trimmed back to scalar
    /// boundaries. O(n), so it is cheap enough to run off main for any size.
    nonisolated static func replacementEdit(old: CodeSnapshot, newBytes: [UInt8]) -> CodeTextEdit? {
        let a = old.utf8(in: 0..<old.utf8Count)
        let b = Array(String(decoding: newBytes, as: UTF8.self).utf8)
        if a == b { return nil }
        let m = min(a.count, b.count)
        var p = 0
        while p < m && a[p] == b[p] { p += 1 }
        while p > 0 && ((p < a.count && a[p] & 0xC0 == 0x80) || (p < b.count && b[p] & 0xC0 == 0x80)) { p -= 1 }
        var sfx = 0
        while sfx < m - p && a[a.count - 1 - sfx] == b[b.count - 1 - sfx] { sfx += 1 }
        while sfx > 0 && (a[a.count - sfx] & 0xC0 == 0x80 || b[b.count - sfx] & 0xC0 == 0x80) { sfx -= 1 }
        return CodeTextEdit(range: p..<(a.count - sfx), text: String(decoding: b[p..<(b.count - sfx)], as: UTF8.self))
    }

    /// Reads a file for editing: stats it, rejects binary, and reads at most `previewLimit` bytes.
    nonisolated static func readForEditing(url: URL) -> EditorFileRead {
        LocalFileSystem.readForEditingSync(url, limit: previewLimit)
    }

    // MARK: File panel content

    /// Largest file the editor opens; a bigger one is cut off and read-only.
    public nonisolated static let previewLimit = 16 * 1024 * 1024

    // MARK: Ledger actions

    /// The file's full diff, memoised by the ledger's version.
    public func diffLines(path: String) -> [DiffLine] {
        guard let file = ledger.files[path] else { return [] }
        let v = file.version
        if let hit = diffCache[path], hit.version == v { return hit.lines }
        diffComputations += 1
        let lines = file.diffLines()
        diffCache[path] = (v, lines)
        return lines
    }

    public func editRecord(id: UUID) -> EditRecord? { recordIndex[id] }

    /// `detectTug` is false when the ledger was just loaded: old edits are not new activity.
    func reindex(_ path: String, detectTug: Bool = true) {
        for r in ledger.files[path]?.edits ?? [] { recordIndex[r.id] = r }
        if detectTug { scanTugOfWar(path) } else { markTugSeen(path) }
        refreshOverlapWarnings(path)
    }

    public func keep(edit: UUID, path: String) {
        ensureLoaded()
        guard ledger.files[path] != nil else { return }
        ledger.files[path]?.keep(edit)
        reindex(path)
        revertConflicts[edit] = nil
        persistLedger()
    }

    /// Keeps every live edit of `path` (its text was committed), and persists.
    func keepAllEdits(path: String) {
        guard ledger.files[path] != nil else { return }
        ledger.files[path]?.keepAll { _ in true }
        for r in ledger.files[path]?.edits ?? [] { revertConflicts[r.id] = nil }
        reindex(path)
        persistLedger()
    }

    public func revert(edit: UUID, path: String) async -> RevertOutcome {
        if let reason = remoteReadOnlyReason { return .conflict(reason: reason) }
        let outcome = await performRevert(edit: edit, path: path)
        reindex(path)
        switch outcome {
        case .reverted: revertConflicts[edit] = nil
        case .conflict(let reason): revertConflicts[edit] = reason
        }
        return outcome
    }

    private func authorName(_ author: Author) -> String? {
        guard case .session(let id) = author else { return nil }
        return session(id)?.name
    }

    /// What the off-main half of a revert found and computed.
    private struct RevertWork: Sendable {
        /// A conflict reached before any ledger change (the file is gone, unreadable or not UTF-8).
        var early: RevertOutcome?
        var outcome: RevertOutcome = .conflict(reason: "")
        /// The stamp of the file the disk text was read from; the write is abandoned if the file's stamp differs.
        var stamp: FileStamp?
        /// The ledger with the disk's unseen changes recorded as an outside edit; nil when the disk matched.
        var afterOutside: FileLedger?
        /// The ledger after the revert; nil unless the revert succeeded.
        var reverted: FileLedger?
    }

    /// Reads the file, records unseen disk changes as an outside edit and reverts, all on a copy of the ledger.
    /// Whole-file reads, diffs and the revert itself run here, off the main actor.
    nonisolated private static func revertWork(file original: FileLedger, edit: UUID, target: URL, outsideAuthor: Author,
                                               names: [Author: String], date: Date, host: any ProjectHost,
                                               gate: (@Sendable (String) async -> Void)?) async -> RevertWork {
        var file = original
        // The stamp comes first: a write landing between it and the read leaves the stamp stale, so the revert's
        // write is abandoned and the file read again.
        let readStamp = await host.fs.stamp(target)
        guard readStamp != nil, let disk = try? await host.fs.read(target, limit: nil) else {
            return RevertWork(early: .conflict(reason: await host.fs.kind(target) != .missing
                                               ? "Could not read \(original.path)." : "File was deleted outside Alloy"))
        }
        var work = RevertWork()
        work.stamp = readStamp
        await gate?(original.path)
        if disk != Data(file.text.text.utf8) {
            guard let diskText = String(data: disk, encoding: .utf8) else {
                return RevertWork(early: .conflict(reason: "File is not UTF-8 text"))
            }
            if file.applyFullText(author: outsideAuthor, newText: diskText, toolUseID: nil, date: date) != nil {
                work.afterOutside = file
            }
        }
        work.outcome = file.revert(edit, date: date, authorName: { names[$0] })
        if case .reverted = work.outcome { work.reverted = file }
        return work
    }

    /// Runs inside the path's save slot (`saving`), so no save of this file lands between the revert's read and its
    /// write, and a save queued meanwhile runs after it and merges the reverted text with any typing.
    private func performRevert(edit: UUID, path: String) async -> RevertOutcome {
        while let running = saving[path] { _ = try? await running.value }
        let task = Task<RevertOutcome, Never> { @MainActor [weak self] in
            guard let self else { return .conflict(reason: "Alloy is closing.") }
            defer { saving.removeValue(forKey: path); saveEpoch[path, default: 0] += 1 }
            return await revertInSlot(edit: edit, path: path)
        }
        saving[path] = Task<Void, Error> { _ = await task.value }
        return await task.value
    }

    private func revertInSlot(edit: UUID, path: String) async -> RevertOutcome {
        if host.id == .local { ensureLoaded() } else { await prepareStore() }
        // Resolve symlinks first and write to the resolved path, which must still be inside the project.
        let rootPath = await hostResolved(projectRoot).path
        let lexical = projectRoot.appendingHostPath(path).standardized(for: host)
        let target = await hostResolved(lexical)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let lexicalRoot = projectRoot.standardized(for: host).path
        for _ in 0..<3 {
            guard let file = ledger.files[path] else { return .conflict(reason: "Unknown file.") }
            guard lexical.path.hasPrefix(lexicalRoot.hasSuffix("/") ? lexicalRoot : lexicalRoot + "/"),
                  target.path.hasPrefix(prefix) else {
                return .conflict(reason: "The file is outside the project.")
            }
            // Main-actor facts the off-main work needs: who an unseen disk change is attributed to, and session names.
            let mtime = await host.fs.stamp(target)?.modified
            let outsideAuthor = saveChangeAuthor(path, mtime)
            var names: [Author: String] = [:]
            for e in file.edits { if let n = authorName(e.author) { names[e.author] = n } }
            let date = now()
            let gate = revertGate, host = self.host
            let work = await Task.detached { await Self.revertWork(file: file, edit: edit, target: target, outsideAuthor: outsideAuthor,
                                                                   names: names, date: date, host: host, gate: gate) }.value
            // A session edit reached the ledger meanwhile: look again on the current state.
            guard ledger.files[path]?.version == file.version else { continue }
            if let early = work.early { return early }
            // Changes made outside Alloy since the ledger last saw the file become an `.outside` edit first,
            // so the revert can never write over them.
            func commitOutside() {
                if let after = work.afterOutside, ledger.files[path]?.version == file.version {
                    ledger.files[path] = after; persistLedger()
                }
            }
            guard let reverted = work.reverted, case .reverted(let newText) = work.outcome else {
                commitOutside(); return work.outcome
            }
            let writer = writeFile, writeGate = revertWriteGate
            let expectedStamp = work.stamp, epoch = remoteEpoch
            let moved: Bool
            do {
                moved = try await Task.detached {
                    await writeGate?(path)
                    return try await writer(Data(newText.utf8), target, expectedStamp)
                }.value
            } catch {
                noteHostFailure(error, epoch: epoch)
                commitOutside()
                return .conflict(reason: "Could not write \(path): \(error.localizedDescription)")
            }
            // The file changed since the revert read it (something wrote it meanwhile): nothing was written. Read it
            // again and recompute against the current text, which also reports a conflict if the edit no longer reverts.
            if moved { continue }
            guard ledger.files[path]?.version == file.version else {
                // The ledger moved while the file was written: the disk now holds the reverted text, so record it.
                await appendToLedger(path, saved: nil, edits: [(.outside, newText)])
                return .conflict(reason: "\(path) changed while it was reverted.")
            }
            ledger.files[path] = reverted
            persistLedger()
            return work.outcome
        }
        return .conflict(reason: "\(path) kept changing while it was reverted.")
    }

    // MARK: Persistence

    var ledgerURL: URL { storeDirectory.appendingHostPath("ledger.json") }
    var notesURL: URL { storeDirectory.appendingHostPath("notes.json") }
    /// The shared per-project store, on the host the project lives on.
    var storeDirectory: URL { host.projectStore(root: projectRoot, appSupport: appSupport) }
    /// This Mac's own per-project folder (`ui-state.json`, `plugin-state`): app-local, whichever host the project lives
    /// on, and keyed by the host as well as the path (see `ProjectLedger.localStoreDirectory`).
    public var localStoreDirectory: URL {
        ProjectLedger.localStoreDirectory(projectRoot: projectRoot, host: host.id, appSupport: appSupport)
    }
    /// The project's shared per-project store on its host (ledger, sessions, claims).
    public var projectStoreDirectory: URL { storeDirectory }
    var readsURL: URL { storeDirectory.appendingHostPath("reads.json") }
    private var sessionsURL: URL { storeDirectory.appendingHostPath("sessions.json") }

    func report(_ message: String) { errors.append(message) }

    /// A problem found before the workspace existed (for example an unreadable settings file moved aside at launch).
    public func reportStartupProblem(_ message: String) { report(message) }
    /// A notice from the terminal layer (shown with the window's other notices).
    public func reportTerminalNotice(_ message: String) { report(message) }

    /// Loads persisted state once, on first use. A corrupt file is moved aside and reported, never overwritten.
    /// A remote host's store files cannot be read here, so `prepareStore()` fetches them first; until it has, this does
    /// nothing for such a host (`restore()` calls it before anything else).
    ///
    /// A remote store can load after the window has run a while (its load waits out a dropped link), so its files are
    /// merged into what memory holds rather than replacing it; on the same key, memory wins.
    func ensureLoaded() {
        guard !loaded else { return }
        guard host.id == .local || storePrefetched else { return }
        loaded = true
        let merge = host.id != .local
        let reload = storeLoadedBefore
        storeLoadedBefore = true
        if var l = loadFile(ledgerURL, { try JSONDecoder().decode(ProjectLedger.self, from: $0) }) {
            l.resolvesOnDisk = host.id == .local
            l.realRoots = (ledger.realRoots + (remoteRealRoot.map { [$0] } ?? [])).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
            if reload {
                // Back from a takeover ("Reopen here"): what memory holds beyond the disk is an edit whose store write the host
                // refused, and its file write may have been refused too. Replaying it onto the other Mac's ledger would
                // record text the host never held, so the disk's ledger is taken as it is and those edits are dropped (the
                // re-sync's stamp check records whatever the file really changed as an outside edit).
                let onDisk = Set(l.files.values.flatMap { $0.edits.map(\.id) })
                for file in ledger.files.values { for edit in file.edits where !onDisk.contains(edit.id) { recordIndex[edit.id] = nil } }
            } else if merge {
                for (path, file) in ledger.files { l.files[path] = Self.merged(disk: l.files[path], memory: file, date: now()) }
            }
            ledger = l; for p in l.files.keys { reindex(p, detectTug: false); overlapIndex.invalidate(path: p) }
        }
        if let r = loadFile(sessionsURL, { try JSONDecoder().decode([SessionRecord].self, from: $0) }) {
            records = merge ? Self.merged(r, keeping: records, id: \.id) : r
        }
        if let g = loadFile(generationsURL, { try JSONDecoder().decode([String: Int].self, from: $0) }) {
            generationsSnapshot = g
            for (k, v) in g { if let id = UUID(uuidString: k), !merge || compactionGeneration[id] == nil { compactionGeneration[id] = v } }
        }
        // Notes and reads are this Mac's (the laptop-local pool), not the shared store's: a reload keeps the open pool.
        if !reload { loadKnowledge() }
        if let t = loadFile(toldURL, { try JSONDecoder().decode([String: [String: ToldEntry]].self, from: $0) }) {
            for (k, v) in t { if let id = UUID(uuidString: k) { told[id] = merge ? v.merging(told[id] ?? [:]) { $1 } : v } }
        }
        if let c = loadFile(claimsURL, { try JSONDecoder().decode([Claim].self, from: $0) }) {
            claims = merge ? Self.merged(c, keeping: claims, id: \.id) : c
        }
        if let t = loadFile(overlapToldURL, { try JSONDecoder().decode([String: [String: Int]].self, from: $0) }) {
            for (k, v) in t { if let id = UUID(uuidString: k) { overlapTold[id] = merge ? v.merging(overlapTold[id] ?? [:]) { $1 } : v } }
            pruneOverlapTold()
        }
    }

    /// A file's ledger from a store that loaded late, with what memory recorded meanwhile: the disk's history is kept and
    /// memory's live edits are replayed onto it (a patch that no longer applies is folded into one edit by its author
    /// that brings the text to memory's).
    ///
    /// Replayed edits keep their ids (ids the UI already holds still resolve), except one the disk already uses. The
    /// replay is kept only when it reproduces memory's text exactly; otherwise memory's change becomes one edit, under
    /// the id of memory's last edit.
    ///
    /// An edit the disk already holds (by id) is not memory's to add. (A store loaded again after a takeover does not come
    /// through here: `ensureLoaded` takes the disk's ledger as it is, since memory's extra edits were refused.)
    private static func merged(disk: FileLedger?, memory: FileLedger, date: Date) -> FileLedger {
        guard let disk else { return memory }
        let onDisk = Set(disk.edits.map(\.id))
        let fresh = memory.edits.filter { !onDisk.contains($0.id) }
        if fresh.isEmpty { return disk }
        let text = memory.text.text
        if fresh.allSatisfy({ $0.state == .live }) {
            var replayed = disk
            if fresh.allSatisfy({ replayed.replay($0) }), TextDiff.same(replayed.text.text, text) { return replayed }
        }
        var out = disk
        if !TextDiff.same(out.text.text, text) {
            let last = fresh.last
            out.recordMerged(author: last?.author ?? .outside, newText: text, toolUseID: last?.toolUseID,
                             date: last?.date ?? date, group: last?.group, id: last?.id)
        }
        return out
    }

    /// `loaded` with `memory`'s entries put in: one with the same id replaces the loaded one in place, the others follow.
    private static func merged<T>(_ loaded: [T], keeping memory: [T], id: (T) -> UUID) -> [T] {
        var out = loaded
        for m in memory {
            if let i = out.firstIndex(where: { id($0) == id(m) }) { out[i] = m } else { out.append(m) }
        }
        return out
    }

    /// Learns the host's real path of the project root (once, while the host answers), so the ledger and the hook paths know the
    /// spelling a process the host launched reports.
    func learnRemoteRealRoot() async {
        guard host.id != .local, remoteRealRoot == nil, remoteReadOnlyReason == nil else { return }
        // What `project.attach` answered is the host's own word: no round trip, and no lookup that can fail quietly.
        if let attached = host.attachedRealRoot(of: projectRoot) { noteRemoteRealRoot(attached, authoritative: true); return }
        let real = await host.fs.realpath(projectRoot).path
        // A lookup that failed answers the spelled path: that is not a root learned, and must not stand in for one.
        guard Self.lexicalPath(real) != Self.lexicalPath(projectRoot.path) else { return }
        noteRemoteRealRoot(real)
    }

    /// The Claude CLI and the daemon's agents report paths under the host's real root: the remote ledger (which compares paths
    /// lexically) and the hook paths take that spelling as the project's own too. Merged into what is known, never replacing it.
    ///
    /// A spelling equal to the project's own is no real root (a lookup that failed answers it) and is ignored, unless the host itself said
    /// so at attach (`authoritative`: the project is not behind a link, so nothing more need be learned). A root already learned is never
    /// replaced by another spelling; others are merged in.
    func noteRemoteRealRoot(_ real: String, authoritative: Bool = false) {
        let form = Self.lexicalPath(real)
        if form == Self.lexicalPath(projectRoot.path) {
            if authoritative, remoteRealRoot == nil { remoteRealRoot = real }
            return
        }
        if remoteRealRoot == nil { remoteRealRoot = real }
        if !ledger.realRoots.contains(real) { ledger.realRoots.append(real) }
        if !hookRootForms.contains(form) { hookRootForms.append(form) }
    }

    /// Loads the store through the host when it is not this Mac: the files are read ahead (concurrently), `ensureLoaded` runs
    /// on them, corrupt files are moved aside, and persists asked for meanwhile run. Every caller waits for all of it. A remote
    /// host's real root is learned first (`learnRemoteRealRoot`); a local project loads at once.
    func prepareStore() async {
        if host.id != .local { await learnRemoteRealRoot() }
        guard host.id != .local else { ensureLoaded(); return }
        if storePrepare == nil {
            // Read while the host cannot be used, the store would come back failed or empty: it loads on the reconnect.
            guard remoteReadOnlyReason == nil else { remoteState.storeLoad = true; return }
            let fs = host.fs, dir = storeDirectory, epoch = remoteEpoch
            storePrepare = Task { @MainActor [weak self] in
                let names = ["ledger", "sessions", "generations", "told", "claims", "overlapTold", "notes", "reads"]
                let results = await withTaskGroup(of: (URL, Data?, String?, (any Error)?).self) { group in
                    for name in names {
                        let url = dir.appendingHostPath(name + ".json")
                        group.addTask {
                            do { return (url, try await fs.read(url, limit: nil), nil, nil) } catch {
                                if Self.isHostFailure(error) { return (url, nil, nil, error) }
                                // Missing is normal; anything else on a file that is there is a read failure, not an empty store.
                                return (url, nil, await fs.kind(url) == .missing ? nil : error.localizedDescription, nil)
                            }
                        }
                    }
                    var out: [(URL, Data?, String?, (any Error)?)] = []
                    for await r in group { out.append(r) }
                    return out
                }
                guard let self else { return }
                if let failure = results.lazy.compactMap({ $0.3 }).first {
                    // The link dropped (or the project was taken over) during the load: nothing is loaded, since part of
                    // the store would read as an empty one. The next prepare, or the reconnect, loads it again.
                    self.storePrepare = nil
                    self.remoteState.storeLoad = true
                    self.noteHostFailure(failure, epoch: epoch)
                    return
                }
                // The host serves reads to a Mac that lost the project, and the link may have dropped since: a load whose
                // window went read-only (or heard from the connection) meanwhile is not applied, since applying it
                // moves corrupt files aside and renames legacy ones. The reconnect loads it again.
                if self.remoteReadOnlyReason != nil || epoch != self.remoteState.epoch {
                    self.storePrepare = nil
                    self.remoteState.storeLoad = true
                    return
                }
                for (url, data, failure, _) in results {
                    if let data { self.prefetchedStore[url] = data }
                    if let failure {
                        self.blockedStoreFiles.insert(url)
                        self.report("\(url.lastPathComponent) could not be read and is left as it is: \(failure)")
                    }
                }
                self.storePrefetched = true
                self.ensureLoaded()
                self.prefetchedStore = [:]
                await self.moveCorruptStoreFilesAside()
                if self.storePersistDeferred { self.runDeferredPersists() }
                // A load the link held back past the restore: its sessions and the HEAD baseline check run now.
                if self.restored {
                    self.restoreRecordedSessions()
                    self.remoteAfterStoreLoad?()
                    self.track { [weak self] in await self?.checkGitBaselines() }
                }
            }
        }
        await storePrepare?.value
        // A load abandoned while the window stayed online (the connection spoke during its reads, or a host failure it
        // had already moved past) runs again now, so every waiter (restore, the re-sync, a save) gets the loaded store:
        // each one either starts the next attempt or joins the one another waiter started. It stops once the window is
        // read-only (the reconnect re-sync loads it then); attempts are bounded by how often the connection speaks.
        if !loaded, remoteReadOnlyReason == nil, !isShuttingDown {
            remoteState.storeLoad = false
            await prepareStore()
        }
    }

    /// Leaving a takeover ("Reopen here"): the other Mac may have written the shared store while it had the project, so what
    /// memory holds of it is stale, and persisting it would replace that Mac's ledger and session records. The store is
    /// marked for loading again: the reconnect re-sync loads it first (`ensureLoaded`: the disk's ledger replaces memory's, which
    /// holds only edits the takeover refused beyond it; sessions and the rest still merge), and every persist asked for until then waits for it
    /// (`storeWritable` holds them while it is not loaded). A store that never loaded is already waiting for that load.
    func reloadStoreAfterTakeover() {
        guard host.id != .local, loaded else { return }
        loaded = false
        storePrefetched = false
        storePrepare = nil
        blockedStoreFiles = []
        corruptStoreFiles = []
        remoteState.storeLoad = true
        whileAwayKeys.forgetImported()
    }

    /// The persists asked for while the remote store could not be written.
    func runDeferredPersists() {
        storePersistDeferred = false
        // A generations write that failed left its snapshot as the baseline; without this it would never be retried.
        generationsSnapshot = [:]
        persistLedger(); persistSessions(); persistClaims()
        persistTold(); persistOverlapTold(); persistGenerations()
    }

    /// Whether the shared store file at `url` may be written now. A remote store is not written before it has been loaded
    /// (the write would hold a partial copy), nor over a file that could not be read, nor while its host cannot be used
    /// (offline or taken over); the persist is kept for later.
    func storeWritable(_ url: URL) -> Bool {
        // An unused scratch window leaves nothing behind, not even a store folder.
        if scratchPending { return false }
        guard host.id != .local else { return true }
        guard loaded, !remoteState.suspended, !blockedStoreFiles.contains(url) else { storePersistDeferred = true; return false }
        return true
    }

    /// Moves the corrupt remote store files aside; one the window cannot write now (offline, taken over) waits for the
    /// reconnect re-sync, still blocked from every write.
    func moveCorruptStoreFilesAside() async {
        while let url = corruptStoreFiles.first {
            guard remoteReadOnlyReason == nil else { return }
            corruptStoreFiles.removeFirst()
            await moveAsideRemotely(url)
        }
    }

    /// A corrupt file on a remote host: moved aside through the host, never overwritten.
    private func moveAsideRemotely(_ url: URL) async {
        let fs = host.fs, epoch = remoteEpoch
        var dest = url.deletingLastPathComponent()
            .appendingHostPath("\(url.lastPathComponent).corrupt-\(Int(now().timeIntervalSince1970))")
        if await fs.kind(dest) != .missing {
            dest = dest.deletingLastPathComponent().appendingHostPath("\(dest.lastPathComponent)-\(UUID().uuidString.prefix(8))")
        }
        guard remoteReadOnlyReason == nil else { corruptStoreFiles.append(url); return }
        do {
            try await hostCall(epoch: epoch) { try await fs.move(url, to: dest) }
            report("\(url.lastPathComponent) was unreadable and was moved to \(dest.lastPathComponent).")
            blockedStoreFiles.remove(url)
        } catch {
            if Self.isHostFailure(error) { corruptStoreFiles.append(url); return }
            report("\(url.lastPathComponent) is unreadable and could not be moved aside: \(error.localizedDescription)")
        }
    }

    /// One shared store file: its folder first, then an atomic write. A local project makes exactly today's calls
    /// (`createDirectory`, `Data.write(options: .atomic)`); any other host replaces the file through its file system.
    public nonisolated static func writeStoreFile(_ data: Data, to url: URL, host: any ProjectHost) async throws {
        if host.fs.isLocal {
            // host-local: the project is on this Mac, so the store file is written with today's exact calls
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // host-local: the project is on this Mac, so the store file is written with today's exact calls
            try data.write(to: url, options: .atomic)
            return
        }
        try await host.fs.createDirectory(url.deletingLastPathComponent())
        _ = try await host.fs.replaceAtomically(data, at: url, unlessMovedFrom: nil)
    }

    func loadFile<T>(_ url: URL, _ decode: (Data) throws -> T) -> T? {
        if host.id != .local {
            guard let data = prefetchedStore[url] else { return nil }
            do { return try decode(data) } catch {
                // Held back from every write until `prepareStore()` has moved it aside.
                blockedStoreFiles.insert(url)
                corruptStoreFiles.append(url)
                return nil
            }
        }
        // host-local: guarded by host.id == .local (a project on another host takes the host branch)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // host-local: guarded by host.id == .local (a project on another host takes the host branch)
        do { return try decode(Data(contentsOf: url)) } catch {
            var dest = url.deletingLastPathComponent()
                // host-local: local twin of moveAsideRemotely, guarded by host.id == .local
                .appendingPathComponent("\(url.lastPathComponent).corrupt-\(Int(now().timeIntervalSince1970))")
            // host-local: guarded by host.id == .local (a project on another host takes the host branch)
            if FileManager.default.fileExists(atPath: dest.path) {
                dest = dest.deletingLastPathComponent()
                    // host-local: local twin of moveAsideRemotely, guarded by host.id == .local
                    .appendingPathComponent("\(dest.lastPathComponent)-\(UUID().uuidString.prefix(8))")
            }
            do {
                // host-local: guarded by host.id == .local (a project on another host takes the host branch)
                try FileManager.default.moveItem(at: url, to: dest)
                report("\(url.lastPathComponent) was unreadable and was moved to \(dest.lastPathComponent).")
            } catch {
                report("\(url.lastPathComponent) is unreadable and could not be moved aside: \(error.localizedDescription)")
            }
            return nil
        }
    }

    #if DEBUG
    /// TEST ONLY: runs in each ledger write before the file is written, so a test can hold the write.
    @ObservationIgnored var ledgerWriteGate: (@Sendable () async -> Void)?
    /// TEST ONLY: while true, every ledger write fails as a full or unwritable disk would (not a host failure).
    @ObservationIgnored var failLedgerWrites = false
    /// TEST ONLY: what each `persistLedgerBeforeClear` answered, oldest first.
    @ObservationIgnored var persistBeforeClearAnswers: [Bool] = []
    #endif

    /// Writes the ledger now and waits until it is on the host, for an import that is about to tell the host it may forget what it logged.
    /// True only when this snapshot, which holds what the import recorded, was written. False when the store cannot be written now (a
    /// read-only window), when a ledger batch is open (its edits are written only when it ends, and `settle` does not wait for it), or
    /// when the write failed: the log must stay.
    public func persistLedgerBeforeClear() async -> Bool {
        let written = await writeLedgerBeforeClear()
        #if DEBUG
        persistBeforeClearAnswers.append(written)
        #endif
        return written
    }

    /// A remote project's ledger file could not be read and is left as it is (`blockedStoreFiles`): the ledger cannot be written, so the
    /// host's while-away log cannot be cleared (it would lose the attribution), and it stays until the file is dealt with.
    public var whileAwayClearIsBlocked: Bool { host.id != .local && blockedStoreFiles.contains(ledgerURL) }
    @ObservationIgnored private var whileAwayBlockReported = false

    private func writeLedgerBeforeClear() async -> Bool {
        if whileAwayClearIsBlocked {
            // Said once, naming the file and its effect: the log is on the server, bounded (a log past its cap refuses entries, and the
            // watcher then sees those writes as outside edits), and cleared again once the file is moved aside or repaired.
            if !whileAwayBlockReported {
                whileAwayBlockReported = true
                report("Edit history can't be saved while \(ledgerURL.lastPathComponent) is unreadable, so what agents wrote on the server while you were away stays in its while-away log, and is not cleared, until that file is moved aside or repaired.")
            }
            return false
        }
        whileAwayBlockReported = false
        await settle()
        guard ledgerBatchDepth == 0, storeWritable(ledgerURL) else { return false }
        persistLedger()
        guard let write = ledgerWrite, await write.value else { return false }
        return storeWritable(ledgerURL)
    }

    /// Writes a snapshot of the ledger off the main actor. Writes run one after another, so an older snapshot never
    /// lands after a newer one.
    func persistLedger() {
        guard storeWritable(ledgerURL) else { return }
        if ledgerBatchDepth > 0 { ledgerDirty = true; return }
        ledgerPersistCount += 1
        let snapshot = ledger, url = ledgerURL, previous = ledgerWrite, host = host, epoch = remoteEpoch
        let isRemote = host.id != .local
        #if DEBUG
        let gate = ledgerWriteGate, fail = failLedgerWrites
        #endif
        ledgerWrite = Task.detached { [weak self] in
            _ = await previous?.value
            #if DEBUG
            await gate?()
            #endif
            do {
                #if DEBUG
                if fail { throw CocoaError(.fileWriteOutOfSpace) }
                #endif
                try await Self.writeStoreFile(JSONEncoder().encode(snapshot), to: url, host: host)
                // Only a remote window waits on this, and not on the main actor: the chain of writes must not.
                if isRemote { Task { @MainActor [weak self] in self?.ledgerWasWritten() } }
                return true
            } catch {
                let message = "Could not save edit history: \(error.localizedDescription)"
                await self?.storeWriteFailed(error, epoch: epoch, message)
                return false
            }
        }
    }

    /// Runs `body` with ledger writes deferred: however many edits it records, the ledger is written once when the
    /// outermost batch ends. Batches nest.
    func withLedgerBatch<T>(_ body: () async throws -> T) async rethrows -> T {
        ledgerBatchDepth += 1
        defer {
            ledgerBatchDepth -= 1
            if ledgerBatchDepth == 0 {
                if ledgerNotifyPending { ledgerNotifyPending = false; withMutation(keyPath: \.ledger) {}; ledgerDidChange() }
                if ledgerDirty { ledgerDirty = false; persistLedger() }
                remoteLedgerWritable?()
            }
        }
        return try await body()
    }

    private func ledgerWasWritten() { remoteLedgerWritable?() }

    func persistSessions() {
        guard storeWritable(sessionsURL) else { return }
        for s in sessions {
            let r = SessionRecord(id: s.id, name: s.name, colorIndex: s.colorIndex, hasConversation: s.hasConversation,
                                  cliSessionID: s.cliSessionID, model: s.model, permissionMode: s.permissionMode,
                                  slashCommands: s.slashCommands.isEmpty ? nil : s.slashCommands, forkSource: s.forkSource, forkPoint: s.forkPoint,
                                  purpose: s.purpose == .coding ? nil : s.purpose, effort: s.effort,
                                  backend: s.backend, acpSessionID: s.acpSessionID, hasTurn: s.hasTurn,
                                  launchScopes: remoteLaunchScopes[s.id].map { $0.map(\.recordName).sorted() })
            if let i = records.firstIndex(where: { $0.id == s.id }) { records[i] = r } else { records.append(r) }
        }
        if host.id != .local {
            // Chained like the ledger, so an older snapshot never lands after a newer one.
            let url = sessionsURL, host = host, previous = sessionsWrite, epoch = remoteEpoch
            let data: Data
            do { data = try JSONEncoder().encode(records) } catch { report("Could not save sessions: \(error.localizedDescription)"); return }
            sessionsWrite = Task.detached { [weak self] in
                await previous?.value
                do { try await Self.writeStoreFile(data, to: url, host: host) } catch {
                    await self?.storeWriteFailed(error, epoch: epoch, "Could not save sessions: \(error.localizedDescription)")
                }
            }
            return
        }
        do {
            // host-local: guarded by host.id == .local (a project on another host takes the host branch)
            try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
            // host-local: guarded by host.id == .local (a project on another host takes the host branch)
            try JSONEncoder().encode(records).write(to: sessionsURL, options: .atomic)
        } catch { report("Could not save sessions: \(error.localizedDescription)") }
    }

    /// A dormant session rebuilt from its saved record (restore at launch, and reopening a closed session).
    private func restoredSession(from r: SessionRecord) -> Session {
        let s = Session(id: r.id, name: r.name, colorIndex: r.colorIndex, projectRoot: projectRoot,
                        hasConversation: r.hasConversation, hasTurn: r.hasTurn, cliSessionID: r.cliSessionID,
                        model: r.model, permissionMode: r.permissionMode, forkSource: r.forkSource, forkPoint: r.forkPoint,
                        purpose: r.purpose ?? .coding, effort: r.effort, backend: r.backend,
                        agentName: agentDisplayName(for: r.backend), acpSessionID: r.acpSessionID)
        s.status = .dormant
        if let commands = r.slashCommands { s.restoreCommands(commands) }
        if r.hasConversation { historyPending.insert(r.id) }
        return s
    }

    // MARK: Close and delete

    /// Sessions the user closed, newest first: Alloy keeps their record, and the CLI keeps their conversation.
    public private(set) var closedSessions: [ClosedSession] = []

    /// The question shown before a close or delete that needs one (the screen presents it).
    public internal(set) var sessionPrompt: SessionPrompt?

    /// Called with a session's id once it has left the sidebar (closed or deleted), so UI state kept for it can go.
    @ObservationIgnored public var onSessionRemoved: (@MainActor (Session.ID) -> Void)?

    private func refreshClosedSessions() {
        closedSessions = records.compactMap { r in
            r.closedAt.map { ClosedSession(id: r.id, name: r.name, closedAt: $0, agentName: agentDisplayName(for: r.backend)) }
        }.sorted { $0.closedAt > $1.closedAt }
    }

    private func mayNeedConfirmation(_ s: Session) -> Bool {
        s.status == .working || s.status == .awaitingPermission || s.status == .starting || !s.queued.isEmpty
            || turnPending.contains(s.id)
    }

    /// Close Session: stops the agent and takes the session out of the sidebar, keeping its conversation. Asks first only
    /// while the session is mid-turn. Returns once the session is closed or the question is answered.
    public func requestClose(_ id: Session.ID) {
        guard let s = session(id), sessionPrompt == nil else { return }
        guard mayNeedConfirmation(s) else { track { [weak self] in await self?.closeSession(id) }; return }
        sessionPrompt = SessionPrompt(kind: .close, name: s.name) { [weak self] go in
            guard let self else { return }
            sessionPrompt = nil
            if go { track { [weak self] in await self?.closeSession(id) } }
        }
    }

    /// Delete Session\u{2026}: always asks first.
    public func requestDelete(_ id: Session.ID) {
        guard let s = session(id), sessionPrompt == nil else { return }
        sessionPrompt = SessionPrompt(kind: .delete, name: s.name) { [weak self] go in
            guard let self else { return }
            sessionPrompt = nil
            if go { track { [weak self] in await self?.deleteSession(id) } }
        }
    }

    /// Stops the session, removes it from the sidebar and keeps its record (and the CLI's transcript) for reopening.
    @discardableResult
    public func closeSession(_ id: Session.ID) async -> Bool {
        guard session(id) != nil else { return true }
        // A stop the host did not take leaves the agent running: the session stays, untouched, and the stop's notice says why.
        guard await stop(id) else { return false }
        guard session(id) != nil else { return true }
        persistSessions()
        if let i = records.firstIndex(where: { $0.id == id }) { records[i].closedAt = now() }
        removeFromSidebar(id)
        persistSessions()
        refreshClosedSessions()
        return true
    }

    /// Stops the session and removes Alloy's own records of it. Files it changed, the edit ledger and the CLI's own
    /// transcript are left alone.
    @discardableResult
    public func deleteSession(_ id: Session.ID) async -> Bool {
        guard session(id) != nil else { return true }
        // A stop the host did not take leaves the agent running: the session stays, untouched, and the stop's notice says why.
        guard await stop(id) else { return false }
        guard session(id) != nil else { return true }
        ensureLoaded()
        removeFromSidebar(id)
        records.removeAll { $0.id == id }
        persistSessions()
        refreshClosedSessions()
        launchAllowedTools.removeValue(forKey: id)
        if told.removeValue(forKey: id) != nil { persistTold() }
        if overlapTold.removeValue(forKey: id) != nil { persistOverlapTold() }
        if compactionGeneration.removeValue(forKey: id) != nil { persistGenerations() }
        let history = ACPHistory.url(directory: acpHistoryDirectory, sessionID: id)
        try? await host.fs.remove(history)
        return true
    }

    /// Reopens a closed session as a dormant one (the restore path): its history shows and its next message resumes it.
    public func reopenSession(_ id: Session.ID) {
        ensureLoaded()
        guard session(id) == nil, let i = records.firstIndex(where: { $0.id == id && $0.closedAt != nil }) else { return }
        records[i].closedAt = nil
        let s = restoredSession(from: records[i])
        sessions.append(s)
        persistSessions()
        refreshClosedSessions()
        selectedSessionID = s.id
        composerFocusRequest = s.id
    }

    /// Takes the session out of `sessions`; the neighbour below it (else the one above) becomes the selection.
    private func removeFromSidebar(_ id: Session.ID) {
        guard let i = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions.remove(at: i)
        historyPending.remove(id)
        historyLoads.removeValue(forKey: id)?.cancel()
        // A fork that has talked has its own transcript; a reopened one must not replay its source's.
        forkHistorySource.removeValue(forKey: id)
        forkHistoryPoint.removeValue(forKey: id)
        if selectedSessionID == id {
            selectedSessionID = sessions.indices.contains(i) ? sessions[i].id : sessions.last?.id
        }
        onSessionRemoved?(id)
    }

    /// Shows a restored session's earlier history, read from the CLI's transcript file. Runs once per session and
    /// never launches the process: the file is parsed off the main actor, then replayed on it.
    public func loadHistory(_ id: Session.ID) async { await loadHistory(id, forStream: false) }

    /// `forStream`: the chat is read to be followed by the host's live stream (an attach, a gap reload), so the events both show are
    /// told apart (`RemoteReplayFilter`). A chat only viewed installs no filter.
    func loadHistory(_ id: Session.ID, forStream: Bool) async {
        if let running = historyLoads[id] { await running.value; return }
        guard historyPending.remove(id) != nil, session(id) != nil else { return }
        let task = Task { await self.replayHistory(id, forStream: forStream) }
        historyLoads[id] = task
        await task.value
    }

    private static let historyLimit = 2000

    func replayHistory(_ id: Session.ID, forStream: Bool = false) async {
        guard let s = session(id) else { return }
        // An unsent fork has no file of its own yet: it shows its source's conversation.
        // In the run that made the fork this stays true after its first turn, whose lines are already in the chat
        // (the fork's own file would repeat them).
        let historySource = forkHistorySource[s.id] ?? s.forkSource
        // The fork's chat ends where the fork starts, however far its source has moved on since.
        let historyPoint = historySource == nil ? nil : (forkHistoryPoint[s.id] ?? s.forkPoint)
        let forked = historySource != nil
        let isACP = s.backend.isACP
        // A session on another host goes on live after this: the ids the transcript holds keep the stream from showing them twice.
        let collectIDs = host.id != .local && forStream
        let url = isACP ? ACPHistory.url(directory: acpHistoryDirectory, sessionID: s.id)
                        : await transcriptURL(historySource ?? s.cliSessionID)
        let root = projectRoot, limit = Self.historyLimit
        // A project on another host: the file is read through the host here; this Mac reads it off the main actor below.
        let hostData: Data?? = host.id == .local ? nil : .some(try? await host.fs.read(url, limit: nil))
        // Read, parse and replay all off the main actor; only the last blocks come back.
        let replayed = await Task.detached { () -> (blocks: [ChatBlock], skippedLines: Int, assistantBlocks: [String: Set<String>], userIDs: Set<String>)? in
            // host-local: guarded by host.id == .local (a project on another host takes the host branch)
            guard var data = hostData ?? (try? Data(contentsOf: url)) else { return nil }
            if let historyPoint, let cut = TranscriptFile.truncated(data, after: historyPoint) { data = cut }
            var replay = Transcript(projectRoot: root)
            var assistantBlocks: [String: Set<String>] = [:], userIDs: Set<String> = []
            func note(_ message: InboundMessage) {
                guard collectIDs else { return }
                switch message {
                case .assistantBlock(let messageID, let block): assistantBlocks[messageID, default: []].insert(RemoteReplayFilter.key(of: block))
                case .userEcho(_, _, let uuid?, _): userIDs.insert(uuid)
                default: break
                }
            }
            let skipped = isACP ? ACPHistory.forEachMessage(in: data) { note($0); replay.apply($0) }
                                : TranscriptFile.forEachMessage(in: data) { note($0); replay.apply($0, now: $1) }
            replay.finishReplay()
            return (Array(replay.blocks.suffix(limit)), skipped, assistantBlocks, userIDs)
        }.value
        guard let s = session(id) else { return }
        if collectIDs {
            remoteReplayFilters[id] = replayed.map { RemoteReplayFilter(assistantBlocks: $0.assistantBlocks, userIDs: $0.userIDs) }
        }
        guard let replayed else {
            s.transcript.prepend(history: [.notice(id: UUID(), kind: .history,
                                                   text: forked ? "Fork source no longer exists" : "No earlier history found")])
            return
        }
        var blocks = reattachEdits(to: replayed.blocks).map(Self.historyBlock)
        if replayed.skippedLines > 0 {
            let n = replayed.skippedLines
            blocks.insert(.notice(id: UUID(), kind: .history,
                                  text: "\(n) \(n == 1 ? "line" : "lines") of history could not be read"), at: 0)
        }
        s.transcript.prepend(history: blocks)
    }

    /// Matches the ledger's edits to replayed tool blocks by tool-use id, so their diffs show in the chat again.
    private func reattachEdits(to blocks: [ChatBlock]) -> [ChatBlock] {
        blocks.map { block in
            guard case .tool(var t) = block else { return block }
            let recs = ledger.edits(ofToolUse: t.toolUseID)
            guard !recs.isEmpty else { return block }
            t.editIDs.append(contentsOf: recs.map(\.id))
            for rec in recs where editDiffs[rec.id] == nil {
                editDiffs[rec.id] = DiffSlice.visible(diffLines(path: rec.path), editIDs: [rec.id])
            }
            return .tool(t)
        }
    }

    /// Replayed text and thinking ids ("m1#0") would collide with the live transcript's own counter.
    private static func historyBlock(_ b: ChatBlock) -> ChatBlock {
        switch b {
        case .assistantText(let id, let text): .assistantText(id: "h-" + id, text: text)
        case .thinking(let id, let text, let n): .thinking(id: "h-" + id, text: text, estimatedTokens: n)
        default: b
        }
    }

    /// True once the recorded sessions are in the sidebar (dormant). Set by `loadSessionList()` or `restore()`.
    public private(set) var isSessionListLoaded = false
    /// The first session the recorded list gave; `restore()` selects it when the list was loaded without a selection.
    @ObservationIgnored private var firstRecordedSessionID: Session.ID?

    /// Lists the recorded sessions from disk, dormant, and nothing else: no server, no first session, no git, no UI state.
    /// A repo that is not showing yet is read this way. Calling it again does nothing.
    public func loadSessionList() async {
        await loadStore()
        guard !isSessionListLoaded else { return }
        isSessionListLoaded = true
        // Nothing is selected: selecting starts the history load, and a repo that is not shown reads no transcript.
        restoreRecordedSessions(select: false)
    }

    private func loadStore() async {
        if host.id == .local { ensureLoaded() } else { await prepareStore() }
    }

    public func restore(opening file: String? = nil) async {
        await loadStore()
        StartupTrace.mark("restore-ensureLoaded-done")
        guard !restored else { return }
        restored = true
        await restoreUIState()
        StartupTrace.mark("restore-uiState-done")
        // The command-line file opens in the restored mode's pane, before the server starts.
        if let file { openFilePath = file }
        await startServer()
        StartupTrace.mark("restore-server-started")
        // Already listed (a repo shown after being dormant): nothing to rebuild, but the first session is selected as a
        // plain restore selects it.
        await loadSessionList()
        if selectedSessionID == nil, let first = firstRecordedSessionID, session(first) != nil { selectedSessionID = first }
        StartupTrace.mark("restore-sessions-rebuilt")
        // A project on another host: what agents wrote while away is imported and the running sessions attached, before
        // anything that resumes the watches or re-syncs runs.
        if let hook = remoteAfterRestore { await hook() }
        // Every open path (launch, Open Folder, Recents, a remote project, a New Window) ends here.
        if await openFirstSessionIfNone() == nil { focusComposerIfSelectedIsBlank() }
        // Commits made while Alloy was closed: files the ledger still shows as changed may now equal HEAD.
        track { [weak self] in await self?.checkGitBaselines() }
    }

    /// A window that opened with no open session gets one, ready to type into: "Session 1", selected, composer focus requested and
    /// dormant, so nothing is spawned until the first prompt wakes it. Closed sessions do not count. Only `restore()` calls it, so
    /// closing the last session later leaves the empty state. A project on another host whose daemon runs no agents gets none: such a
    /// session could not start, and the sidebar already says why.
    @discardableResult
    func openFirstSessionIfNone() async -> Session? {
        guard sessions.isEmpty, !isShuttingDown, host.id == .local || remoteAgentsAvailable else { return nil }
        let s = await newSession(name: "Session 1", purpose: .coding, select: true, dormant: true)
        composerFocusRequest = s.id
        return s
    }

    /// A window that opens on a restored session nobody has prompted yet (an empty chat with the shortcut hints) puts the cursor in
    /// its composer, as the auto-created one does. A session with a conversation does not take focus. Open time only.
    private func focusComposerIfSelectedIsBlank() {
        guard let s = selectedSessionID.flatMap({ session($0) }), s.isTranscriptEmpty, !s.hasConversation, !s.hasTurn else { return }
        composerFocusRequest = s.id
    }

    /// Rebuilds the sessions the store records that this window does not show yet, dormant.
    /// With `select` false (a repo only listed, not shown) no session is selected, so no history is read; `restore()` selects
    /// `firstRecordedSessionID` later.
    func restoreRecordedSessions(select: Bool = true) {
        var renamedOnRestore = false
        for r in records where session(r.id) == nil && r.closedAt == nil {
            // A session found running on another host keeps its launch scopes from the first persist on, and answers an early tool call.
            if host.id != .local, let names = r.launchScopes {
                let scopes = Set(names.compactMap(MCPToolScope.init(recordName:)))
                if !scopes.isEmpty { remoteLaunchScopes[r.id] = scopes }
            }
            let s = restoredSession(from: r)
            // A name saved before "Alloy" was reserved.
            if Self.isReserved(r.name) {
                s.name = allowedName(r.name, for: r.id)
                s.transcript.appendNotice(kind: .commandOutput, text: Self.reservedNotice(for: s.name))
                renamedOnRestore = true
            }
            sessions.append(s)
            if firstRecordedSessionID == nil { firstRecordedSessionID = s.id }
            if select, selectedSessionID == nil { selectedSessionID = s.id }
        }
        refreshClosedSessions()
        if renamedOnRestore { persistSessions() }
    }
}

/// A session the user closed: still on disk, not in the sidebar.
public struct ClosedSession: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let closedAt: Date
    public let agentName: String
}

/// The question before closing a working session or deleting any session.
public struct SessionPrompt {
    public enum Kind: Sendable { case close, delete }
    public let kind: Kind
    public let name: String
    let respond: @MainActor (Bool) -> Void

    public var question: String { kind == .close ? "Close \u{201C}\(name)\u{201D}?" : "Delete \u{201C}\(name)\u{201D}?" }
    public var message: String {
        switch kind {
        case .close: "It is busy. Closing stops it and drops any queued messages. The conversation is kept: reopen it from Closed Sessions in the New Session menu."
        case .delete: "This can\u{2019}t be undone. Files it changed stay as they are."
        }
    }
    public var confirmTitle: String { kind == .close ? "Close" : "Delete" }
    @MainActor public func answer(_ go: Bool) { respond(go) }
}

/// A message about the user's work in one file (or none), for the UI to show.
public struct Notice: Equatable, Sendable {
    /// The project-relative path it is about, nil for a message about no one file.
    public var path: String?
    public var kind: NoticeKind
    public var text: String
    public init(path: String?, kind: NoticeKind, text: String) { self.path = path; self.kind = kind; self.text = text }
}

public enum PermissionMode: String, CaseIterable, Sendable {
    case default_ = "default", acceptEdits, plan, auto, dontAsk

    public var displayName: String {
        switch self {
        case .default_: "Default"
        case .acceptEdits: "Accept edits"
        case .plan: "Plan"
        case .auto: "Auto"
        case .dontAsk: "Don't ask"
        }
    }
}

public struct ImageAttachment: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var mediaType: String
    public var base64: String
    public var pixelSize: (Int, Int)?
    public var byteCount: Int

    public init(id: UUID = UUID(), mediaType: String, base64: String, pixelSize: (Int, Int)? = nil, byteCount: Int) {
        self.id = id; self.mediaType = mediaType; self.base64 = base64
        self.pixelSize = pixelSize; self.byteCount = byteCount
    }

    public static func == (a: ImageAttachment, b: ImageAttachment) -> Bool {
        a.id == b.id && a.mediaType == b.mediaType && a.byteCount == b.byteCount
    }
}

public struct OutgoingMessage: Sendable, Equatable {
    public var text: String
    public var images: [ImageAttachment]
    public var priority: Priority?
    /// Set for a message from another session or from Alloy: it shows as a session-message row and gets no
    /// "already read" block.
    var origin: SessionMessageOrigin?
    /// The id the message goes out under (the CLI echoes it); nil lets `send` pick one.
    var uuid: UUID?

    public init(text: String, images: [ImageAttachment] = [], priority: Priority? = nil) {
        self.text = text; self.images = images; self.priority = priority
    }

    init(text: String, priority: Priority?, origin: SessionMessageOrigin) {
        self.text = text; self.images = []; self.priority = priority; self.origin = origin
    }
}



/// A pending "show this place" for a table: the pane that asked and the UTF-8 offset of the wanted line's start.
public struct TableReveal: Equatable, Sendable {
    public var pane: PaneID
    public var offset: Int
    /// A data column to land on; nil resolves the column from `offset`.
    public var column: Int?
    public init(pane: PaneID, offset: Int, column: Int? = nil) { self.pane = pane; self.offset = offset; self.column = column }
}

/// Identifies one file-panel header instance among the ones that report a pane's width flags; a header keeps its owner for
/// its whole life.
public final class PaneFlagOwner {
    public init() {}
}
