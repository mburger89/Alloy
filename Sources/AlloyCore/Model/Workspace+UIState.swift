import Foundation

extension Workspace {
    // host-local: ui-state.json is per Mac, in the app-local store directory
    var uiStateURL: URL { localStoreDirectory.appendingPathComponent("ui-state.json") }
    static let uiStateDelay = 0.5

    /// Switches screens. Nothing is saved, reloaded or reopened: only the mode changes and a state write is scheduled.
    public func setMode(_ mode: WorkspaceMode) {
        guard self.mode != mode else { return }
        if mode == .chat { syncChatToFocusedGroup() } else { seedEmptyGroupFromChat() }
        self.mode = mode
        noteFocus(mode == .code ? .group(codeLayout.focusedGroupID) : .chat)
        if mode == .code { loadFocusedGroupDocument() }
        // The Chat code view the flag describes is torn down by the switch (its blur never fires); Code mode's group
        // views set their own focus. Nothing is saved.
        focusedCodePane = nil
        scheduleUIStateWrite()
    }

    /// The saved sizes of the split named `name` (MetalUI's autosave name), or nil when none were saved.
    public func paneSizes(forName name: String) -> [Double]? { savedPaneSizes[name] }

    /// Keeps `sizes` for the split named `name` and schedules a state write.
    public func setPaneSizes(_ sizes: [Double], forName name: String) {
        guard savedPaneSizes[name] != sizes else { return }
        savedPaneSizes[name] = sizes
        scheduleUIStateWrite()
    }

    func currentUIState() -> UIState {
        let groups = codeLayout.tree.groupIDs.compactMap { id in
            // Untitled tabs are not saved: they are never restored.
            codeLayout.groups[id].map { group in
                GroupState(id: id, tabs: group.tabs.filter { untitledNumbers[$0] == nil },
                           active: group.activeTab.flatMap { untitledNumbers[$0] == nil ? $0 : nil })
            }
        }
        let layout = CodeLayoutState(tree: codeLayout.tree, groups: groups, focused: codeLayout.focusedGroupID)
        // Sizes of splits no longer in the tree are dropped.
        let live = Set(codeLayout.tree.splitIDs.map { "code-split-\($0.uuidString)" })
        let liveTerminal = Set(terminalLayout.tabs.flatMap { $0.tree.splitIDs }.map { "terminal-split-\($0.uuidString)" })
        let sizes = savedPaneSizes.filter {
            (!$0.key.hasPrefix("code-split-") || live.contains($0.key))
                && (!$0.key.hasPrefix("terminal-split-") || liveTerminal.contains($0.key))
        }
        return UIState(version: UIState.currentVersion, mode: mode, paneSizes: sizes,
                       chatCollapsed: codeLayout.chatCollapsed, layout: layout, expandedFolders: expandedFolders.sorted(),
                       terminal: terminalLayout == TerminalLayout() ? nil : terminalLayout,
                       recentCommands: recentCommands,
                       sidebarTab: codeLayout.sidebarTab, lastSearch: lastSearch, gitCommitDraft: persistedCommitDraft,
                       folds: foldSnapshot(), terminalPendingKills: terminalPendingKills)
    }

    /// Moves `id` to the front of this project's recent commands (capped); does nothing, and writes nothing, when it is
    /// already first. Unknown ids are kept (a plugin may come back).
    public func noteCommandRun(id: String) {
        guard recentCommands.first != id else { return }
        recentCommands.removeAll { $0 == id }
        recentCommands.insert(id, at: 0)
        if recentCommands.count > UIState.recentCommandLimit { recentCommands.removeLast(recentCommands.count - UIState.recentCommandLimit) }
        scheduleUIStateWrite()
    }

    /// The file tree's open folders. The tree writes it (a change calls ``noteExpandedFoldersChanged()``).
    public var expandedFolders: Set<String> {
        get { fileTree.expandedPaths }
        set { fileTree.expandedPaths = newValue }
    }

    /// Schedules a state write after the file tree opened or closed a folder.
    public func noteExpandedFoldersChanged() { scheduleUIStateWrite() }

    /// Applies what needs no file check. The mode is set by the restore once the layout is installed: until then a
    /// quick-open lands in Chat, whose tab list survives the install (a group's would be replaced, orphaning the document).
    func apply(_ state: UIState) {
        savedPaneSizes = state.paneSizes
        // Installed hidden or visible as saved; no shell starts here (panes spawn lazily, `spawned` is empty).
        terminalLayout = state.terminal ?? TerminalLayout()
        terminalPendingKills = state.terminalPendingKills
        recentCommands = state.recentCommands
        persistedCommitDraft = state.gitCommitDraft
    }

    /// Which of `files` and `folders` (project-relative) exist; read off the main actor. A remote host answers `.other`
    /// when it cannot be reached, which keeps the file and the folder: a failed check never reads as "gone".
    nonisolated static func existing(files: Set<String>, folders: [String], under root: URL,
                                     fs: any HostFileSystem) async -> (files: Set<String>, folders: [String]) {
        await Task.detached {
            var keptFiles = Set<String>(), keptFolders: [String] = []
            for path in files {
                let kind = await fs.kind(root.appendingHostPath(path))
                if kind != .missing && kind != .directory { keptFiles.insert(path) }
            }
            for path in folders {
                let kind = await fs.kind(root.appendingHostPath(path))
                if kind == .directory || (kind == .other && !fs.isLocal) { keptFolders.append(path) }
            }
            return (keptFiles, keptFolders)
        }.value
    }

    /// Replaces Code mode's groups with the saved ones, dropping tabs whose files are gone. A group left empty is
    /// pruned from the tree unless none has a tab (then one empty group stays); focus and active tabs stay valid.
    func installLayout(_ saved: CodeLayoutState, existing: Set<String>) {
        let ids = saved.tree.groupIDs
        guard !ids.isEmpty, Set(ids).count == ids.count else { return }
        let states = Dictionary(saved.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var groups: [UUID: EditorGroup] = [:]
        for id in ids {
            var tabs: [String] = []
            for path in states[id]?.tabs ?? [] where existing.contains(path) && !tabs.contains(path) { tabs.append(path) }
            let active = states[id]?.active.flatMap { tabs.contains($0) ? $0 : nil } ?? tabs.first
            groups[id] = EditorGroup(id: id, tabs: tabs, activeTab: active)
        }
        let kept = Set(ids.filter { !(groups[$0]?.tabs.isEmpty ?? true) })
        let tree: SplitTree
        if kept.isEmpty {
            let survivor = ids.contains(saved.focused) ? saved.focused : ids[0]
            tree = .group(survivor)
            groups = groups[survivor].map { [survivor: $0] } ?? [:]
        } else {
            tree = saved.tree.pruned(keeping: kept) ?? .group(ids[0])
            groups = groups.filter { kept.contains($0.key) }
        }
        let layout = codeLayout
        layout.groups = groups
        layout.tree = tree
        layout.focus(groups[saved.focused] != nil ? saved.focused : tree.groupIDs[0])
        for id in presentations.keys { if case .group = id { presentations.removeValue(forKey: id) } }
        // The groups' states go (their tabs were replaced); the focus log keeps the entries of groups that survive.
        for id in paneFolds.keys { if case .group = id { paneFolds.removeValue(forKey: id) } }
        for id in pendingFolds.keys { if case .group = id { pendingFolds.removeValue(forKey: id) } }
        for id in paneSelections.keys { if case .group = id { paneSelections.removeValue(forKey: id); selectionRevision += 1 } }
        paneFocusLog.removeAll { if case .group(let g) = $0 { return layout.groups[g] == nil } else { return false } }
    }

    /// Loads `ui-state.json`. Missing, corrupt or newer files give the defaults; a newer file is never overwritten.
    /// The saved layout and open folders are applied once their files are checked (off the main actor); only each
    /// group's active document is loaded. Nothing here waits on the file tree.
    public func restoreUIState() async {
        uiStateTimer?.cancel(); uiStateTimer = nil
        var saved = UIState.defaults
        switch UIStateFile.load(uiStateURL) {
        case .missing: break
        case .corrupt: AlloyLog.logger(.store).error("ui-state.json is unreadable; window state starts from defaults")
        case .newer:
            AlloyLog.logger(.store).notice("ui-state.json is from a newer Alloy; left untouched")
            uiStateWritable = false
        case .state(let state): saved = state
        }
        apply(saved)
        var paths = Set<String>()
        for group in saved.layout?.groups ?? [] { paths.formUnion(group.tabs) }
        let found: (files: Set<String>, folders: [String])
        if remoteState.suspended {
            // The host cannot answer now: every saved tab and folder stays, and the reconnect checks them.
            found = (paths, saved.expandedFolders)
            remoteState.restoreChecks = found
        } else {
            found = await Self.existing(files: paths, folders: saved.expandedFolders, under: projectRoot, fs: host.fs)
        }
        let callback = codeLayout.onChatCollapsedChange
        codeLayout.onChatCollapsedChange = nil
        codeLayout.chatCollapsed = saved.chatCollapsed
        codeLayout.onChatCollapsedChange = callback
        let tabCallback = codeLayout.onSidebarTabChange
        codeLayout.onSidebarTabChange = nil
        codeLayout.sidebarTab = saved.sidebarTab
        codeLayout.onSidebarTabChange = tabCallback
        lastSearch = saved.lastSearch
        search.restore(saved.lastSearch)
        if let layout = saved.layout { installLayout(layout, existing: found.files) }
        expandedFolders = Set(found.folders)
        restoreFolds(saved.folds)
        mode = saved.mode
        uiStateRestored = true
        onUIStateRestored?()
        // Only Code mode shows groups; the focused group's document loads in the background, the others when their
        // group shows or activates. Restore never waits on a read.
        if mode == .code { loadFocusedGroupDocument() }
    }

    /// Loads `path` in the background when `pane` lists it and no document or message exists yet.
    public func loadIfNeeded(_ path: String, in pane: PaneID) {
        guard documents[path] == nil, tabMessages[path] == nil, tabs(in: pane).contains(path) else { return }
        track { [weak self] in await self?.open(path, in: pane) }
    }

    func loadFocusedGroupDocument() {
        if let active = codeLayout.focusedGroup.activeTab { loadIfNeeded(active, in: .group(codeLayout.focusedGroupID)) }
    }

    /// Writes the state 0.5 s after the last call.
    func scheduleUIStateWrite() {
        // Before the restore the state is still defaults; writing it would replace the saved file.
        guard uiStateWritable, uiStateRestored, !scratchPending else { return }
        uiStateTimer?.cancel()
        let clock = autosaveClock
        let deadline = clock.now + Self.uiStateDelay
        uiStateTimer = Task { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            self?.writeUIState()
        }
    }

    /// Writes a pending change now (quit and window close).
    func flushUIState() async {
        guard uiStateTimer != nil else { return }
        uiStateTimer?.cancel()
        writeUIState()
    }

    private func writeUIState() {
        uiStateTimer = nil
        guard uiStateWritable, !scratchPending else { return }
        do {
            try UIStateFile.save(currentUIState(), to: uiStateURL)
            uiStateWriteCount += 1
        } catch { report("Could not save ui-state.json: \(error.localizedDescription)") }
    }
}
