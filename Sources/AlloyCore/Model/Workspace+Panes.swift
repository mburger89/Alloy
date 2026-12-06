import Foundation

/// Tab lists and per-pane presentation. A document lives while any list (Chat's or a group's) holds its path.
extension Workspace {
    /// Where an open goes when no pane is named.
    public var defaultPane: PaneID { mode == .code ? .group(codeLayout.focusedGroupID) : .chat }

    /// True while Chat's tabs or any group's tabs hold `path`.
    public func holds(_ path: String) -> Bool {
        tabs.contains(path) || codeLayout.groups.values.contains { $0.tabs.contains(path) }
    }

    /// Every path some tab list holds.
    func heldPaths() -> Set<String> {
        var all = Set(tabs)
        for group in codeLayout.groups.values { all.formUnion(group.tabs) }
        return all
    }

    /// Changes when any tab list (Chat's or a group's), or a document one of them holds, changes. The always-present
    /// reconciliation in the screen watches it, so a close that finishes in the other mode still releases its views.
    public func heldSignature() -> [String] {
        let chat = "chat|" + tabs.map { "\($0)#\(document($0)?.id.uuidString ?? "")" }.joined(separator: "|")
        let groups = codeLayout.groups.values.sorted { $0.id.uuidString < $1.id.uuidString }.map { group in
            "\(group.id)|" + group.tabs.map { "\($0)#\(document($0)?.id.uuidString ?? "")" }.joined(separator: "|")
        }
        return [chat] + groups
    }

    public func tabs(in pane: PaneID) -> [String] {
        switch pane {
        case .chat: return tabs
        case .group(let id): return codeLayout.groups[id]?.tabs ?? []
        }
    }

    public func activeTab(in pane: PaneID) -> String? {
        switch pane {
        case .chat: return activeTab
        case .group(let id): return codeLayout.groups[id]?.activeTab
        }
    }

    func addTab(_ path: String, in pane: PaneID) {
        switch pane {
        case .chat: if !tabs.contains(path) { tabs.append(path) }
        case .group(let id):
            if let g = codeLayout.groups[id], !g.tabs.contains(path) { g.tabs.append(path); scheduleUIStateWrite() }
        }
        ensureSelectionState(path, in: pane)
    }

    /// Makes `path` the pane's active tab; leaving a dirty tab saves it (Chat's `activeTab` does that itself).
    func setActive(_ path: String?, in pane: PaneID) {
        switch pane {
        case .chat: activeTab = path
        case .group(let id):
            guard let g = codeLayout.groups[id] else { return }
            let old = g.activeTab
            g.activeTab = path
            if old != path {
                scheduleUIStateWrite()
                if id == codeLayout.focusedGroupID { followActiveTabInTree() }
            }
            if let old, old != path, documents[old]?.isDirty == true {
                track { [weak self] in try? await self?.save(old) }
            }
        }
    }

    /// Activates an open tab of `pane` (saving the tab it leaves when dirty); loads its document if missing.
    public func activate(_ path: String, in pane: PaneID) {
        guard tabs(in: pane).contains(path) else { return }
        setActive(path, in: pane)
        if documents[path] == nil, tabMessages[path] == nil {
            track { [weak self] in await self?.open(path, in: pane) }
        }
    }

    /// Removes `path` from the pane's list and picks the neighbour as active. Nothing else is dropped.
    func removeTab(_ path: String, from pane: PaneID) {
        switch pane {
        case .chat:
            guard let index = tabs.firstIndex(of: path) else { return }
            tabs.remove(at: index)
            if activeTab == path { activeTab = tabs.indices.contains(index) ? tabs[index] : tabs.last }
        case .group(let id):
            guard let g = codeLayout.groups[id], let index = g.tabs.firstIndex(of: path) else { return }
            g.tabs.remove(at: index)
            if g.activeTab == path {
                g.activeTab = g.tabs.indices.contains(index) ? g.tabs[index] : g.tabs.last
                if id == codeLayout.focusedGroupID { followActiveTabInTree() }
            }
            scheduleUIStateWrite()
            if g.tabs.isEmpty { collapseGroupIfEmpty(id) }
        }
        dropSelectionState(path, from: pane)
        if presentations[pane]?[path] != nil { presentations[pane]?.removeValue(forKey: path) }
    }

    /// Moves a tab as a drag does. Out-of-range indexes do nothing.
    public func moveTab(from: Int, to: Int, in pane: PaneID) {
        switch pane {
        case .chat: moveTab(from: from, to: to)
        case .group(let id):
            guard let g = codeLayout.groups[id], from != to, g.tabs.indices.contains(from), g.tabs.indices.contains(to) else { return }
            g.tabs.insert(g.tabs.remove(at: from), at: to)
            scheduleUIStateWrite()
        }
    }

    public func presentation(of path: String, in pane: PaneID) -> Presentation {
        // Inline and Side by side show the file against its baseline: once a file that had edits has none live (Kept,
        // rejected), a stored one falls back to the pane's default instead of drawing two identical columns.
        if let p = presentations[pane]?[path], !((p == .inline || p == .sideBySide) && ledger.files[path] != nil && !hasChanges(path)) {
            return p == .sideBySide && narrowPanes.contains(pane) ? .inline : p
        }
        if case .chat = pane { return .inline }
        // CSV and TSV open as a table in a Code group until the user picks another presentation (not persisted).
        if Presentation.offersTable(language: URL.hostPath(path).pathExtension.lowercased()) { return .table }
        return .plain
    }

    /// The pane's view reports whether it is too narrow for two columns. The stored presentation is not touched.
    /// `owner` is the reporting header instance: the last owner to report a pane holds its flag, and a report from any other
    /// owner (a rebuilt header's late `onDisappear`) is ignored, so the result does not depend on appear and disappear order.
    public func setPaneNarrow(_ narrow: Bool, pane: PaneID, owner: PaneFlagOwner? = nil) {
        guard claim(&narrowOwners, narrow, pane, owner) else { return }
        // A no-op write would still wake every reader of the set (each header).
        guard narrowPanes.contains(pane) != narrow else { return }
        if narrow { narrowPanes.insert(pane) } else { narrowPanes.remove(pane) }
    }

    /// The pane's header reports whether it is too narrow for the notice and the picker's segments (owner as in `setPaneNarrow`).
    public func setPaneCompact(_ compact: Bool, pane: PaneID, owner: PaneFlagOwner? = nil) {
        guard claim(&compactOwners, compact, pane, owner) else { return }
        guard compactPanes.contains(pane) != compact else { return }
        if compact { compactPanes.insert(pane) } else { compactPanes.remove(pane) }
    }

    /// Records `owner` as the pane's last reporter when it reports a flag set; false when another owner holds the flag, so
    /// this report is stale. A clear by the holder releases it.
    private func claim(_ owners: inout [PaneID: PaneFlagOwner], _ value: Bool, _ pane: PaneID, _ owner: PaneFlagOwner?) -> Bool {
        guard let owner else { return true }
        if value { owners[pane] = owner; return true }
        guard let holder = owners[pane] else { return true }
        guard holder === owner else { return false }
        owners[pane] = nil
        return true
    }

    /// True while a session or the user has live edits in `path`: the file differs from its baseline, so Inline and Side
    /// by side have something to show.
    public func hasChanges(_ path: String) -> Bool {
        guard let file = ledger.files[path] else { return false }
        return file.edits.contains { $0.state == .live } && file.differsFromOldView
    }

    public func setPresentation(_ presentation: Presentation, of path: String, in pane: PaneID) {
        guard presentations[pane]?[path] != presentation else { return }
        presentations[pane, default: [:]][path] = presentation
    }

    public func requestClose(_ path: String, in pane: PaneID) {
        track { [weak self] in
            guard let self else { return }
            // An Untitled tab with text asks first; Cancel (or a cancelled save dialog) keeps it.
            if isUntitled(path), !(await resolveUntitled(path, closing: pane)) { return }
            await close(path, in: pane)
        }
    }

    public func requestOpen(_ path: String, edit: UUID? = nil, line: Int? = nil, mode: DiffMode? = nil, focus: Bool = false, in pane: PaneID) {
        openRequestTicket += 1
        let ticket = openRequestTicket
        // A focus request no view took (the file has no code view: an image, a binary) must not wait for a later one.
        if !focus { pendingEditorFocus = nil }
        track { [weak self] in
            guard let self else { return }
            var reveal = line
            if let edit {
                await firstLineGate?(edit)
                reveal = await firstLine(of: edit, path: path)
            }
            guard ticket == openRequestTicket else { return }
            await open(path, revealLine: reveal, mode: mode, in: pane)
            // The user asked for this file (quick open): its editor takes the keyboard once its view exists.
            if focus, ticket == openRequestTicket { pendingEditorFocus = pane }
        }
    }
}

extension Workspace {
    /// `url` with symlinks resolved on the project's host, standardized. A path that does not exist yet (a Save As
    /// target) resolves through its nearest existing parent, so it compares equal to the same file once written.
    func hostResolved(_ url: URL) async -> URL {
        let url = url.standardized(for: host)
        if await host.fs.kind(url) != .missing { return await host.fs.realpath(url).standardized(for: host) }
        let parent = url.deletingLastPathComponent()
        if parent.path == url.path { return url }
        return await hostResolved(parent).appendingHostPath(url.lastPathComponent)
    }

    /// File > Save As…: writes the buffer of `path` to `target`.
    /// - Inside the project: the original is saved first (Alloy autosaves, so typing is never discarded), then the copy is
    ///   written, then the tab is replaced in place (same pane, same index, now active) by the new path and the original
    ///   document is closed, without a second tab. A `target` that is the file's own path is a plain deliberate save.
    /// - Outside the project: the copy is written and the tab stays as it is.
    /// A failed save or write throws and changes nothing further.
    ///
    /// On a remote host `target` is a server path the user picked on the server (never this Mac's save panel), and
    /// `replacing` is the stamp of the file the user agreed to replace there (nil for a new file); see `writeChosenTarget`.
    /// A local project ignores it (its save panel asked about the file it replaces).
    public func saveAs(_ path: String, to target: URL, in pane: PaneID? = nil, replacing: FileStamp? = nil) async throws {
        let pane = pane ?? defaultPane
        guard let doc = documents[path] else { return }
        try refuseWhileRemoteReadOnly()
        let root = await hostResolved(projectRoot).path
        let resolved = await hostResolved(target).path
        guard documents[path] === doc else { return }   // closed during the awaits above
        let relative = resolved.hasPrefix(root + "/") ? String(resolved.dropFirst(root.count + 1)) : nil
        if relative == path { try await save(path, format: true); return }
        if relative != nil { try await save(path) }
        guard documents[path] === doc else { return }   // the tab was closed while the save ran
        let text = doc.buffer.snapshot().text
        if host.fs.isLocal {
            // host-local: the project is on this Mac, so Save As writes with today's exact call (mode, symlink and error text as before)
            try text.write(to: target, atomically: true, encoding: .utf8)
        } else {
            do { try await writeChosenTarget(Data(text.utf8), at: target, replacing: replacing) } catch {
                report("Can't save \(title(of: path)) to \(target.lastPathComponent): \(error.localizedDescription)")
                throw error
            }
        }
        guard let relative else { return }
        await replaceTab(path, with: relative, in: pane)
    }

    /// Writes a Save As or first-save target on a remote host, which the user chose on that host. A file the user agreed to
    /// replace (`replacing`, its stamp when they agreed) is replaced only if it is still that file; a new one (nil) only if
    /// nothing is there yet. Either way a file that changed on the server in the meantime is never overwritten: the write
    /// throws `RemoteTargetChanged` and nothing is written.
    func writeChosenTarget(_ data: Data, at target: URL, replacing: FileStamp?) async throws {
        try refuseWhileRemoteReadOnly()
        let fs = host.fs, epoch = remoteEpoch
        let alias = if case .remote(let alias) = host.id { alias } else { "the server" }
        if replacing == nil {
            let kind = await fs.kind(target)
            if kind == .other {
                // `kind` answers `.other` for "unknown" too (the link just dropped): ask something that throws, so an
                // unreachable host says so ("Reconnecting to <host>…") instead of "now exists".
                do { _ = try await hostCall(epoch: epoch) { try await fs.list(target.deletingLastPathComponent()) } } catch is HostUnavailable {
                    throw RemoteReadOnly(reason: Self.reconnectingReason(to: alias))
                } catch {}
            }
            if kind != .missing { throw RemoteTargetChanged(name: target.lastPathComponent, host: alias, created: true) }
        }
        let outcome = try await hostCall(epoch: epoch) { try await fs.replaceAtomically(data, at: target, unlessMovedFrom: replacing) }
        if case .moved = outcome, replacing != nil { throw RemoteTargetChanged(name: target.lastPathComponent, host: alias, created: false) }
    }

    /// The pane holding `path`'s tab: the default pane when it does, else the first that does.
    public func paneHolding(_ path: String) -> PaneID? {
        let panes = panesHolding(path)
        return panes.contains(defaultPane) ? defaultPane : panes.first
    }

    /// Opens `new` in `pane`, puts its tab where `old`'s was (a tab `new` already had in `pane` is removed, not
    /// duplicated), closes `old` and makes `new` the active tab. Closing `old` does not save it: callers that need that
    /// (Save As) save first.
    public func replaceTab(_ old: String, with new: String, in pane: PaneID) async {
        let index = tabs(in: pane).firstIndex(of: old)
        await open(new, in: pane)
        // `open` appends the new tab unless the pane already held it; put it where the original was, then close the
        // original, so there is one tab for `new` either way.
        if let index, let from = tabs(in: pane).firstIndex(of: new), from != index, tabs(in: pane).indices.contains(index) {
            moveTab(from: from, to: index, in: pane)
        }
        if isUntitled(old) { dropUntitled(old, from: pane) } else { await close(old, in: pane) }
        setActive(new, in: pane)
    }

    /// First save of an Untitled document: writes its text atomically to `target`.
    /// - Inside the project, the file is opened and its tab replaces the Untitled tab in `pane` (same index, active);
    ///   returns nil.
    /// - Outside the project, the Untitled tab closes and `target` is returned for the caller to open the way Open… does.
    /// A target that is already open takes the text through its own document (a user edit, then a save); one that is
    /// read-only throws. A write error throws and changes nothing.
    ///
    /// On a remote host `target` and `replacing` are as for `saveAs`.
    public func saveUntitled(_ key: String, to target: URL, in pane: PaneID, replacing: FileStamp? = nil) async throws -> URL? {
        guard isUntitled(key), let doc = documents[key] else { return nil }
        try refuseWhileRemoteReadOnly()
        let root = await hostResolved(projectRoot).path
        let resolved = await hostResolved(target).path
        guard isUntitled(key), documents[key] === doc else { return nil }   // closed during the awaits above
        // A remote target that resolves outside the project on the server (a folder in it that links elsewhere) is refused
        // before anything is written: it could only be opened by a new Alloy on this Mac, at a path that is the server's.
        if !host.fs.isLocal, !resolved.hasPrefix(root + "/") {
            let alias = if case .remote(let alias) = host.id { alias } else { "the server" }
            let refusal = RemoteTargetOutsideProject(name: target.lastPathComponent, host: alias)
            report("Can't save \(title(of: key)) to \(target.lastPathComponent): \(refusal.localizedDescription)")
            throw refusal
        }
        let text = doc.buffer.snapshot().text
        if resolved.hasPrefix(root + "/") {
            let relative = String(resolved.dropFirst(root.count + 1))
            // The file is already open: its document takes the text as a user edit and saves it, so undo, the ledger and
            // the outside-edit watcher agree and no pending autosave can write the old buffer over it.
            if let open = documents[relative] {
                guard open.state == .editable else {
                    report("Can't save \(title(of: key)) over \(relative): the open file is read-only.")
                    throw CocoaError(.fileWriteNoPermission)
                }
                _ = open.buffer.replace(0..<open.buffer.snapshot().utf8Count, with: text)
                try await save(relative)
                for holder in panesHolding(key) where holder != pane { await replaceTab(key, with: relative, in: holder) }
                await replaceTab(key, with: relative, in: pane)
                return nil
            }
        }
        do {
            if host.fs.isLocal {
                // host-local: the project is on this Mac, so Save Untitled writes with today's exact call (mode, symlink and error text as before)
                try text.write(to: target, atomically: true, encoding: .utf8)
            } else {
                try await writeChosenTarget(Data(text.utf8), at: target, replacing: replacing)
            }
        } catch {
            report("Can't save \(title(of: key)) to \(target.lastPathComponent): \(error.localizedDescription)")
            throw error
        }
        guard resolved.hasPrefix(root + "/") else {
            for holder in panesHolding(key) { dropUntitled(key, from: holder) }
            return target
        }
        let relative = String(resolved.dropFirst(root.count + 1))
        // A split can show the same Untitled document in several groups: each becomes the file, `pane`'s last (it stays active).
        for holder in panesHolding(key) where holder != pane { await replaceTab(key, with: relative, in: holder) }
        await replaceTab(key, with: relative, in: pane)
        return nil
    }
}

/// A file picked for File > Open… in a remote window lies outside the project on the server: nothing was opened.
public struct RemoteOpenOutsideProject: Error, LocalizedError, Equatable, Sendable {
    public var name: String
    public var host: String
    public init(name: String, host: String) { self.name = name; self.host = host }
    public var errorDescription: String? {
        "\u{201C}\(name)\u{201D} is outside the project on \(host); nothing was opened. A remote window opens files inside its project."
    }
}

extension Workspace {
    /// File > Open… picked a file outside a remote project: says so in the window (it never starts an Alloy on this Mac).
    public func reportRemoteOpenOutsideProject(_ url: URL) {
        let alias = if case .remote(let alias) = host.id { alias } else { "the server" }
        report("Can't open \(url.lastPathComponent): \(RemoteOpenOutsideProject(name: url.lastPathComponent, host: alias).localizedDescription)")
    }
}

/// A first-save target on a remote host lies outside the project there (once its links are followed): nothing was written.
public struct RemoteTargetOutsideProject: Error, LocalizedError, Equatable, Sendable {
    public var name: String
    public var host: String
    public init(name: String, host: String) { self.name = name; self.host = host }
    public var errorDescription: String? {
        "\u{201C}\(name)\u{201D} would be outside the project on \(host); nothing was written. Save it inside the project."
    }
}

/// A Save As or first-save target on a remote host changed after the user chose it: nothing was written.
public struct RemoteTargetChanged: Error, LocalizedError, Equatable, Sendable {
    public var name: String
    public var host: String
    /// True when the file appeared after the user chose a new name; false when the file they agreed to replace changed.
    public var created: Bool
    public init(name: String, host: String, created: Bool) { self.name = name; self.host = host; self.created = created }
    public var errorDescription: String? {
        created ? "\u{201C}\(name)\u{201D} now exists on \(host); nothing was written. Save again to choose what to do."
            : "\u{201C}\(name)\u{201D} changed on \(host) after you chose to replace it; nothing was written."
    }
}
