import Foundation

extension Workspace {
    static let fileTreeDebounce = 0.3

    /// Feeds the tree's stored marks from the ledger; the model recomputes only when the changed files differ.
    func updateFileTreeMarks() { fileTree.setChanges(changedFiles) }

    /// The tree view (Task 13) calls this when it is shown: scans stay off until then. Scans the project once.
    public func fileTreeViewAppeared() {
        fileTreeViewCount += 1
        guard !fileTreeActive else { return }
        fileTreeActive = true
        // Once the first snapshot is built the tree selects the file that is open now: it may have changed while the tree
        // was away (a Search result) or been open before the tree ever showed (a tab restored at launch).
        track { [weak self] in
            await self?.refreshFileTreeNow()
            self?.followActiveTabInTree()
        }
    }

    /// The tree view calls this when it goes away: events stop scheduling scans.
    public func fileTreeViewDisappeared() {
        fileTreeViewCount = max(0, fileTreeViewCount - 1)
        guard fileTreeViewCount == 0 else { return }
        fileTreeActive = false
        fileTreeDebounceTask?.cancel(); fileTreeDebounceTask = nil
    }

    /// View > Reveal in Tree: opens every folder above the focused group's active file, selects it and asks the tree to
    /// scroll to it, all in one go. Does nothing outside Code mode, without an active file, or for a file the tree lacks.
    public func revealInTree() {
        guard mode == .code, let path = codeLayout.focusedGroup.activeTab,
              untitledNumbers[path] == nil else { return }
        selectInTree(path)
    }

    /// The focused group's active tab changed: the tree selects its file, opening the folders above it and scrolling to
    /// it. Never moves keyboard focus, and does nothing for a file the tree lacks.
    func followActiveTabInTree() {
        guard mode == .code, fileTreeActive else { return }
        revealInTree()
    }

    /// False for events the tree never lists (under `.git` or a directory FileIndex skips) and for events on a file the
    /// tree already lists that still exists: a content change. Only creates, removals and renames change the tree.
    func affectsFileTree(_ eventPath: String) -> Bool {
        let path = relativeEventPath(eventPath) ?? eventPath
        if path.split(separator: "/").contains(where: { FileIndex.skippedDirectories.contains(String($0)) }) { return false }
        let parent = FileTreeSnapshot.parentPath(path)
        // The existence check is a synchronous stat, possible only on this Mac. Another host's event is taken as a
        // change: the debounced rescan that follows is what lists the files, through the host.
        if host.id == .local,
           fileTree.snapshot.children(of: parent).contains(where: { $0.path == path && !$0.isFolder }),
           // host-local: guarded by host.id == .local (a project on another host takes the host branch)
           FileManager.default.fileExists(atPath: projectRoot.appendingPathComponent(path).path) { return false }
        return true
    }

    /// Rebuilds the tree 0.3 s after the last file event. Does nothing outside Code mode.
    func scheduleFileTreeRefresh() {
        guard fileTreeActive, !isShuttingDown else { return }
        fileTreeDebounceTask?.cancel()
        // The deadline is taken now, so a manual clock advanced before the timer task runs still fires it.
        let deadline = autosaveClock.now + Self.fileTreeDebounce, clock = autosaveClock
        fileTreeDebounceTask = track { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            guard let self, !self.isShuttingDown else { return }
            self.fileTreeDebounceTask = nil
            await self.refreshFileTreeNow()
        }
    }

    /// Rescans the project and rebuilds the tree at once (entering Code mode).
    public func refreshFileTreeNow() async {
        fileTreeRefreshCount += 1
        updateFileTreeMarks()
        fileIndexStale = false
        if host.id == .local {
            await fileIndex.refresh()
        } else if !(await refreshFileIndex()) {
            // The host could not be used: the tree keeps what it shows, and the reconnect rescans.
            fileIndexStale = true
            return
        }
        let paths = await fileIndex.paths(), truncated = await fileIndex.isTruncated
        // A made-empty folder stays listed only while the host still has it.
        for folder in fileTree.extraFolders.sorted() where await host.fs.kind(projectRoot.appendingHostPath(folder).standardized(for: host)) != .directory {
            fileTree.extraFolders.remove(folder)
        }
        await fileTree.update(paths: paths, truncated: truncated)
    }
}
