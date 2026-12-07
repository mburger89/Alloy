import AlloyCore
import Foundation
import MetalUI

let fileTreeFontSize: Double = 12
let fileTreeIconSize: Double = 11
let fileTreeMarkSize = Pixels(7)
let fileTreeRowGap = Pixels(6)
let fileTreeNoteText = "Large project: the tree lists only part of the files."

/// Code mode's file tree: folders first, each folder open or closed by `FileTreeModel`, a colour dot on the files and
/// folders the ledger says changed. Return and double-click open a file in the focused group.
struct FileTreeView: Component {
    let workspace: Workspace
    @Environment(\.clipboard) var clipboard

    private var selection: Binding<String?> {
        let workspace = workspace
        return Binding(get: { workspace.fileTreeSelection }, set: { workspace.fileTreeSelection = $0 })
    }

    var content: some ElementGroup {
        let _ = BodyProbe.hit("FileTreeView")
        let workspace = workspace, clipboard = clipboard
        let tree = workspace.fileTree
        let roots = tree.snapshot.children(of: "")
        VStack(alignment: .leading, spacing: 0) {
            if let prompt = workspace.treePrompt {
                TreePromptBar(workspace: workspace, prompt: prompt)
            }
            ScrollViewReader { proxy in
                ProposalScrollView {
                    List(selection: selection) {
                        ForEach(roots, id: \.path) { FileTreeNodeRow(workspace: workspace, entry: $0) }
                    }
                    // The selected row's fill is the pale selection tint, as on the sessions list: its text keeps 4.5:1
                    // in every theme, where the full accent fill did not (the default MetalUI fill is the accent).
                    .tint(.sessionSelection)
                    .contextMenu(forSelectionType: String.self, menu: { paths in
                        Self.menu(workspace: workspace, clipboard: clipboard, paths: paths)
                    }, primaryAction: { paths in
                        // The user asked for this file: its editor takes the keyboard, as after Quick Open.
                        for path in paths.sorted() where workspace.fileTree.snapshot.contains(path) && !workspace.fileTree.snapshot.isFolder(path) {
                            workspace.requestOpen(path, focus: true, in: workspace.defaultPane)
                        }
                    })
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Below the last row the list has no area of its own: a right-click there offers New File and New Folder at the root.
                .contextMenu {
                    Button("New File\u{2026}") { workspace.beginNewFile(near: nil) }
                    Button("New Folder\u{2026}") { workspace.beginNewFolder(near: nil) }
                }
                .onAppear { workspace.fileTreeScroll = { proxy.scrollTo($0) } }
            }
            if tree.snapshot.truncated {
                Text(verbatim: fileTreeNoteText).font(size: fileTreeFontSize).foregroundColor(.mutedInk)
                    .padding(inset(12, 8))
                    .accessibilityIdentifier("file-tree-truncated")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { workspace.fileTreeViewAppeared() }
        .onDisappear { workspace.fileTreeViewDisappeared() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-tree")
    }

    /// The right-click menu. A row's menu works on that row; the empty space's offers New File and New Folder at the root.
    @MainActor @MenuContentBuilder
    static func menu(workspace: Workspace, clipboard: Clipboard, paths: Set<String>) -> some MenuContent {
        let target: String? = paths.count == 1 ? paths.first : nil
        Button("New File\u{2026}") { workspace.beginNewFile(near: target) }
        Button("New Folder\u{2026}") { workspace.beginNewFolder(near: target) }
        if let target {
            Divider()
            Button("Rename\u{2026}") { workspace.beginRename(target) }
            Button(workspace.treeUsesTrash ? "Move to Trash" : "Delete\u{2026}") { workspace.beginTrash(target) }
            Divider()
            if workspace.treeUsesTrash {
                Button("Reveal in Finder") { FileTreeHooks.revealInFinder(URL.hostPath(workspace.absolutePath(of: target))) }
            }
            Button("Copy Path") { _ = clipboard.write(workspace.absolutePath(of: target)) }
            Button("Copy Relative Path") { _ = clipboard.write(target) }
        }
    }
}

/// What the tree does with the system, set by `main.swift` so tests never launch Finder.
@MainActor public enum FileTreeHooks {
    /// Shows the item in a Finder window, selected.
    public static var revealInFinder: (URL) -> Void = { _ in }
}

/// The tree's one prompt, above the list: a name field with its error and Create / Rename, or a question with Delete.
/// Return submits, Esc cancels, and the field takes the keyboard when it appears.
struct TreePromptBar: Component {
    let workspace: Workspace
    let prompt: TreePrompt
    @FocusState var focused: Bool

    var content: some ElementGroup {
        let workspace = workspace, prompt = prompt
        let submit = { _ = workspace.track { await workspace.submitTreePrompt() } }
        VStack(alignment: .leading, spacing: Pixels(6)) {
            if prompt.asksForName {
                Text(verbatim: prompt.title).font(size: fileTreeFontSize).foregroundColor(.mutedInk)
                TextField("Name", text: Binding(get: { prompt.name }, set: { prompt.name = $0; prompt.error = nil }),
                          selectedOffsets: Binding(get: { prompt.selection }, set: { prompt.selection = $0 }))
                    .onSubmit { submit() }
                    .focused($focused)
                    .onAppear { focused = true }
                    .onKeyPress(.escape) { workspace.cancelTreePrompt(); return .handled }
                    .accessibilityIdentifier("file-tree-prompt-field")
                    .frame(maxWidth: .infinity, minHeight: Pixels(24))
            } else {
                Text(verbatim: prompt.question).font(size: fileTreeFontSize)
                    .accessibilityIdentifier("file-tree-prompt-question")
                    // A question has no text field to take the keys: the bar takes them, so Esc cancels and Return confirms.
                    .focusable()
                    .focused($focused)
                    .onAppear { focused = true }
                    .onKeyPress(.escape) { workspace.cancelTreePrompt(); return .handled }
                    .onKeyPress(.return) { submit(); return .handled }
            }
            if let error = prompt.error {
                Text(verbatim: error).font(size: 11).foregroundColor(.diagnosticError)
                    .accessibilityIdentifier("file-tree-prompt-error")
            }
            HStack(spacing: Pixels(6)) {
                Button(prompt.confirmTitle) { submit() }
                    .accessibilityIdentifier("file-tree-prompt-confirm")
                Button("Cancel") { workspace.cancelTreePrompt() }
                    .accessibilityIdentifier("file-tree-prompt-cancel")
            }
        }
        .padding(inset(12, 8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-tree-prompt")
    }
}

/// One row: a folder is a disclosure over its children, a file a plain row. Everything conditional lives here, never
/// directly in the `List`, so the list stays lazy and selectable.
struct FileTreeNodeRow: Component {
    let workspace: Workspace
    let entry: FileTreeEntry

    @ElementBuilder var content: some ElementGroup {
        if entry.isFolder {
            let expansion = workspace.fileTree.expansion(for: entry.path)
            let expanded = Binding(get: { expansion.isExpanded }, set: { [workspace] value in
                guard expansion.isExpanded != value else { return }
                expansion.isExpanded = value
                workspace.noteExpandedFoldersChanged()
            })
            DisclosureGroup(isExpanded: expanded) {
                ForEach(workspace.fileTree.snapshot.children(of: entry.path), id: \.path) {
                    FileTreeNodeRow(workspace: workspace, entry: $0)
                }
            } label: {
                // A click on a folder's name toggles it as the chevron does. The tap runs beside the List's own row
                // click, so the row still selects and takes ⌘/⇧ extension; files get no tap.
                FileTreeLabel(workspace: workspace, entry: entry).equatable()
                    .simultaneousGesture(TapGesture().onEnded { expanded.wrappedValue.toggle() })
            }
        } else {
            FileTreeLabel(workspace: workspace, entry: entry).equatable()
        }
    }
}

/// The icon, the name and the change mark of one entry. It is `Equatable` and used with `.equatable()`, so a git status
/// change re-runs the one label that reads that row's cell, not the labels around it.
struct FileTreeLabel: Component, Equatable {
    let workspace: Workspace
    let entry: FileTreeEntry
    /// `.increased` on a selected row, focused or not, `.standard` otherwise: only the old and the new row re-run on a selection change.
    @Environment(\.backgroundProminence) var prominence

    nonisolated static func == (a: Self, b: Self) -> Bool { a.workspace === b.workspace && a.entry == b.entry }

    var content: some ProposalElementGroup {
        let _ = BodyProbe.hit("FileTreeLabel", tag: entry.path)
        let mark = workspace.fileTree.marks[entry.path]
        // Only this row's cell is read, so a status change re-runs this label and no other.
        let gitStatus = (workspace.gitServices as? GitCoordinator)?.tree.cell(for: entry.path).status
        // A selected row's name takes the primary text colour, as on the sessions list's selection: a git colour
        // (orange for untracked) does not hold contrast on the selection fill. The change dot stays.
        let selected = prominence == .increased
        HStack(spacing: fileTreeRowGap) {
            Image(systemName: entry.isFolder ? "folder" : "doc").font(.system(size: fileTreeIconSize)).foregroundColor(.mutedInk)
            Text(verbatim: entry.name).font(size: fileTreeFontSize).foregroundColor(Self.nameColor(gitStatus, selected: selected))
            Spacer()
            if let mark {
                Circle().fill(Self.color(mark, sessions: workspace.sessions)).frame(width: fileTreeMarkSize, height: fileTreeMarkSize)
                    .accessibilityIdentifier("file-tree-mark-\(entry.path)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-tree-row-\(entry.path)")
        .accessibilityValue(gitStatus?.accessibilityName ?? "")
    }

    /// The name's colour: the selection's text colour on a selected row, else the git status colour.
    @MainActor static func nameColor(_ status: GitDisplayStatus?, selected: Bool) -> Color? {
        selected ? Color(.textPrimary) : gitColor(status)
    }

    /// The name's colour for a git status; nil keeps the row's own text colour.
    @MainActor static func gitColor(_ status: GitDisplayStatus?) -> Color? {
        switch status {
        case .modified: .gitModifiedInk
        case .added: .gitAddedInk
        case .renamed: .gitRenamedInk
        case .untracked: .gitUntrackedInk
        case .conflicted: .gitConflictInk
        case .ignored: .gitIgnoredInk
        case nil: nil
        }
    }

    @MainActor static func color(_ mark: ChangeMark, sessions: [Session]) -> Color {
        switch mark {
        case .author(let author): authorColor(author, sessions: sessions)
        case .mixed: .mutedInk
        }
    }
}
