import AlloyCLIProtocol
import AlloyCore
import Foundation
import MetalUI
import Observation

/// The window's root before and after a project is chosen: a chooser until `workspace` is set, then the app.
@MainActor @Observable
public final class LauncherModel {
    /// Every repo this window holds, in sidebar order. A single-project window has one; a chooser has none.
    public private(set) var repos: [OpenRepo] = [] { didSet { if !repos.isEmpty { everHadRepo = true } } }
    /// True once this window has held a repo (set for good). The entry point quits on a cancelled folder panel only before that.
    public private(set) var everHadRepo = false
    /// The repo the screen shows.
    public private(set) var current: OpenRepo?
    /// The title bar's repo menu is open. Switch to Repo… sets it.
    public var repoMenuOpen = false
    /// Runs the registry's Open… from the repo menu (set when the commands register).
    @ObservationIgnored var openFromRepoMenu: (@MainActor () -> Void)?
    /// The shown repo's workspace; nil in the chooser.
    public var workspace: Workspace? { current?.workspace }
    /// Why the last folder was refused; shown in an alert.
    public var message: String?
    /// A result worth an alert that is not a refused folder (the `alloy` command install); shown with its title.
    public var installNotice: (title: String, message: String)?
    /// Presents the open-folder panel (set by the entry point).
    public var chooseFolder: (@MainActor () -> Void)?
    /// Projects opened lately, newest first, listed on the chooser.
    public var recents: [RecentProject] = []
    /// Opens a recent project: a local one in this window, a remote one in a new Alloy (set by the entry point).
    public var openRecent: (@MainActor (RecentProject) -> Void)?
    /// A line shown on the chooser, for what the launch could not do.
    public var notice: String?
    /// The remote project this window is opening: while it connects, the chooser shows its progress with Cancel.
    public var remoteOpening: RemoteWindow?
    /// Runs when a shutdown has stopped every session, just before the quit or close is allowed.
    public var onShutdownComplete: (@MainActor () -> Void)?
    /// A remote window's connection: ended last, after the final saves went through it (and at once when the window
    /// closes before it had a project). Nil in a local window.
    public var disconnect: (@MainActor () async -> Void)?
    /// The folder on this Mac that "Save Copies to This Mac…" writes to (set by the entry point: the folder panel); nil for
    /// Cancel.
    public var chooseCopiesFolder: (@MainActor () async -> URL?)?
    /// The remote window's server-side pickers (save, open). They are windows of their own, so a shutdown closes them
    /// without a choice: none outlives its project window.
    public var remotePickers: [RemoteSavePanelController] = []

    /// Starts what a repo needs once it is shown (watchers, git, language servers); set by the entry point. Not called for a
    /// repo made with `init(workspace:)` or `adopt(_:)`, whose entry point starts its services itself.
    public var startServices: (@MainActor (Workspace) -> Void)?
    /// Runs after `show` has finished, so the saved repo set can follow the window.
    public var onRepoSetChanged: (@MainActor () -> Void)?
    /// How a repo's terminal store is made, on first use. Tests inject a scripted spawner.
    var makeTerminal: @MainActor (Workspace) -> TerminalPanelStore = TerminalPanelStore.forWindow
    private var currentObservers: [@MainActor (OpenRepo?) -> Void] = []

    /// What holds the keyboard in this window (`Workspace.focusedElement`); set by `installWindowShutdown`, which has the window.
    @ObservationIgnored var focusedElement: (@MainActor () -> AnyHashable?)?

    public init(workspace: Workspace? = nil) {
        if let workspace {
            let repo = makeRepo(workspace, isLive: true)
            repos = [repo]
            current = repo
        }
    }

    /// One settings copy per window: a save through `workspace` is applied to every other repo without writing again (the file
    /// is the same one). A hook already on the workspace still runs first.
    private func shareSettings(of workspace: Workspace) {
        let previous = workspace.onSettingsSaved
        workspace.onSettingsSaved = { [weak self, weak workspace] s in
            previous?(s)
            guard let self, let workspace else { return }
            for repo in repos where repo.workspace !== workspace && repo.workspace.settings != s {
                try? repo.workspace.adoptSavedSettings(s)
            }
        }
    }

    /// A scratch window whose first prompt makes its folder: the saved set follows, which changes only when the window also holds a
    /// repo of a real folder (see `repoSetToSave`). A hook already on the workspace still runs first.
    private func saveWhenScratchFolderIsCreated(_ workspace: Workspace) {
        let previous = workspace.onScratchFolderCreated
        workspace.onScratchFolderCreated = { [weak self] root in
            previous?(root)
            self?.onRepoSetChanged?()
        }
    }

    private func makeRepo(_ workspace: Workspace, isLive: Bool) -> OpenRepo {
        shareSettings(of: workspace)
        saveWhenScratchFolderIsCreated(workspace)
        workspace.focusedElement = { [weak self] in self?.focusedElement?() }
        return OpenRepo(workspace: workspace, isLive: isLive,
                 makeTerminal: { [weak self] in (self?.makeTerminal ?? TerminalPanelStore.forWindow)($0) })
    }

    /// Calls `observer` with the repo each time `current` changes (by `show` or `adopt`), and with nil when the last repo closes.
    public func addCurrentObserver(_ observer: @escaping @MainActor (OpenRepo?) -> Void) { currentObservers.append(observer) }

    private func notifyCurrentChanged(_ repo: OpenRepo?) { for observer in currentObservers { observer(repo) } }

    /// Makes `workspace` this window's only repo, already live: a remote window's project, or a scratch swap.
    public func adopt(_ workspace: Workspace) {
        let repo = makeRepo(workspace, isLive: true)
        repos = [repo]
        current = repo
        notifyCurrentChanged(repo)
    }

    /// Adds `workspace` as a dormant repo: its session list is read, nothing else starts until it is shown. A folder
    /// that is already open returns its repo.
    @discardableResult
    public func add(_ workspace: Workspace) -> OpenRepo {
        if let open = repo(forRoot: workspace.projectRoot) { return open }
        let repo = makeRepo(workspace, isLive: false)
        repos.append(repo)
        Task { await workspace.loadSessionList() }
        return repo
    }

    /// Shows `repo`: it becomes current at once; a repo shown for the first time starts its services and restores
    /// (opening the files queued on it, then `file`), one already live only opens them.
    public func show(_ repo: OpenRepo, opening file: String? = nil) async {
        // A repo that is not in this window, or is closing (stopping, its answers still being collected), is not shown.
        guard repos.contains(where: { $0 === repo }), repo !== closingRepo else { return }
        current = repo
        notifyCurrentChanged(repo)
        await bringUp(repo, opening: file)
        onRepoSetChanged?()
    }

    /// Choosing a session row of a repo that is not shown: the repo is shown first (its restore, which selects its first session,
    /// finishes), then the row is selected, so the choice is not overwritten and a never-shown repo loads that session's history.
    func select(session id: Session.ID, in repo: OpenRepo) async {
        await show(repo)
        guard current === repo else { return }
        repo.workspace.selectedSessionID = id
    }

    /// A session-row menu action of a repo that is not shown: the repo is shown first (so it is live, and its prompt shows in the
    /// window), then the action runs on its workspace.
    func perform(_ action: SessionRowAction, onSession id: Session.ID, in repo: OpenRepo) async {
        if current !== repo || !repo.isLive { await show(repo) }
        // The repo may have closed while it came up.
        guard current === repo, repos.contains(where: { $0 === repo }) else { return }
        let workspace = repo.workspace
        switch action {
        case .fork: _ = await workspace.fork(id, name: nil)
        case .rename: workspace.selectedSessionID = id   // the rename field lives in the row the switch replaced: the repo shows it selected
        case .close: workspace.requestClose(id)
        case .delete: workspace.requestDelete(id)
        }
    }

    /// Starts `repo` when it has not started (services, then restore) and opens its queued files and `file`, in that order.
    private func bringUp(_ repo: OpenRepo, opening file: String?) async {
        var files = repo.pendingFiles
        repo.pendingFiles = []
        if let file { files.append(file) }
        if !repo.isLive || repo.awaitingStart {
            repo.isLive = true
            repo.awaitingStart = false
            startServices?(repo.workspace)
            // A later open or show meanwhile waits on this task, so its file opens after the restored layout is in.
            let workspace = repo.workspace
            let task = Task { @MainActor in
                await workspace.restore(opening: files.first)
                for path in files.dropFirst() { await workspace.open(path) }
            }
            repo.restoring = task
            await task.value
            repo.restoring = nil
        } else {
            for path in files { await openFile(path, in: repo) }
        }
    }

    /// Opens `path` in a live repo, after its restore when one is still running.
    private func openFile(_ path: String, in repo: OpenRepo) async {
        await repo.restoring?.value
        // A close or quit that came meanwhile stopped the workspace: nothing opens in it.
        guard !repo.workspace.isShuttingDown, repos.contains(where: { $0 === repo }) else { return }
        await repo.workspace.open(path)
    }

    // MARK: Opening

    /// How the entry point decides what a path opens as: the root (and the file inside it) or the reason it was refused.
    public var resolveProject: (@MainActor (String) -> (choice: ProjectChoice, reason: String?))?
    /// Makes a workspace for a project folder without starting anything (set by the entry point).
    public var makeDormantWorkspace: (@MainActor (URL) -> Workspace?)?

    private static let refusal = "That folder can't be used as a project."

    /// Opens what ⌘O, Open Recent and Choose folder… picked, in this window, in the order given:
    /// a folder is added (or switched to when it is open); a file in an open repo opens there; a file outside every repo adds the project
    /// it belongs to. An unused Untitled window is replaced by the first new project. Only the last item is shown; a file of an earlier
    /// item opens when its repo is shown (queued while it is dormant). A refusal sets `message`.
    public func open(_ urls: [URL]) async {
        if let host = workspace?.host.id, host != .local { return }
        var items: [(repo: OpenRepo, file: String?)] = []
        for url in urls {
            var isDir: ObjCBool = false
            // host-local: the picked item is on this Mac's disk
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if url.hasDirectoryPath || (exists && isDir.boolValue) {
                if let open = repo(forRoot: url) { items.append((open, nil)); continue }
            } else if let inside = repo(containing: url) {
                items.append((inside, String(OpenRepo.key(url).dropFirst(inside.rootKey.count + 1))))
                continue
            }
            if let item = await resolveAndAdd(url) { items.append(item) }
        }
        guard let last = items.last else { return }
        for item in items.dropLast() {
            if item.repo.awaitingStart {
                await bringUp(item.repo, opening: item.file)
            } else if let file = item.file {
                if item.repo.isLive { await openFile(file, in: item.repo) } else { item.repo.pendingFiles.append(file) }
            }
        }
        await show(last.repo, opening: last.file)
    }

    /// The repo for a folder or file that no open repo holds: resolved, made dormant and added; or replacing an unused Untitled window.
    private func resolveAndAdd(_ url: URL) async -> (repo: OpenRepo, file: String?)? {
        guard let resolveProject, let makeDormantWorkspace else { message = Self.refusal; return nil }
        let picked = resolveProject(url.path)
        guard case .open(let root, let file) = picked.choice else { message = picked.reason ?? Self.refusal; return nil }
        if let open = repo(forRoot: root) { return (open, file) }
        guard let workspace = makeDormantWorkspace(root) else { message = Self.refusal; return nil }
        if repos.count == 1, let old = current?.workspace, old.isScratch, !old.hasScratchConversation, replaceScratch(with: workspace),
           let repo = current {
            repo.awaitingStart = true
            return (repo, file)
        }
        let repo = add(workspace)
        // A root that turned out to be open already keeps its own workspace; this one was never started.
        if repo.workspace !== workspace { await workspace.stopAll() }
        return (repo, file)
    }

    /// Adds every saved folder dormant, in order, and makes `current` the shown repo at once, without starting it (so the window's
    /// first frame already shows it). A folder the resolver refuses is skipped. Returns the repo to bring up with `show`; nil when
    /// none could be added.
    @discardableResult
    public func prepare(_ paths: [String], current path: String) -> OpenRepo? {
        var target: OpenRepo?
        for saved in paths {
            // host-local: a saved folder of this Mac
            var root = URL(fileURLWithPath: saved, isDirectory: true)
            if let resolveProject {
                guard case .open(let resolved, _) = resolveProject(saved).choice else { continue }
                root = resolved
            }
            let repo: OpenRepo
            if let open = self.repo(forRoot: root) {
                repo = open
            } else if let workspace = makeDormantWorkspace?(root) {
                repo = add(workspace)
            } else {
                continue
            }
            if saved == path { target = repo }
        }
        guard let shown = target ?? repos.first else { return nil }
        current = shown
        notifyCurrentChanged(shown)
        return shown
    }

    /// The launch with no argument: the saved set is prepared and `current` is brought up (it alone goes live).
    public func openSaved(_ paths: [String], current path: String) async {
        guard let shown = prepare(paths, current: path) else { return }
        await show(shown)
    }

    /// The repo set the settings keep: the real folders of this window in sidebar order, and the one shown. Nil while a shutdown runs
    /// (a quit leaves the saved set as it was), for a window with no real repo, and for a remote window. A window whose only repo is
    /// an Untitled folder (used or not) saves nothing: it records its Recent and leaves the saved set alone, so a New Window never
    /// replaces the main window's repos. A used Untitled folder is saved only beside a repo of a real folder. A repo being closed
    /// is left out.
    public func repoSetToSave() -> (projects: [String], current: String)? {
        guard !shuttingDown else { return nil }
        let local = repos.filter { $0 !== closingRepo && $0.workspace.host.id == .local }
        guard local.contains(where: { !$0.workspace.isScratch }) else { return nil }
        let real = local.filter { !$0.workspace.isScratch || $0.workspace.scratchFolderCreated }
        let shown = current.flatMap { c in real.first { $0 === c } } ?? real[0]
        return (real.map { $0.workspace.projectRoot.path }, shown.workspace.projectRoot.path)
    }

    /// The settings after the repo set changed, or nil when there is nothing to save (see `repoSetToSave`). Folders new to this
    /// window are added to the Recents; `recorded` holds the ones already added this run.
    public func settingsAfterRepoSetChange(_ settings: AlloySettings, recorded: inout Set<String>) -> AlloySettings? {
        guard let saved = repoSetToSave() else { return nil }
        var next = settings
        for path in saved.projects where recorded.insert(path).inserted { next.recordRecent(RecentProject(local: path)) }
        next.openProjects = saved.projects
        next.lastProjectPath = saved.current
        return next
    }

    /// True once a repo of this window has made its Untitled folder on disk (so its lock file must stay).
    public var holdsCreatedScratchFolder: Bool { repos.contains { $0.workspace.isScratch && $0.workspace.scratchFolderCreated } }

    /// Adds the project of a file saved outside every repo. Not while a close or quit is collecting answers: the window must not
    /// switch (and start a repo) just before the stop.
    public func openOutsideProject(_ url: URL) {
        guard acceptsOpens else { return }
        Task { @MainActor in await open([url]) }
    }

    /// Whether a shutdown (window close or quit) is running; the `alloy` command's responder reports it in its pong.
    public var isShuttingDown: Bool { shuttingDown }

    /// False while a quit or a Close Repo is collecting answers (an alert is open, Untitled tabs are being asked about, remote saves
    /// are being checked) or a shutdown runs: nothing may add or switch repos then. The same guard as `requestClose`.
    private var acceptsOpens: Bool {
        !shuttingDown && closingRepo == nil && quitPrompt == nil && unsavedPrompt == nil && !askingAboutUntitled && !checkingRemoteSaves
    }

    /// What the system delivered to the running Alloy (Finder's Open With, the Dock, `open -a Alloy <folder>`): file URL strings. A folder
    /// is added to this window (or switched to when open), a file opens in its repo or adds its project; non-file URLs and paths that
    /// don't exist are ignored, as is the whole batch during a quit or a Close Repo.
    public func openFromSystem(_ strings: [String]) async {
        guard acceptsOpens else { return }
        let urls = strings.compactMap(URL.init(string:)).filter {
            // host-local: the system hands over paths on this Mac
            $0.isFileURL && FileManager.default.fileExists(atPath: $0.path)
        }
        guard !urls.isEmpty else { return }
        await open(urls)
    }

    /// Whether this process answers the `alloy` command now: not shutting down, and either launched as a main window or holding a
    /// real local project (a New Window that opened a folder has become a project window, which saves the repo set). Remote windows
    /// never answer; the caller checks that.
    public func answersCLI(launchedAsMain: Bool) -> Bool {
        !shuttingDown && (launchedAsMain || repoSetToSave() != nil)
    }

    /// The reason `openFromCLI` gives when `acceptsOpens` is false (a quit, a Close Repo, an Untitled or save question is open).
    public static let cliBusyMessage = "Alloy is busy closing or quitting"

    /// What the `alloy` command asked for, in order: each existing path goes through `open` like ⌘O does; a file with a line is then
    /// revealed (`Workspace.open(_:revealLine:)`), with a column the caret is placed there (an empty selection, clamped to the
    /// document; the column counts characters). Paths that do not exist are skipped (the command already reported them). Refused
    /// with `cliBusyMessage` whenever `acceptsOpens` is false. An empty request opens nothing and is `.opened`.
    public func openFromCLI(_ request: CLIOpenRequest) async -> CLIOpenOutcome {
        guard acceptsOpens else { return .refused(Self.cliBusyMessage) }
        var attempted = false, opened = false, failed = false
        for item in request.items {
            // The window may have started to close while an earlier item was opening.
            guard acceptsOpens else { return .refused(Self.cliBusyMessage) }
            var isDir: ObjCBool = false
            // host-local: the command's paths are on this Mac
            guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDir) else { continue }
            attempted = true
            // host-local: the command's paths are on this Mac
            let url = URL(fileURLWithPath: item.path, isDirectory: isDir.boolValue)
            await open([url])
            guard let repo = isDir.boolValue ? repo(forRoot: url) : repo(containing: url) else { failed = true; continue }
            opened = true
            // A position below 1 is dropped (and a column without a line), so no arithmetic below can trap.
            guard !isDir.boolValue, let line = item.line, line >= 1, repo.isLive else { continue }
            let relative = String(OpenRepo.key(url).dropFirst(repo.rootKey.count + 1))
            let workspace = repo.workspace
            guard let column = item.column, column >= 1 else {
                await workspace.open(relative, revealLine: line)
                continue
            }
            await workspace.open(relative, selecting: { snap in
                // The same line rule as `revealLine`: the empty row after a final newline is not a line of the file.
                let last = snap.lineCount > 1 && snap.lineRange(snap.lineCount - 1).isEmpty ? snap.lineCount - 2 : snap.lineCount - 1
                let range = snap.lineRange(max(0, min(line - 1, last)))
                var offset = range.lowerBound
                for ch in snap.text(in: range).prefix(max(0, column - 1)) { offset += ch.utf8.count }
                return offset..<offset
            })
        }
        // Some path that exists was refused (the window says why; the rest have opened): the command must not report success.
        if attempted && (failed || !opened) { return .refused(message ?? "Alloy couldn't open that") }
        return .opened
    }

    public func repo(forRoot url: URL) -> OpenRepo? {
        let key = OpenRepo.key(url)
        return repos.first { $0.rootKey == key }
    }

    /// The repo whose folder holds `fileURL`; the deepest folder wins when repos nest.
    public func repo(containing fileURL: URL) -> OpenRepo? {
        let path = OpenRepo.key(fileURL)
        return repos.filter { path == $0.rootKey || path.hasPrefix($0.rootKey + "/") }
            .max { $0.rootKey.count < $1.rootKey.count }
    }

    /// Gives this window `new` as its project when that throws nothing away: the chooser has no workspace to lose, and a scratch
    /// window with no message is stopped (nothing of it was made). A scratch window that holds a conversation, a prompt whose folder
    /// could not be made included, or a project window is left as it is and this returns false, so the caller opens a new window.
    /// Decided here, on the main actor, right before the swap, so a prompt sent while the project was being made is not lost.
    @discardableResult
    public func replaceScratch(with new: Workspace) -> Bool {
        let old = workspace
        if let old, !old.isScratch || old.hasScratchConversation { return false }
        adopt(new)
        if let old { Task { await old.stopAll() } }
        return true
    }

    /// Whether a shutdown (window close or quit) is already running.
    private var shuttingDown = false
    /// Every close or quit reply waiting on the running shutdown; all are called when it finishes.
    private var pendingReplies: [@MainActor (Bool) -> Void] = []

    /// Answers a close or quit request. With sessions to stop it replies `.later`, awaits
    /// `workspace.saveAll()` (unsaved typing reaches disk) and then `workspace.stopAll()` (every `claude` exits first), then calls `reply(true)`.
    public func shutdownRequested(reply: @escaping @MainActor (Bool) -> Void) -> CloseRequestReply {
        guard let workspace else {
            guard let disconnect else { return .now }
            // A remote window still connecting: end the connection, then go.
            pendingReplies.append(reply)
            guard !shuttingDown else { return .later }
            shuttingDown = true
            Task { @MainActor [weak self] in
                await disconnect()
                guard let self else { return }
                let replies = pendingReplies
                pendingReplies = []
                shuttingDown = false
                for r in replies { r(true) }
            }
            return .later
        }
        pendingReplies.append(reply)
        guard !shuttingDown else { return .later }
        // A quit replaces an open Close Repo alert: its busy terminals are counted in the quit's own alert.
        if closeRepoPrompt != nil { closeRepoPrompt = nil; closingRepo = nil }
        queuedCloses = []
        // One alert covers every request that arrives while it is open.
        guard quitPrompt == nil, unsavedPrompt == nil, !askingAboutUntitled, !checkingRemoteSaves else { return .later }
        // Untitled tabs with text ask first (Save… / Don't Save / Cancel), repo by repo in sidebar order and each in tab order,
        // without switching the window; a Cancel stops the quit. A dormant repo has none.
        let pending = liveRepos.map { ($0.workspace, $0.workspace.untitledKeysWithText()) }.filter { !$0.1.isEmpty }
        if !pending.isEmpty {
            askingAboutUntitled = true
            Task { @MainActor [weak self] in
                for (workspace, keys) in pending {
                    for key in keys {
                        guard await workspace.resolveUntitled(key) else {
                            self?.askingAboutUntitled = false
                            self?.refuseWaitingRequests()
                            return
                        }
                    }
                }
                self?.askingAboutUntitled = false
                self?.continueShutdown(workspace)
            }
            return .later
        }
        continueShutdown(workspace)
        return .later
    }

    /// The repos that are running (shown at least once), in sidebar order. A dormant repo started nothing and wrote nothing,
    /// so a quit or close leaves it alone.
    private var liveRepos: [OpenRepo] { repos.filter(\.isLive) }

    /// The repo whose workspace is asking about an Untitled tab; the alert reads its question from it.
    public var untitledPromptOwner: OpenRepo? { repos.first { $0.workspace.untitledPrompt != nil } }

    /// Sessions that are working or waiting on a permission, over the live repos (the update check waits on them).
    public var busySessionCount: Int {
        liveRepos.reduce(0) { total, repo in
            total + repo.workspace.sessions.filter { s in
                switch s.status { case .working, .awaitingPermission: true; default: false }
            }.count
        }
    }

    /// Terminals running a foreground process, over the live repos. A dormant repo has no terminal store, so it is not asked.
    public var busyTerminalCount: Int { liveRepos.reduce(0) { $0 + ($1.workspace.busyTerminalCount?() ?? 0) } }

    private static func terminalsText(_ busy: Int, action: String) -> String {
        busy == 1 ? "1 terminal is running a process. \(action) anyway?" : "\(busy) terminals are running a process. \(action) anyway?"
    }

    /// True while the Untitled tabs are being asked about, so a second request waits on the same answers.
    private var askingAboutUntitled = false

    /// The busy-terminal check, then the shutdown itself.
    private func continueShutdown(_ workspace: Workspace) {
        let busy = busyTerminalCount
        if busy > 0 {
            quitPrompt = Self.terminalsText(busy, action: "Quit")
            return
        }
        saveRemoteThenShutDown(workspace)
    }

    /// Replies `false` to every waiting close or quit request.
    private func refuseWaitingRequests() {
        let replies = pendingReplies
        pendingReplies = []
        for r in replies { r(false) }
    }

    /// Non-nil while the busy-terminal alert is showing; its text is the alert message.
    public private(set) var quitPrompt: String?

    /// The alert's answer. Quit runs the normal shutdown; Cancel refuses every waiting request and does nothing else.
    public func answerQuitPrompt(_ quit: Bool) {
        guard quitPrompt != nil else { return }
        quitPrompt = nil
        if quit, let workspace {
            saveRemoteThenShutDown(workspace)
        } else {
            refuseWaitingRequests()
        }
    }

    // MARK: Unsaved edits a remote window can't save

    /// Non-nil while the "can't be saved" alert shows: a remote window is closing with edits its server can't take now.
    public private(set) var unsavedPrompt: UnsavedPrompt?
    /// True while a remote window's closing saves run, so a second request waits on them.
    private var checkingRemoteSaves = false

    /// A remote window saves first and asks about what it couldn't save (read-only, or a save that threw), before anything
    /// stops. A local window goes straight to the shutdown, which saves as it always did.
    private func saveRemoteThenShutDown(_ workspace: Workspace) {
        guard case .remote(let alias) = workspace.host.id else { beginShutdown(liveRepos.map(\.workspace)); return }
        checkingRemoteSaves = true
        Task { @MainActor [weak self] in
            let unsaved = await workspace.saveForClosing()
            guard let self else { return }
            checkingRemoteSaves = false
            if unsaved.isEmpty { beginShutdown([workspace]) } else { unsavedPrompt = UnsavedPrompt(paths: unsaved, host: alias) }
        }
    }

    /// The alert's answer. Keep Window Open refuses every waiting request; Discard Changes closes without saving those files;
    /// Save Copies to This Mac… asks for a folder here, writes each buffer there, then closes without saving them to the
    /// server (Cancel in the folder panel keeps the window open; a copy that can't be written asks again, saying why).
    public func answerUnsavedPrompt(_ answer: UnsavedPrompt.Answer) {
        guard let prompt = unsavedPrompt, let workspace else { return }
        unsavedPrompt = nil
        switch answer {
        case .keepOpen:
            refuseWaitingRequests()
        case .discard:
            beginShutdown([workspace], skipping: Set(prompt.paths))
        case .saveCopies:
            checkingRemoteSaves = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { checkingRemoteSaves = false }
                guard let folder = await chooseCopiesFolder?() else { refuseWaitingRequests(); return }
                do {
                    try UnsavedPrompt.writeCopies(of: prompt.paths, from: workspace, to: folder)
                    beginShutdown([workspace], skipping: Set(prompt.paths))
                } catch {
                    var again = prompt
                    again.failure = "Couldn't save the copies to \(folder.lastPathComponent): \(error.localizedDescription)"
                    unsavedPrompt = again
                }
            }
        }
    }

    /// The alert went away without a button (a button's action has already run and cleared the prompt): Keep Window Open.
    public func unsavedPromptDismissed() {
        answerUnsavedPrompt(.keepOpen)
    }

    /// Saves, stops and settles one repo, as a quit does.
    private static func shutDown(_ workspace: Workspace, skipping discarded: Set<String> = []) async {
        await workspace.saveAll(skipping: discarded)
        await workspace.stopAll()
        // A tool result that arrived while the sessions stopped may have changed an open file.
        await workspace.settle()
        await workspace.saveAll(skipping: discarded)
        // Let the ledger write for those saves finish before the app is told it may quit.
        await workspace.settle()
    }

    private func beginShutdown(_ workspaces: [Workspace], skipping discarded: Set<String> = []) {
        shuttingDown = true
        for picker in remotePickers { picker.dismiss() }
        // A Close Repo already stopping its repo finishes first, so no repo is stopped twice at once.
        let closing = closeTask
        Task { @MainActor [weak self] in
            await closing?.value
            let workspaces = workspaces.filter { w in self?.repos.contains { $0.workspace === w } ?? true }
            // Every repo's sequence finishes before the app is told it may quit.
            let runs = workspaces.map { workspace in
                let restoring = self?.repos.first { $0.workspace === workspace }?.restoring
                return Task { @MainActor in
                    // A restore still running would start the server after the stop: it finishes first.
                    await restoring?.value
                    await Self.shutDown(workspace, skipping: discarded)
                }
            }
            for run in runs { await run.value }
            await self?.disconnect?()
            guard let self else { return }
            // Every session has stopped: a waiting update may now install as the app exits.
            onShutdownComplete?()
            let replies = pendingReplies
            pendingReplies = []
            shuttingDown = false
            for r in replies { r(true) }
        }
    }

    // MARK: Close Repo

    /// The alert asking whether to close a repo that has terminals running a process.
    public struct CloseRepoPrompt: Equatable, Sendable {
        public let title: String
        public let message: String
    }

    /// Non-nil while the "Close anyway?" alert shows.
    public private(set) var closeRepoPrompt: CloseRepoPrompt?
    /// The repo being closed, from the request until it is gone or the user cancelled.
    private var closingRepo: OpenRepo?

    /// Closes `repo` from the window: its Untitled tabs ask first, then its busy terminals; then it saves and stops (when it
    /// was running) and goes. A remote window has one repo and no Close Repo. A request while another repo is closing waits its turn.
    public func requestClose(_ repo: OpenRepo) {
        guard !shuttingDown, quitPrompt == nil, unsavedPrompt == nil, !askingAboutUntitled,
              !checkingRemoteSaves, repos.contains(where: { $0 === repo }) else { return }
        if case .remote = repo.workspace.host.id { return }
        if let closing = closingRepo {
            if closing !== repo, !queuedCloses.contains(where: { $0 === repo }) { queuedCloses.append(repo) }
            return
        }
        closingRepo = repo
        Task { @MainActor [weak self] in
            if repo.isLive {
                for key in repo.workspace.untitledKeysWithText() {
                    guard await repo.workspace.resolveUntitled(key) else { self?.endClose(); return }
                    // A quit that began during the answer took over.
                    guard let self, !shuttingDown, quitPrompt == nil else { self?.abandonClose(); return }
                }
                let busy = repo.workspace.busyTerminalCount?() ?? 0
                if busy > 0, let self {
                    guard !shuttingDown, quitPrompt == nil else { abandonClose(); return }
                    closeRepoPrompt = CloseRepoPrompt(title: "Close \u{201C}\(repo.workspace.displayName)\u{201D}?",
                                                      message: Self.terminalsText(busy, action: "Close"))
                    return
                }
            }
            guard let self else { return }
            guard !shuttingDown, quitPrompt == nil else { abandonClose(); return }
            startClose(repo)
        }
    }

    /// Repos whose Close Repo was asked for while another was closing, in the order asked.
    private var queuedCloses: [OpenRepo] = []

    /// A close that ended (done, cancelled, or refused): the next queued one starts.
    private func endClose() {
        closingRepo = nil
        while closingRepo == nil, !queuedCloses.isEmpty { requestClose(queuedCloses.removeFirst()) }
    }

    /// A close that a quit pre-empted: it and the closes behind it are dropped.
    private func abandonClose() {
        queuedCloses = []
        closingRepo = nil
    }

    /// The close in flight (stopping the repo, removing it), which a quit waits for.
    private var closeTask: Task<Void, Never>?

    private func startClose(_ repo: OpenRepo) {
        closeTask = Task { @MainActor [weak self] in await self?.finishClose(repo) }
    }

    /// The alert's answer: Close goes on, Cancel keeps the repo.
    public func answerCloseRepoPrompt(_ close: Bool) {
        guard closeRepoPrompt != nil else { return }
        closeRepoPrompt = nil
        guard close, let repo = closingRepo else { endClose(); return }
        startClose(repo)
    }

    private func finishClose(_ repo: OpenRepo) async {
        defer { endClose() }
        // A quit already took every repo, this one included: it stops them, so the window just goes on quitting.
        guard !shuttingDown else { return }
        // A restore still running would start the server after the stop: it finishes first.
        await repo.restoring?.value
        // The repo that was shown moves to its neighbour first, so what is bound to the shown repo (the plugin host stops with its
        // workspace) is not stopped with it, and the switch shows at once, not after the stop.
        if current === repo, let index = repos.firstIndex(where: { $0 === repo }), repos.count > 1 {
            // The repo above it, or the one below when it was first. A quit that began meanwhile must not start a dormant one.
            let next = repos[index > 0 ? index - 1 : 1]
            if next.isLive || !shuttingDown { await show(next) } else { current = next; notifyCurrentChanged(next) }
        }
        if repo.isLive { await Self.shutDown(repo.workspace) }
        guard let index = repos.firstIndex(where: { $0 === repo }) else { return }
        repos.remove(at: index)
        if current === repo {
            if repos.isEmpty {
                current = nil
                notifyCurrentChanged(nil)
            } else {
                let next = repos[max(index - 1, 0)]
                current = next
                notifyCurrentChanged(next)
            }
        }
        onRepoSetChanged?()
    }
}

/// A remote window closing (or quitting) with edits it can't save to its server now: the alert's text, its answers, and
/// what "Save Copies to This Mac…" writes.
public struct UnsavedPrompt: Equatable, Sendable {
    public enum Answer: Sendable { case saveCopies, keepOpen, discard }

    /// The project-relative paths of the unsaved files, sorted.
    public var paths: [String]
    /// The server's name.
    public var host: String
    /// Why the last "Save Copies" failed, shown under the list.
    public var failure: String?

    public init(paths: [String], host: String, failure: String? = nil) { self.paths = paths; self.host = host; self.failure = failure }

    /// "N unsaved changes can't be saved to <host> right now."
    public var title: String {
        "\(paths.count) unsaved \(paths.count == 1 ? "change" : "changes") can't be saved to \(host) right now."
    }

    public var message: String {
        let list = paths.count <= 8 ? paths.joined(separator: "\n") : (paths.prefix(7) + ["and \(paths.count - 7) more"]).joined(separator: "\n")
        return failure.map { "\(list)\n\n\($0)" } ?? list
    }

    /// Writes each path's buffer to `folder/<path>` on this Mac (the project's folders made as needed). A name that is taken
    /// there gets " 2", " 3"… before its extension, as the Finder does, so no file on this Mac is overwritten. Throws on
    /// the first copy that can't be written.
    @MainActor
    static func writeCopies(of paths: [String], from workspace: Workspace, to folder: URL) throws {
        for path in paths {
            guard let text = workspace.document(path)?.buffer.snapshot().text else { continue }
            // host-local: the copies go to a folder the user picked on this Mac, never to the project's host
            let wanted = folder.appendingPathComponent(path)
            // host-local: as above (the copy's folder on this Mac)
            try FileManager.default.createDirectory(at: wanted.deletingLastPathComponent(), withIntermediateDirectories: true)
            var target = wanted, n = 1
            // host-local: as above (a free name on this Mac)
            while FileManager.default.fileExists(atPath: target.path) {
                n += 1
                let ext = wanted.pathExtension, base = wanted.deletingPathExtension().lastPathComponent
                // host-local: as above
                target = wanted.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            }
            // host-local: as above (never over an existing file)
            try Data(text.utf8).write(to: target, options: [.withoutOverwriting])
        }
    }
}

/// Closing the window stops every session before the window goes. The Settings window goes first, so the app, with
/// no window left, quits.
@MainActor
public func installWindowShutdown(on window: Window, model: LauncherModel, settings: SettingsWindowController? = nil) {
    model.focusedElement = { [weak window] in window?.focusedElement }
    window.onCloseRequest = { [weak window] in
        model.shutdownRequested {
            if $0 { settings?.close() }
            window?.replyToCloseRequest($0)
        }
    }
}

/// The Untitled alert's title: a tab in a repo that is not shown names its repo.
@MainActor
private func untitledQuestion(_ model: LauncherModel) -> String {
    guard let owner = model.untitledPromptOwner else { return UntitledPrompt.question(for: "") }
    return UntitledPrompt.question(for: owner.workspace.untitledPrompt?.title ?? "",
                                   repo: owner === model.current ? nil : owner.workspace.displayName)
}

@MainActor
public func launcherRoot(model: LauncherModel, themes: ThemeController? = nil, updates: UpdateModel? = nil,
                         center: CommandCenter) -> some Element {
    VStack(spacing: 0) {
        if let repo = model.current {
            // One screen for the shown repo, keyed by it: its stores live on the repo, so a switch rebuilds the tree and loses nothing.
            AlloyScreen(repo: repo, themes: themes, updates: updates, center: center, launcher: model)
                .id("screen-\(repo.id)")
        } else {
            ChooseProjectView(model: model, updates: updates)
        }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background { WindowBackdropView(style: themes?.style ?? .defaults).equatable() }
    .alert("Quit Alloy?", isPresented: Binding(get: { model.quitPrompt != nil }, set: { if !$0 { model.answerQuitPrompt(false) } })) {
        Button("Quit") { model.answerQuitPrompt(true) }
            .accessibilityIdentifier("quit-terminal-confirm")
        Button("Cancel") { model.answerQuitPrompt(false) }
            .accessibilityIdentifier("quit-terminal-cancel")
    } message: {
        Text(verbatim: model.quitPrompt ?? "")
    }
    .alert(model.closeRepoPrompt?.title ?? "", isPresented: Binding(get: { model.closeRepoPrompt != nil },
                                                                     set: { if !$0 { model.answerCloseRepoPrompt(false) } })) {
        Button("Close") { model.answerCloseRepoPrompt(true) }
            .accessibilityIdentifier("close-repo-confirm")
        Button("Cancel", role: .cancel) { model.answerCloseRepoPrompt(false) }
            .accessibilityIdentifier("close-repo-cancel")
    } message: {
        Text(verbatim: model.closeRepoPrompt?.message ?? "")
    }
    // "Keep Window Open" is the default (the first plain button); none is destructive, so Return keeps the window.
    .alert(model.unsavedPrompt?.title ?? "", isPresented: Binding(get: { model.unsavedPrompt != nil },
                                                                 set: { if !$0 { model.unsavedPromptDismissed() } })) {
        Button("Keep Window Open") { model.answerUnsavedPrompt(.keepOpen) }
            .accessibilityIdentifier("unsaved-keep-open")
        Button("Save Copies to This Mac\u{2026}") { model.answerUnsavedPrompt(.saveCopies) }
            .accessibilityIdentifier("unsaved-save-copies")
        Button("Discard Changes") { model.answerUnsavedPrompt(.discard) }
            .accessibilityIdentifier("unsaved-discard")
    } message: {
        Text(verbatim: model.unsavedPrompt?.message ?? "")
    }
    .alert(model.installNotice?.title ?? "", isPresented: Binding(get: { model.installNotice != nil }, set: { if !$0 { model.installNotice = nil } })) {
        Button("OK") { model.installNotice = nil }
            .accessibilityIdentifier("notice-ok")
    } message: {
        Text(verbatim: model.installNotice?.message ?? "")
    }
    // A refusal while a project shows (the chooser draws its own alert).
    .alert("Alloy can't use that folder", isPresented: Binding(get: { model.message != nil && model.current != nil },
                                                               set: { if !$0 { model.message = nil } })) {
        Button("OK") { model.message = nil }
            .accessibilityIdentifier("open-refused-ok")
    } message: {
        Text(verbatim: model.message ?? "")
    }
    .alert(model.workspace?.sessionPrompt?.question ?? "",
           isPresented: Binding(get: { model.workspace?.sessionPrompt != nil },
                                set: { if !$0 { model.workspace?.sessionPrompt?.answer(false) } })) {
        Button(model.workspace?.sessionPrompt?.confirmTitle ?? "OK",
               role: model.workspace?.sessionPrompt?.kind == .delete ? .destructive : nil) { model.workspace?.sessionPrompt?.answer(true) }
            .accessibilityIdentifier("session-prompt-confirm")
        Button("Cancel", role: .cancel) { model.workspace?.sessionPrompt?.answer(false) }
            .accessibilityIdentifier("session-prompt-cancel")
    } message: {
        Text(verbatim: model.workspace?.sessionPrompt?.message ?? "")
    }
    .alert(untitledQuestion(model),
           isPresented: Binding(get: { model.untitledPromptOwner != nil },
                                set: { if !$0 { model.untitledPromptOwner?.workspace.untitledPrompt?.answer(.cancel) } })) {
        Button("Save\u{2026}") { model.untitledPromptOwner?.workspace.untitledPrompt?.answer(.save) }
            .accessibilityIdentifier("untitled-save")
        Button("Don't Save") { model.untitledPromptOwner?.workspace.untitledPrompt?.answer(.discard) }
            .accessibilityIdentifier("untitled-discard")
        Button("Cancel", role: .cancel) { model.untitledPromptOwner?.workspace.untitledPrompt?.answer(.cancel) }
            .accessibilityIdentifier("untitled-cancel")
    } message: {
        Text(verbatim: UntitledPrompt.message)
    }
}

struct ChooseProjectView: Component {
    let model: LauncherModel
    /// A waiting update shows here too (its banner and release notes), so it is not hidden until a project opens.
    var updates: UpdateModel?

    var content: some ElementGroup {
        let model = model
        ZStack {
            VStack(spacing: 0) {
                if let updates {
                    UpdateBanner(model: updates).equatable()
                }
                chooser(model)
            }
            if let updates { UpdateNotesOverlay(model: updates) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The folder's name, whichever machine it is on.
    static func title(of recent: RecentProject) -> String {
        let path = recent.remote?.path ?? recent.local ?? ""
        let name = (path as NSString).lastPathComponent
        // A scratch folder that was used: "Untitled (<date>)", so its conversation can be found again.
        if recent.remote == nil, let scratch = ScratchFolder.displayTitle(forFolderName: name) { return scratch }
        return name.isEmpty ? path : name
    }

    /// Where it is: the path, with the server's name in front for a remote one.
    static func detail(of recent: RecentProject) -> String {
        if let remote = recent.remote { return "\(remote.alias):\(remote.path)" }
        return recent.local ?? ""
    }

    @ElementBuilder
    private func chooser(_ model: LauncherModel) -> some ElementGroup {
        VStack(spacing: Pixels(12)) {
            Text("Choose a project folder to open in Alloy.").font(size: 14)
            Button("Choose folder…") { model.chooseFolder?() }
                .accessibilityIdentifier("choose-folder")
            if let remote = model.remoteOpening, let progress = remote.openProgress {
                Text(verbatim: progress).font(size: 12).foregroundColor(.mutedInk).accessibilityIdentifier("chooser-remote-progress")
                Button("Cancel") { Task { await remote.close() } }
                    .accessibilityIdentifier("chooser-remote-cancel")
            } else if let notice = model.notice {
                Text(verbatim: notice).font(size: 12).foregroundColor(.mutedInk).accessibilityIdentifier("chooser-notice")
            }
            if !model.recents.isEmpty {
                Text("Recent").font(size: 12).foregroundColor(.mutedInk)
                VStack(alignment: .leading, spacing: Pixels(0)) {
                    ForEach(Array(model.recents.enumerated()), id: \.offset) { index, recent in
                        HStack(spacing: Pixels(8)) {
                            // A server project carries a server icon.
                            Image(systemName: recent.remote == nil ? "folder" : "server.rack").font(.system(size: 12))
                                .foregroundColor(.mutedInk).accessibilityHidden(true)
                            Text(verbatim: Self.title(of: recent)).font(size: 13).lineLimit(1)
                            Text(verbatim: Self.detail(of: recent)).font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Edges(top: Pixels(5), right: Pixels(10), bottom: Pixels(5), left: Pixels(10)))
                        .onTapGesture { model.openRecent?(recent) }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("recent-row-\(index)")
                    }
                }
                .frame(width: Pixels(420))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert("Alloy can't use that folder", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("Choose another folder…") { model.chooseFolder?() }
        } message: {
            Text(verbatim: model.message ?? "")
        }
    }
}
