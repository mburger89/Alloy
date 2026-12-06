import Foundation
import Observation

/// What the file tree's small prompt asks for.
public enum TreePromptKind: Equatable, Sendable {
    case newFile(parent: String)
    case newFolder(parent: String)
    case rename(path: String)
    /// A deletion that needs a yes: always on a remote host (it has no Trash), and on this Mac when a buffer of the item
    /// has unsaved changes.
    case confirmDelete(path: String)
}

/// The file tree's one prompt: a name (New File…, New Folder…, Rename…) or a confirmation (Delete). The tree shows it
/// above the list while it is open.
@MainActor @Observable
public final class TreePrompt {
    public let kind: TreePromptKind
    public var name: String
    /// The field's selection (Character offsets); written by the field as the user moves it, so it is not observed.
    @ObservationIgnored public var selection: Range<Int>?
    public var error: String?
    /// The operation is running; a second submit is ignored.
    public internal(set) var busy = false
    /// The question a confirmation asks, naming the item.
    public let question: String

    init(kind: TreePromptKind, name: String = "", selection: Range<Int>? = nil, question: String = "") {
        self.kind = kind; self.name = name; self.selection = selection; self.question = question
    }

    public var asksForName: Bool {
        if case .confirmDelete = kind { return false }
        return true
    }

    public var title: String {
        switch kind {
        case .newFile: "New File"
        case .newFolder: "New Folder"
        case .rename: "Rename"
        case .confirmDelete: "Delete"
        }
    }

    public var confirmTitle: String {
        switch kind {
        case .newFile, .newFolder: "Create"
        case .rename: "Rename"
        case .confirmDelete: "Delete"
        }
    }
}

extension Workspace {
    // MARK: Paths

    /// The folder a New File or New Folder from the row at `path` lands in: the folder itself, the folder holding a file,
    /// the root for no row.
    public func treeFolder(near path: String?) -> String {
        guard let path, !path.isEmpty else { return "" }
        return fileTree.snapshot.isFolder(path) ? path : FileTreeSnapshot.parentPath(path)
    }

    /// The absolute path of a project-relative `path`, as the project's host knows it.
    public func absolutePath(of path: String) -> String {
        projectRoot.appendingHostPath(path).standardized(for: host).path
    }

    private func hostURL(_ path: String) -> URL { projectRoot.appendingHostPath(path).standardized(for: host) }

    private static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }

    /// True when the tree's Move to Trash goes to the Trash (this Mac); false when it deletes after a question (a remote host).
    public var treeUsesTrash: Bool { host.fs.isLocal }

    // MARK: Prompts

    public func beginNewFile(near path: String?) {
        treePrompt = TreePrompt(kind: .newFile(parent: treeFolder(near: path)))
    }

    public func beginNewFolder(near path: String?) {
        treePrompt = TreePrompt(kind: .newFolder(parent: treeFolder(near: path)))
    }

    /// Rename… of `path`: the field starts with its name, the name without its extension selected.
    public func beginRename(_ path: String) {
        let name = URL.hostPath(path).lastPathComponent
        let isFolder = fileTree.snapshot.isFolder(path)
        var end = name.count
        if !isFolder, let dot = name.lastIndex(of: "."), dot != name.startIndex { end = name.distance(from: name.startIndex, to: dot) }
        treePrompt = TreePrompt(kind: .rename(path: path), name: name, selection: 0..<end)
    }

    /// Move to Trash on this Mac, Delete on a remote host. Here the item goes at once unless a buffer of it holds unsaved
    /// changes; there the prompt asks first, naming the item.
    public func beginTrash(_ path: String) {
        let name = URL.hostPath(path).lastPathComponent
        let dirty = openPaths(under: path).filter { documents[$0]?.isDirty == true }
        if treeUsesTrash, dirty.isEmpty {
            track { [weak self] in
                if let message = await self?.performDelete(path) { self?.report(message) }
            }
            return
        }
        let unsaved = dirty.isEmpty ? "" : " Its unsaved changes are lost."
        let question = treeUsesTrash
            ? "Move \u{201C}\(name)\u{201D} to the Trash?\(unsaved)"
            : "Delete \u{201C}\(name)\u{201D} from the server? This can't be undone.\(unsaved)"
        treePrompt = TreePrompt(kind: .confirmDelete(path: path), question: question)
    }

    public func cancelTreePrompt() { treePrompt = nil }

    /// Runs the open prompt: validates the name, does the file operation through the host, and closes the prompt. A name
    /// that can't be used, or an operation that fails, leaves the prompt open with the reason in `error`.
    public func submitTreePrompt() async {
        guard let prompt = treePrompt, !prompt.busy else { return }
        prompt.busy = true
        defer { prompt.busy = false }
        let error: String?
        switch prompt.kind {
        case .newFile(let parent): error = await createEntry(named: prompt.name, in: parent, folder: false)
        case .newFolder(let parent): error = await createEntry(named: prompt.name, in: parent, folder: true)
        case .rename(let path): error = await renameEntry(path, to: prompt.name)
        case .confirmDelete(let path): error = await performDelete(path)
        }
        guard treePrompt === prompt else { return }
        if let error { prompt.error = error } else { treePrompt = nil }
    }

    // MARK: Operations

    /// Why `name` can't name a file in `folder`, or nil. `except` is the entry being renamed (the same name is not a clash).
    private func nameProblem(_ name: String, in folder: String, except: String? = nil) async -> String? {
        if name.isEmpty { return "Enter a name." }
        if name == "." || name == ".." || name.contains("/") || name.contains("\0") { return "\u{201C}\(name)\u{201D} is not a valid name." }
        let path = Self.join(folder, name)
        if path == except { return nil }
        // A rename that only changes the case names the same file on a case-insensitive disk.
        if let except, except.lowercased() == path.lowercased() { return nil }
        if await host.fs.kind(hostURL(path)) != .missing { return "\u{201C}\(name)\u{201D} already exists here." }
        return nil
    }

    /// New File / New Folder. The new file opens in the focused group, takes the keyboard, and the tree reveals and
    /// selects it. Returns an error for the prompt, nil on success.
    func createEntry(named raw: String, in folder: String, folder isFolder: Bool) async -> String? {
        let name = raw.trimmingCharacters(in: .whitespaces)
        do { try refuseWhileRemoteReadOnly() } catch { return error.localizedDescription }
        if let problem = await nameProblem(name, in: folder) { return problem }
        let path = Self.join(folder, name)
        do {
            if isFolder {
                try await host.fs.createDirectory(hostURL(path))
                fileTree.extraFolders.insert(path)
            } else {
                if !folder.isEmpty { try await host.fs.createDirectory(hostURL(folder)) }
                try await host.fs.write(Data(), to: hostURL(path), mode: nil)
            }
        } catch {
            return "Can't create \u{201C}\(name)\u{201D}: \(error.localizedDescription)"
        }
        await refreshFileTreeNow()
        selectInTree(path)
        if !isFolder { requestOpen(path, focus: true, in: defaultPane) }
        return nil
    }

    /// Rename of the file or folder at `path`. Open tabs of it (or under it) follow to the new path in place, keeping
    /// their text: a buffer with unsaved changes is saved first, so the moved file holds it. Returns an error for the
    /// prompt, nil on success.
    func renameEntry(_ path: String, to raw: String) async -> String? {
        let name = raw.trimmingCharacters(in: .whitespaces)
        do { try refuseWhileRemoteReadOnly() } catch { return error.localizedDescription }
        let folder = FileTreeSnapshot.parentPath(path)
        if name == URL.hostPath(path).lastPathComponent { return nil }
        if let problem = await nameProblem(name, in: folder, except: path) { return problem }
        let new = Self.join(folder, name)
        let affected = openPaths(under: path)
        for open in affected where documents[open]?.isDirty == true {
            do { try await save(open) } catch { return "Can't save \(title(of: open)) before renaming: \(error.localizedDescription)" }
        }
        do { try await host.fs.move(hostURL(path), to: hostURL(new)) } catch {
            return "Can't rename \u{201C}\(URL.hostPath(path).lastPathComponent)\u{201D}: \(error.localizedDescription)"
        }
        let moved = fileTree.extraFolders.filter { $0 == path || $0.hasPrefix(path + "/") }
        fileTree.extraFolders.subtract(moved)
        fileTree.extraFolders.formUnion(moved.map { new + $0.dropFirst(path.count) })
        for old in affected {
            let target = new + old.dropFirst(path.count)
            for pane in panesHolding(old) {
                let active = activeTab(in: pane)
                await replaceTab(old, with: target, in: pane)
                if let active, active != old { setActive(active, in: pane) }
            }
        }
        await refreshFileTreeNow()
        selectInTree(new)
        return nil
    }

    /// Move to Trash (this Mac) or delete (a remote host) of `path`, then close the tabs of it. A buffer with unsaved
    /// changes is dropped: the caller asked first. Returns an error for the prompt, nil on success.
    @discardableResult
    func performDelete(_ path: String) async -> String? {
        do { try refuseWhileRemoteReadOnly() } catch { return error.localizedDescription }
        let url = hostURL(path)
        do {
            if treeUsesTrash { try await trashLocalItem(url) } else { try await host.fs.remove(url) }
        } catch {
            return "Can't delete \u{201C}\(URL.hostPath(path).lastPathComponent)\u{201D}: \(error.localizedDescription)"
        }
        for open in openPaths(under: path) {
            for pane in panesHolding(open) { discardTab(open, in: pane) }
        }
        fileTree.extraFolders = fileTree.extraFolders.filter { $0 != path && !$0.hasPrefix(path + "/") }
        if let selected = fileTreeSelection, selected == path || selected.hasPrefix(path + "/") { fileTreeSelection = nil }
        await refreshFileTreeNow()
        return nil
    }

    /// The open file paths that are `path` or lie under it, sorted. Untitled tabs are never among them.
    func openPaths(under path: String) -> [String] {
        heldPaths().filter { untitledNumbers[$0] == nil && ($0 == path || $0.hasPrefix(path + "/")) }.sorted()
    }

    /// Closes the tab without saving it, and the document with the last tab that held it.
    func discardTab(_ path: String, in pane: PaneID) {
        guard tabs(in: pane).contains(path) else { return }
        removeTab(path, from: pane)
        releaseDocumentIfUnheld(path)
    }

    /// Reveals `path` in the tree: opens the folders above it, selects it and scrolls to it. Nothing for a path the tree lacks.
    func selectInTree(_ path: String) {
        let before = fileTree.expandedPaths
        guard fileTree.reveal(path) != nil else { return }
        fileTreeSelection = path
        fileTreeScroll?(path)
        if fileTree.expandedPaths != before { noteExpandedFoldersChanged() }
    }
}
