import AlloyCore
import AlloyRemote
import AlloyTerminal
import Foundation
import MetalUI
import MetalUITerminal
import MetalUITerminalUI

/// A multi-line paste waiting for the user's answer in one pane.
struct PendingPaste: Equatable {
    let pane: UUID
    let text: String
    let lines: Int
    let modes: TerminalModes
}

/// The terminal panel's shell state. The layout itself lives in `Workspace.terminalLayout`; this holds what is not persisted
/// (focus) and the actions the panel and the menu share. `visible` reads a flag of its own on the workspace, so the island
/// row reruns when the panel appears or disappears, never when a tab changes.
@MainActor @Observable
final class TerminalPanelStore {
    @ObservationIgnored let workspace: Workspace
    /// True while a terminal pane has keyboard focus. Set by the pane's focus change, not by keys.
    var hasFocus = false
    /// The panes whose view reports keyboard focus; `hasFocus` is true while it is not empty. Ordering-proof: a blur
    /// arriving after the layout already moved its focused pane (a split) still clears that pane's mark.
    @ObservationIgnored private var focusedPanes: Set<MountedPane> = []

    /// One mounted view of a pane. A remount of the same pane is a different view, so the old one disappearing after the
    /// new one took the keyboard does not clear the mark.
    private struct MountedPane: Hashable { var pane: UUID; var view: UUID }

    /// Per-pane transient state. Plain storage plus one observed `revision`, bumped only when a value changes, so repeating
    /// a title (or spamming alternating ones inside one frame) costs at most one rerun.
    @ObservationIgnored private var titles: [UUID: String] = [:]
    @ObservationIgnored private var states: [UUID: TerminalPaneState] = [:]
    private(set) var revision = 0
    /// Called by `restart(_:)`; the manager's restart is installed by the owning store. Nothing restarts on its own.
    @ObservationIgnored var onRestart: ((UUID) -> Void)?
    @ObservationIgnored lazy var splitStore = UIStateSplitStore(workspace: workspace)
    /// TEST SEAM: sees the bytes `sendInput` delivers to a shell, after the offline gate. Nothing in the app sets it.
    @ObservationIgnored var inputObserver: (([UInt8]) -> Void)?
    /// The last notice per pane (spawn failure, fallback cwd); no view reads it yet.
    @ObservationIgnored private var notices: [UUID: String] = [:]

    /// Owns the shells of this window. Nil on a store that did not become the hooks owner, and on one that refused its
    /// spawner (`refusal`).
    @ObservationIgnored private(set) var manager: TerminalManager?
    /// Why this window has no shells, read live (the panel follows it): a project on another host with a spawner that is not
    /// `HostRoutedPtySpawning` (its shells would run on this Mac), or whose daemon has no ptys (`Workspace.remoteTerminalsOff`, the
    /// one flag; the spawner's own feature list agrees with it). Nothing is spawned while it is set; the panel shows this instead.
    var refusal: String? {
        guard workspace.host.id != .local else { return nil }
        if !spawnerIsHostRouted { return Self.remoteRefusal }
        if workspace.remoteTerminalsOff || remote.map({ !$0.features.contains("pty") }) == true { return RemoteGating.laterUpdate }
        return nil
    }
    @ObservationIgnored private let spawnerIsHostRouted: Bool

    static let remoteRefusal = "Terminals aren't available for remote projects yet."

    /// The remote spawner of this window's shells (nil for a local project). Its shells run on the server and outlive the window.
    @ObservationIgnored private let remote: RemotePtySpawner?
    /// The remote spawner's tracker; nil for a local window (tests).
    var remoteTracker: RemotePtyTracker? { remote?.tracker }
    /// The server's ptys of this project are known (listed): panes may spawn. The listing retries while the link is down, until
    /// the window stops (its stop hook cancels `remoteSync`).
    @ObservationIgnored private var remoteListed = false
    @ObservationIgnored private var remoteSync: Task<Void, Never>?
    /// The window stopped: nothing is listed, adopted or spawned any more.
    @ObservationIgnored private var remoteStopped = false

    init(workspace: Workspace, spawner: any PtySpawner,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         graceBeforeKill: Duration = .seconds(1)) {
        self.workspace = workspace
        let remote = spawner as? RemotePtySpawner
        self.remote = remote
        // As `Workspace` refuses a local agent process for a remote project: no manager, so no shell can start. Fails
        // closed: only a spawner marked host-routed may serve a remote project, and a remote one only when the daemon has ptys.
        spawnerIsHostRouted = spawner is any HostRoutedPtySpawning
        // The window-level flag (plugin tasks read it) follows the refusal: a remote project's unrouted spawner is "terminals off" too.
        if workspace.host.id != .local, !spawnerIsHostRouted, !workspace.remoteTerminalsUnrouted { workspace.remoteTerminalsUnrouted = true }
        // AlloyScreen.init builds a store on every rebuild and State keeps only the first, so a later store must not
        // replace the hooks of the live one.
        if workspace.terminalHooksOwner == nil, refusal != nil {
            workspace.terminalHooksOwner = self
            workspace.onTerminalHidden = { [weak self] in self?.hasFocus = false }
        } else if workspace.terminalHooksOwner == nil {
            workspace.terminalHooksOwner = self
            let host = workspace.host
            // A remote shell's environment is the server's: its login shell, never this Mac's environment or home.
            let environment = remote.map { ["SHELL": $0.host.loginShell ?? "/bin/zsh"] } ?? environment
            let tracker = remote?.tracker
            // Kills that did not get through are kept in the window's saved state (see `Workspace.terminalPendingKills`).
            // Input over a handle's cap is dropped (one write too large for it, or a backlog behind a slow link): the window says so.
            tracker?.observeDroppedInput { [weak workspace] in
                Task { @MainActor in
                    guard let workspace else { return }
                    workspace.reportTerminalNotice("Input over 1 MiB was not sent to \(workspace.remoteHostAlias ?? "the server"): a terminal takes at most that much at once.")
                }
            }
            tracker?.observeKills { [weak workspace] stream, pending in
                Task { @MainActor in
                    guard let workspace else { return }
                    if pending {
                        guard !workspace.terminalPendingKills.contains(stream) else { return }
                        workspace.terminalPendingKills.append(stream)
                        let over = workspace.terminalPendingKills.count - UIState.pendingKillLimit
                        if over > 0 { workspace.terminalPendingKills.removeFirst(over) }
                    } else {
                        workspace.terminalPendingKills.removeAll { $0 == stream }
                    }
                }
            }
            let manager = TerminalManager(
                spawner: spawner, fs: host.fs, settings: { [weak workspace] in workspace?.settings.terminal ?? TerminalSettings() },
                projectRoot: workspace.projectRoot.path, environment: environment,
                // host-local: guarded by host.id == .local (a project on another host takes the host branch)
                home: host.id == .local ? NSHomeDirectory() : host.processes.home.path, graceBeforeKill: graceBeforeKill,
                delegate: .init(
                    title: { [weak self] pane, title in self?.setTitle(title, for: pane) },
                    workingDirectory: { [weak self] pane, path in self?.setWorkingDirectory(path, for: pane) },
                    exited: { [weak self] pane, status in self?.markExited(pane, status: status) },
                    notice: { [weak self] pane, text in self?.setNotice(text, for: pane) },
                    spawned: { [weak self] _ in self?.revision &+= 1 },
                    willSpawn: { pane in tracker?.currentPane = pane }))
            self.manager = manager
            // A remote window's shells survive its close, so there is nothing to confirm on quit.
            if remote == nil { workspace.busyTerminalCount = { manager.busyPanes().count } }
            workspace.onTerminalHidden = { [weak self] in self?.focusedPanes = []; self?.hasFocus = false; self?.dropFocusRequest() }
            workspace.onTerminalFocusRequested = { [weak self] in self?.requestTerminalFocus() }
            workspace.terminalFocusActions = TerminalFocusActions(
                isFocused: { [weak self] in self.map { $0.workspace.mode == .code && $0.hasFocus } ?? false },
                closeTab: { [weak self] in self?.closeFocusedPane() },
                cycleTab: { [weak self] step in self?.cycleTab(step) },
                newTab: { [weak self] in self?.newTab() },
                copy: { [weak self] in self?.copySelection() },
                selectAll: { [weak self] in self?.selectAll() },
                openFind: { [weak self] in self?.openFind() },
                clearScrollback: { [weak self] in self?.clearScrollback() })
            workspace.onTerminalLayoutChanged = { [weak self] layout in self?.spawn(layout) }
            workspace.runTerminalTask = { [weak self] title, line in self?.runTask(title: title, line: line) }
            // Local: the shells end with the window. Remote: they live on the server; the window only lets go of them.
            if remote == nil {
                workspace.addStopHook { await manager.shutdown() }
            } else {
                workspace.addStopHook { [weak self] in
                    self?.remoteStopped = true
                    self?.remoteSync?.cancel()
                    self?.remoteSync = nil
                    manager.detach()
                }
                if workspace.uiStateRestored { startRemoteSync() } else { workspace.onUIStateRestored = { [weak self] in self?.startRemoteSync() } }
            }
            onRestart = { [weak self] pane in
                guard let self else { return }
                manager.restart(pane, cwd: self.lastCwd(of: pane))
            }
        }
    }

    private func lastCwd(of pane: UUID) -> String {
        for tab in workspace.terminalLayout.tabs { if let cwd = tab.panes[pane]?.lastCwd { return cwd } }
        return workspace.terminalDefaultCwd
    }

    /// Spawns what the layout says needs a shell now, then records it as spawned.
    private func spawn(_ layout: TerminalLayout) {
        guard let manager else { return }
        let panes = layout.panesToSpawn()
        guard !panes.isEmpty else { return }
        // A remote window asks the server what it already runs before it starts anything (a restored pane reattaches).
        if remote != nil, !remoteListed { startRemoteSync(); return }
        var startup: [UUID: [UInt8]] = [:]
        for pane in panes { if let input = workspace.takeTerminalStartupInput(pane) { startup[pane] = Array(input.utf8) } }
        manager.spawnIfNeeded(panes.map { (id: $0, cwd: lastCwd(of: $0)) }, startupInput: startup)
        for pane in panes { workspace.terminalLayout.markSpawned(pane) }
    }

    // MARK: Remote shells

    /// Once the saved layout is in: lists the server's ptys of this project, then spawns what the layout needs. One run at a time.
    private func startRemoteSync() {
        guard let remote, !remoteStopped, remoteSync == nil, workspace.uiStateRestored else { return }
        let host = remote.host, root = workspace.projectRoot
        // The task holds the store only weakly, and only between attempts: a window that is gone is not kept alive by it.
        remoteSync = Task { [weak self] in
            var delay = Duration.milliseconds(500)
            while !Task.isCancelled {
                if let infos = try? await host.ptyList(root: root) {
                    guard !Task.isCancelled, let self else { return }
                    self.remoteSync = nil
                    self.adoptRemote(infos)
                    return
                }
                // The link is down (or busy): the shells are not known yet, so none is started and none is duplicated.
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, .seconds(5))
                if self == nil { return }
            }
        }
    }

    /// A pane of the layout whose pty the server has reattaches (at its spawn). A running pty no pane of this Mac's layout owns
    /// (another Mac's, or a layout that was lost) becomes a tab. An ended one nobody shows is acknowledged and dropped.
    private func adoptRemote(_ infos: [HostRPC.PtyInfo]) {
        guard let remote else { return }
        let inLayout = Set(workspace.terminalLayout.tabs.flatMap { $0.tree.paneIDs })
        // Shells this window closed but could not hang up are killed now, not adopted as tabs; one the server no longer lists is done.
        let pending = Set(workspace.terminalPendingKills)
        workspace.terminalPendingKills.removeAll { id in !infos.contains { $0.streamID == id } }
        let doomed = infos.filter { pending.contains($0.streamID) && !inLayout.contains($0.paneID) }
        for info in doomed where info.running { Task { await killPending(info.streamID) } }
        var attach = infos.filter { inLayout.contains($0.paneID) }
        let orphans = infos.filter { !inLayout.contains($0.paneID) && $0.running && !pending.contains($0.streamID) }.sorted { $0.processID < $1.processID }
        for ended in infos where !inLayout.contains(ended.paneID) && !ended.running { dropEnded(ended) }
        attach += orphans
        remote.tracker.record(attach)
        remoteListed = true
        if orphans.isEmpty {
            spawn(workspace.terminalLayout)
            return
        }
        var layout = workspace.terminalLayout
        let (active, visible) = (layout.activeTab, layout.visible)
        for info in orphans { layout.addTab(cwd: workspace.terminalDefaultCwd, paneID: info.paneID) }
        // Adopting never takes over what the user was looking at.
        if let active { layout.selectTab(active) }
        layout.visible = visible
        workspace.terminalLayout = layout
        spawn(workspace.terminalLayout)
    }

    /// One try at killing the shell of `stream` (a pending kill): done when the daemon answers or no longer has it.
    private func killPending(_ stream: UUID) async {
        guard let remote else { return }
        do {
            try await remote.host.ptySignal(streamID: stream, signal: .kill)
        } catch let error as NSError where error.domain == "AlloyRemote" && error.code == HostRPC.ErrorCode.unknownStream.rawValue {
        } catch { return }
        workspace.terminalPendingKills.removeAll { $0 == stream }
    }

    /// The link is back (a reconnect, or "Reopen here"): the kills that never got through are tried again.
    func retryPendingKills() async {
        guard remote != nil, !remoteStopped else { return }
        for stream in workspace.terminalPendingKills { await killPending(stream) }
    }

    /// Attaches live to an ended pty (no replay of its ring: the output is not wanted) and acknowledges through its end item, so the
    /// server forgets it, then lets go.
    private func dropEnded(_ info: HostRPC.PtyInfo) {
        guard let remote else { return }
        let host = remote.host, root = remote.root
        Task {
            guard let stream = try? await host.attachStream(id: info.streamID, epoch: info.epoch, kind: .pty, root: root, after: nil) else { return }
            await stream.acknowledge()
            stream.close()
        }
    }

    /// A plugin task: Code mode, the panel shown, a new tab titled `title` whose shell is typed `line` once it runs.
    private func runTask(title: String, line: String) {
        let pane = UUID()
        var layout = workspace.terminalLayout
        layout.addTab(cwd: workspace.terminalDefaultCwd, paneID: pane)
        workspace.queueTerminalStartupInput(pane, line + "\n")
        setTitle(title, for: pane)
        if workspace.mode != .code { workspace.setMode(.code) }
        workspace.terminalLayout = layout
    }

    func notice(of pane: UUID) -> String? { notices[pane] }

    /// The live source of a pane's session; nil without one (lazy restore, spawn failure, exited and retired).
    func snapshotSource(of pane: UUID) -> TerminalSnapshotSource? { manager?.snapshotSource(for: pane) }

    /// Bytes the terminal view encoded (keys, committed text, paste, focus reports) for the pty. An exited pane, or one
    /// without a session, takes nothing.
    func sendInput(_ pane: UUID, _ bytes: [UInt8]) {
        guard !bytes.isEmpty, paneState(pane) == .running else { return }
        // While the link is down (or another Mac has the project) the shell is out of reach: the keys are dropped, and the window's
        // banner says why.
        guard workspace.remoteReadOnlyReason == nil else { return }
        inputObserver?(bytes)
        manager?.write(pane, bytes)
    }

    // MARK: Paste confirm

    /// The multi-line paste awaiting an answer; one at a time.
    private(set) var pendingPaste: PendingPaste?

    /// `TerminalView`'s paste hook. False: MetalUI pastes as usual. True: handled, nothing is sent now (a confirm is pending,
    /// the first one stays if another paste arrives meanwhile).
    func pasteFromClipboard(_ pane: UUID, _ text: String, modes: TerminalModes) -> Bool {
        guard TerminalPasteGuard.needsConfirm(text, modes: modes, enabled: workspace.settings.terminal.confirmMultilinePaste)
        else { return false }
        if pendingPaste == nil {
            pendingPaste = PendingPaste(pane: pane, text: text, lines: TerminalPasteGuard.lineCount(text), modes: modes)
        }
        return true
    }

    func confirmPaste(dontAskAgain: Bool) {
        guard let pending = pendingPaste else { return }
        pendingPaste = nil
        terminalFocusToken &+= 1
        sendInput(pending.pane, TerminalEncoder.encodePaste(pending.text, modes: pending.modes))
        if dontAskAgain {
            var s = workspace.settings
            s.terminal.confirmMultilinePaste = false
            try? workspace.updateSettings(s)
        }
    }

    func cancelPaste() {
        guard pendingPaste != nil else { return }
        pendingPaste = nil
        terminalFocusToken &+= 1
    }

    private func dropPendingPaste(of pane: UUID) {
        if pendingPaste?.pane == pane { pendingPaste = nil }
    }

    /// Opens a URL in the browser; `main.swift` sets `TerminalLinkHooks.openURL`, so tests never launch one.
    @ObservationIgnored var openURL: (URL) -> Void = { TerminalLinkHooks.openURL($0) }

    /// What the project's host said about paths the pointer passed over. The view asks synchronously, so an unseen path
    /// starts a lookup and reads as missing until it lands; a known one is served as is (stale after 2 s) while a
    /// refresh runs. Bounded: the oldest quarter goes when it passes 512 entries.
    private struct RemoteLink { var exists: Bool; var real: String; var at: Date }
    @ObservationIgnored private var remoteLinks: [String: RemoteLink] = [:]
    @ObservationIgnored private var remoteLookups: Set<String> = []

    private func remoteLink(_ path: String) -> RemoteLink? {
        let known = remoteLinks[path]
        if (known.map { Date().timeIntervalSince($0.at) >= 2 } ?? true), remoteLookups.insert(path).inserted {
            let fs = workspace.host.fs
            Task { [weak self] in
                let url = URL.hostPath(path)
                let kind = await fs.kind(url)
                let real = kind == .missing ? path : await fs.realpath(url).path
                guard let self else { return }
                self.remoteLinks[path] = RemoteLink(exists: kind != .missing, real: real, at: Date())
                self.remoteLookups.remove(path)
                if self.remoteLinks.count > 512 {
                    let drop = self.remoteLinks.sorted { $0.value.at < $1.value.at }.prefix(128).map(\.key)
                    for key in drop { self.remoteLinks[key] = nil }
                }
            }
        }
        return known
    }

    private func remoteFileExists(_ path: String) -> Bool {
        _ = remoteLink(workspace.projectRoot.path)   // its realpath is needed by the escape check
        return remoteLink(path)?.exists ?? false
    }

    /// The host's `realpath` of a path the link check already found; the path itself while unknown.
    private func remoteRealPath(_ path: String) -> String { remoteLink(path)?.real ?? path }

    /// A terminal link question: `.hover` gives the target under the cell, `.exit` nothing, `.activate` opens it.
    /// Paths resolve against the pane's cwd (OSC 7, else spawn), then the project root; only existing project files count.
    func linkQuery(_ pane: UUID, _ query: TerminalLinkQuery) -> TerminalLinkTarget? {
        guard query.phase != .exit else { return nil }
        let root = workspace.projectRoot.path
        let bases = [lastCwd(of: pane), root]
        let host = workspace.host
        let exists: (String) -> Bool = host.id == .local
            // host-local: guarded by host.id == .local (a project on another host takes the host branch)
            ? { FileManager.default.fileExists(atPath: $0) }
            : { [weak self] in self?.remoteFileExists($0) ?? false }
        let real: (String) -> String = host.id == .local
            // host-local: guarded by host.id == .local (a project on another host takes the host branch)
            ? { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            : { [weak self] in self?.remoteRealPath($0) ?? $0 }
        guard let target = TerminalLinkOpener.target(for: query, bases: bases, projectRoot: root, fileExists: exists, realPath: real)
        else { return nil }
        guard query.phase == .activate else { return target }
        switch TerminalLinkOpener.action(for: target.payload) {
        case .openFile(let path, let line)?:
            workspace.requestOpen(path, line: line, in: .group(workspace.codeLayout.focusedGroupID))
        case .openURL(let url)?:
            openURL(url)
        case nil:
            break
        }
        return nil
    }

    /// The window's clipboard, handed over by the focused pane's view (a command has no view to read it from).
    @ObservationIgnored var clipboard: Clipboard?

    /// The focused pane's screen actions; nil without a focused pane, a session, or while it has exited.
    var focusedScreen: TerminalScreen? {
        guard let pane = workspace.terminalLayout.active?.focusedPane, paneState(pane) == .running else { return nil }
        return manager?.screen(for: pane)
    }

    /// Copies the selection (trimmed plain text); no selection leaves the clipboard unchanged.
    func copySelection() {
        guard let screen = focusedScreen, let clipboard else { return }
        Task { @MainActor in
            if let text = await screen.selectedText(), !text.isEmpty { clipboard.write(text) }
        }
    }

    func selectAll() {
        guard let screen = focusedScreen else { return }
        Task { await screen.selectAll() }
    }

    func clearScrollback() {
        guard let screen = focusedScreen else { return }
        Task { await screen.clearScrollback() }
    }

    /// The pane whose find bar is open; nil when closed. Observed: only the pane views read it.
    private(set) var findPane: UUID?
    /// The bar's text. Read only by the bar's body, so typing reruns the bar and nothing else.
    var findQuery = ""
    var findStatus: FindStatus = .idle
    /// Bumped to put keyboard focus in the field (opening an already open bar).
    private(set) var findFocusToken = 0
    /// Bumped to hand keyboard focus back to the terminal.
    private(set) var terminalFocusToken = 0
    /// The pane a command just showed or opened: a terminal view that mounts after the request sees no token change, so it
    /// takes focus on appearing instead (`takeFocusOnAppear`). A remote shell starts only after the host answered.
    private var focusOnAppearPane: UUID?
    /// What held the keyboard when the request was made (`Workspace.focusedElement`).
    @ObservationIgnored private var focusAtRequest: AnyHashable?
    /// Watches the keyboard while the requested pane's shell is still starting.
    @ObservationIgnored private var focusWatch: Task<Void, Never>?

    /// A command showed the terminal or opened a tab: the focused pane takes keyboard focus, whether its view exists
    /// already (token) or mounts in the coming frame (appear).
    func requestTerminalFocus() {
        dropFocusRequest()
        focusOnAppearPane = workspace.terminalLayout.active?.focusedPane
        focusAtRequest = workspace.focusedElement?()
        terminalFocusToken &+= 1
        if let pane = focusOnAppearPane, snapshotSource(of: pane) == nil { watchFocus() }
    }

    func isFocusedPane(_ pane: UUID) -> Bool { workspace.terminalLayout.active?.focusedPane == pane }

    /// True once, for the pane `requestTerminalFocus` named, when its terminal view appears, unless the keyboard has moved
    /// to something else since: typing meant for a field must never reach a shell.
    func takeFocusOnAppear(_ pane: UUID) -> Bool {
        guard focusOnAppearPane == pane else { return false }
        defer { dropFocusRequest() }
        return !keyboardMoved
    }

    /// Something other than what had it at the request holds the keyboard. Nothing holding it is not a move.
    private var keyboardMoved: Bool {
        guard let now = workspace.focusedElement?() else { return false }
        return now != focusAtRequest
    }

    /// A shell can take a while to start (a remote one), and the keyboard can leave and come back meanwhile. The window does
    /// not report focus changes, so it is sampled, only until the request is answered or dropped.
    private func watchFocus() {
        focusWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                if keyboardMoved { dropFocusRequest() }
            }
        }
    }

    private func dropFocusRequest() {
        focusOnAppearPane = nil
        focusWatch?.cancel()
        focusWatch = nil
    }
    @ObservationIgnored private var findTask: Task<Void, Never>?
    @ObservationIgnored private var findIsFresh = true

    enum FindStatus: Equatable, Sendable { case idle, found, notFound }

    /// Opens the find bar of the focused pane; its field takes focus. No-op without a running focused pane.
    func openFind() {
        guard let pane = workspace.terminalLayout.active?.focusedPane, paneState(pane) == .running,
              manager?.screen(for: pane) != nil else { return }
        if findPane != pane { findQuery = ""; findStatus = .idle; findIsFresh = true }
        findPane = pane
        findFocusToken &+= 1
    }

    func setFindQuery(_ text: String) {
        guard text != findQuery else { return }
        findQuery = text
        findIsFresh = true
        findStatus = .idle
    }

    /// Selects the next (or previous) match in the bar's pane, wrapping; the returned task finishes when it has.
    @discardableResult
    func find(next: Bool) -> Task<Void, Never>? {
        guard let pane = findPane, paneState(pane) == .running, let screen = manager?.screen(for: pane) else { return nil }
        let needle = findQuery
        guard !needle.isEmpty else { findStatus = .idle; return nil }
        let inclusive = findIsFresh
        findIsFresh = false
        let previous = findTask
        let task = Task { @MainActor [weak self] in
            await previous?.value
            let match = await screen.find(needle, backwards: !next, inclusive: inclusive)
            guard let self, self.findPane == pane, self.findQuery == needle else { return }
            self.findStatus = match == nil ? .notFound : .found
        }
        findTask = task
        return task
    }

    /// Closes the bar, drops the highlight it made, and returns keyboard focus to the terminal.
    func closeFind() {
        guard let pane = findPane else { return }
        findPane = nil
        findStatus = .idle
        findTask = nil
        terminalFocusToken &+= 1
        if let screen = manager?.screen(for: pane) { Task { await screen.clearSelection() } }
    }

    /// The view's grid size, forwarded to the pty (coalesced by the session).
    func resizePane(_ pane: UUID, cols: Int, rows: Int) { manager?.resize(pane, cols: max(cols, 2), rows: max(rows, 1)) }

    /// The look of every pane: the shown theme's terminal tokens and the terminal settings. Read inside the panel body
    /// only, so a hidden panel never evaluates it.
    func appearance(themes: ThemeController?) -> TerminalAppearance {
        let shown = themes?.shownTheme
        return TerminalAppearance.make(colors: shown?.colors ?? [:], appearance: shown?.appearance ?? .dark,
                                       settings: workspace.settings.terminal)
    }

    private func setNotice(_ text: String, for pane: UUID) {
        guard notices[pane] != text else { return }
        notices[pane] = text
        revision &+= 1
    }

    private func setWorkingDirectory(_ path: String, for pane: UUID) {
        guard lastCwd(of: pane) != path else { return }
        workspace.terminalLayout.setCwd(path, for: pane)
    }

    static let titleLimit = 256

    /// The shell's name: the last path component of the configured shell, else `$SHELL`, else `zsh`.
    var shellName: String {
        let path = workspace.settings.terminal.shellPath ?? remote.map { $0.host.loginShell ?? "zsh" }
            ?? ProcessInfo.processInfo.environment["SHELL"] ?? "zsh"
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? "zsh" : name
    }

    func title(of pane: UUID) -> String { titles[pane] ?? shellName }

    func setTitle(_ title: String?, for pane: UUID) {
        let capped = title.map { String($0.prefix(Self.titleLimit)) }.flatMap { $0.isEmpty ? nil : $0 }
        guard titles[pane] != capped else { return }
        titles[pane] = capped
        revision &+= 1
    }

    func paneState(_ pane: UUID) -> TerminalPaneState { states[pane] ?? .running }

    func markExited(_ pane: UUID, status: Int32) {
        guard states[pane] != .exited(status) else { return }
        states[pane] = .exited(status)
        dropPendingPaste(of: pane)
        if findPane == pane { findPane = nil; findStatus = .idle }
        revision &+= 1
    }

    func restart(_ pane: UUID) {
        guard case .exited = paneState(pane) else { return }
        states[pane] = nil
        dropPendingPaste(of: pane)
        revision &+= 1
        onRestart?(pane)
    }

    /// One summary per tab: its title is its focused pane's, it shows as exited when that pane has.
    var tabSummaries: [TerminalTabSummary] {
        _ = revision
        return workspace.terminalLayout.tabs.map { tab in
            var exited = false
            if case .exited = paneState(tab.focusedPane) { exited = true }
            return TerminalTabSummary(id: tab.id, title: title(of: tab.focusedPane), exited: exited)
        }
    }

    /// Closes the active terminal tab; the last one hides the panel and returns focus to the editor.
    func closeActiveTab() {
        if let id = workspace.terminalLayout.activeTab { closeTab(id) }
    }

    /// ⌘W in the terminal: closes only the focused pane and hands the keyboard to its sibling. The last pane of a tab
    /// closes the tab (the last tab hides the panel).
    func closeFocusedPane() {
        guard let pane = workspace.terminalLayout.active?.focusedPane else { return }
        let hadFocus = hasFocus
        closePane(pane)
        if hadFocus, visible { requestTerminalFocus() }
    }

    /// Selects the neighbouring terminal tab, wrapping.
    func cycleTab(_ step: Int) {
        let layout = workspace.terminalLayout
        guard !layout.tabs.isEmpty else { return }
        let current = layout.activeTab.flatMap { id in layout.tabs.firstIndex { $0.id == id } } ?? (step > 0 ? -1 : 0)
        let count = layout.tabs.count
        let hadFocus = hasFocus
        mutate { $0.selectTab(at: ((current + step) % count + count) % count) }
        // The old tab's pane view goes away with the keyboard; the new tab's pane takes it, so the next ⌃Tab still cycles.
        if hadFocus { requestTerminalFocus() }
    }

    func selectTab(_ id: UUID) { mutate { $0.selectTab(id) } }
    func focusPane(_ id: UUID) { mutate { $0.focusPane(id) } }

    /// A pane gained or lost keyboard focus (its wrapper's focus-within state). Gaining focus makes it the layout's focused
    /// pane; losing it clears `hasFocus` only when the blurring pane is the focused one, so a switch A to B never ends false.
    func paneDidChangeFocus(_ pane: UUID, focused: Bool, view: UUID = UUID(uuid: UUID_NULL)) {
        let mounted = MountedPane(pane: pane, view: view)
        if focused {
            // The keyboard is in a terminal: a request still waiting for a shell is done with.
            dropFocusRequest()
            if workspace.terminalLayout.active?.focusedPane != pane { focusPane(pane) }
            focusedPanes.insert(mounted)
            if !hasFocus { hasFocus = true }
        } else {
            // A blur of a pane that neither held the keyboard nor is the layout's focused one changes nothing.
            let held = focusedPanes.remove(mounted) != nil
            if (held || workspace.terminalLayout.active?.focusedPane == pane), focusedPanes.isEmpty, hasFocus { hasFocus = false }
        }
    }

    /// A pane's view went away (a split remounts it) without reporting a blur: it no longer holds the keyboard.
    /// `view` names the mount that went away; without it every mount of the pane did.
    func paneViewDisappeared(_ pane: UUID, view: UUID? = nil) {
        let before = focusedPanes.count
        if let view { focusedPanes.remove(MountedPane(pane: pane, view: view)) } else { focusedPanes = focusedPanes.filter { $0.pane != pane } }
        guard focusedPanes.count != before else { return }
        if focusedPanes.isEmpty, hasFocus { hasFocus = false }
    }
    func closeTab(_ id: UUID) { mutate { $0.closeTab(id) }; prune(); if !visible { hide() } }
    func closePane(_ id: UUID) { mutate { $0.closePane(id) }; prune(); if !visible { hide() } }
    /// Splits the focused pane; the new pane takes keyboard focus (it mounts after the request, so it focuses on appearing).
    func splitActive(axis: SplitAxis) {
        mutate { $0.split(axis: axis) }
        requestTerminalFocus()
    }

    private func mutate(_ body: (inout TerminalLayout) -> Void) {
        var layout = workspace.terminalLayout
        body(&layout)
        workspace.terminalLayout = layout
    }

    /// Forgets transient state of panes that no longer exist.
    private func prune() {
        let live = Set(workspace.terminalLayout.tabs.flatMap { $0.tree.paneIDs })
        let before = titles.count + states.count + notices.count
        titles = titles.filter { live.contains($0.key) }
        states = states.filter { live.contains($0.key) }
        notices = notices.filter { live.contains($0.key) }
        manager?.retain(only: live)
        // A pane closed before its shell was ever attached still ends the shell (a closed pane kills).
        if let remote {
            for info in remote.tracker.forget(notIn: live) {
                let host = remote.host, tracker = remote.tracker
                tracker.beginKill(info.streamID)
                Task {
                    switch await RemotePtyHandle.signal(host: host, streamID: info.streamID, .hangup) {
                    case .delivered, .gone: tracker.completeKill(info.streamID)
                    case .undelivered, .abandoned: break  // stays pending: killed on the next reattach or open
                    }
                }
            }
        }
        if let pane = findPane, !live.contains(pane) { findPane = nil; findStatus = .idle }
        if let pending = pendingPaste, !live.contains(pending.pane) { pendingPaste = nil }
        if titles.count + states.count + notices.count != before { revision &+= 1 }
    }

    var visible: Bool { workspace.terminalVisible }

    func toggle() {
        workspace.toggleTerminal()
    }

    func newTab() { workspace.newTerminalTab() }

    private func hide() {
        focusedPanes = []
        hasFocus = false
        workspace.focusGroup(id: workspace.codeLayout.focusedGroupID)
    }
}

extension Workspace {
    /// The shell's working directory for a new tab.
    var terminalDefaultCwd: String { projectRoot.path }

    func toggleTerminal() {
        var layout = terminalLayout
        layout.toggle(defaultCwd: terminalDefaultCwd)
        terminalLayout = layout
        if terminalVisible { onTerminalFocusRequested?() } else { hideTerminalFocus() }
    }

    /// Returns keyboard focus to the editor group and tells the panel it lost focus.
    func hideTerminalFocus() {
        onTerminalHidden?()
        focusGroup(id: codeLayout.focusedGroupID)
    }

    func newTerminalTab() {
        var layout = terminalLayout
        layout.addTab(cwd: terminalDefaultCwd)
        terminalLayout = layout
        onTerminalFocusRequested?()
    }
}

struct TerminalTabSummary: Equatable, Sendable {
    var id: UUID
    var title: String
    var exited: Bool
}

enum TerminalPaneState: Equatable, Sendable {
    case running
    case exited(Int32)
}

extension TerminalPanelStore {
    /// The window's own store: a project on a remote host gets its shells on that host (`RemotePtySpawner`), a local one on this Mac.
    static func forWindow(workspace: Workspace) -> TerminalPanelStore {
        guard let host = workspace.host as? RemoteHost else { return TerminalPanelStore(workspace: workspace, spawner: LivePtySpawner()) }
        let weakWorkspace = WeakWorkspace(workspace)
        let spawner = RemotePtySpawner(host: host, root: workspace.projectRoot, scrollbackLines: {
            MainActor.assumeIsolated { weakWorkspace.value?.settings.terminal.scrollbackLines ?? TerminalSettings().scrollbackLines }
        })
        return TerminalPanelStore(workspace: workspace, spawner: spawner)
    }
}

private final class WeakWorkspace: @unchecked Sendable {
    weak var value: Workspace?
    init(_ value: Workspace) { self.value = value }
}
