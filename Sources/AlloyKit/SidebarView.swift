import AlloyCore
import Foundation
import MetalUI

/// Sessions list, New session button, changed files and any workspace errors.
struct SidebarView: Component {
    let workspace: Workspace
    /// Only handed to the banner child: the sidebar itself never reads the update state.
    var updates: UpdateModel?
    /// The window's repos. With two or more, the sessions list groups under a header per repo; nil (or one repo) is the plain list.
    var launcher: LauncherModel?

    var content: some ElementGroup {
        let _ = BodyProbe.hit("SidebarView")
        // Once per body, for every row below.
        let warnings = workspace.coordinationWarnings
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                SectionHeader(title: "Sessions")
                Spacer()
                if workspace.remoteAgentsOff {
                    // A remote project whose host runs no agents.
                    Button {} label: {
                        Image(systemName: "plus").font(.system(size: 13)).padding(Pixels(4))
                    }
                    .buttonStyle(.plain)
                    .disabled(true)
                    .help(workspace.remoteAgentsOffNotice)
                    .accessibilityLabel("New session")
                    .accessibilityIdentifier("new-session")
                    .padding(inset(6, 0))
                } else {
                    // The "+" starts the default agent (Claude unless one is chosen), as ⌘N does; the chevron beside it picks one.
                    Button {
                        workspace.startNewSession()
                    } label: {
                        Image(systemName: "plus").font(.system(size: 13)).padding(Pixels(4))
                    }
                    .buttonStyle(.plain)
                    .help("New session")
                    .accessibilityLabel("New session")
                    .accessibilityIdentifier("new-session")
                    .padding(inset(6, 0))
                    NewSessionMenu(workspace: workspace)
                }
            }
            if workspace.remoteAgentsOff {
                Text(verbatim: workspace.remoteAgentsOffNotice).font(size: 11).foregroundColor(.mutedInk)
                    .padding(inset(12, 4))
                    .accessibilityIdentifier("sidebar-remote-agents-off")
            }
            ScrollView {
                if let launcher, launcher.repos.count >= 2 {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(launcher.repos) { repo in
                            RepoHeaderRow(launcher: launcher, repo: repo)
                            if !repo.isCollapsed { RepoSessionsList(launcher: launcher, repo: repo) }
                        }
                    }
                } else {
                    List(workspace.sessions, selection: selection, rowHeight: Pixels(62)) { session in
                        // The List's tint is the selection fill; controls inside the row (the rename field) keep the accent.
                        Column { SessionRow(workspace: workspace, session: session, warnings: warnings).equatable() }.tint(Color(ColorToken.accent))
                    }
                    .tint(.sessionSelection)   // MetalUI fills the selected row in the tint, else the accent
                    // Delete / forward-delete on the focused list asks to delete the selected session (the same confirmation as
                    // the menu). This is `onKey`, not `onKeyPress`: MetalUI offers a key to a focused field's editing before `onKey`,
                    // so the rename field (a child of this list) keeps its Delete, while `onKeyPress` on an ancestor would hear it
                    // first. Keys reach only the focused element, so the composer and other fields never get here.
                    .onKey { event in Self.deleteKey(event, workspace: workspace) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            KnowledgeStats(workspace: workspace)
            if let updates { UpdateBanner(model: updates).equatable() }
            Divider()
            ChangedFilesSection(workspace: workspace, warnings: warnings)
            if !workspace.errors.isEmpty {
                ErrorList(errors: workspace.errors)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Delete or forward-delete, with no modifier, on a selected session: ask to delete it. False for any other key.
    static func deleteKey(_ event: KeyEvent, workspace: Workspace) -> Bool {
        guard event.modifiers.isEmpty, let id = workspace.selectedSessionID else { return false }
        guard event.characters == String(KeyEquivalent.delete.character)
                || event.characters == String(KeyEquivalent.deleteForward.character) else { return false }
        workspace.requestDelete(id)
        return true
    }

    private var selection: Binding<Session.ID?> {
        let workspace = workspace
        return Binding(get: { workspace.selectedSessionID }, set: { workspace.selectedSessionID = $0 })
    }
}

struct SectionHeader: Component {
    let title: String
    var content: some ElementGroup {
        Text(title.uppercased()).font(size: 10).foregroundColor(.mutedInk)
            .accessibilityIdentifier("section-header-\(title.lowercased().replacingOccurrences(of: " ", with: "-"))")
            .padding(inset(10, 6))
    }
}

/// The word shown for a session: its status's, except that a dormant one that never had a turn (and is no fork) is "Ready" to
/// type into, not "Paused".
@MainActor func statusWord(_ session: Session) -> String {
    if session.status == .dormant, !session.hasTurn, session.forkSource == nil { return "Ready" }
    return statusWord(session.status)
}

/// The word shown for a status.
func statusWord(_ status: SessionStatus) -> String {
    switch status {
    case .dormant: "Paused"
    case .starting: "Starting"
    case .idle: "Idle"
    case .working: "Working"
    case .awaitingPermission: "Needs approval"
    case .exited: "Exited"
    case .failedToLaunch: "Can't start"
    }
}

/// "Opus" for "claude-opus-5-5"; the raw name when no known family is in it.
func modelShortName(_ model: String) -> String {
    let lower = model.lowercased()
    for family in ["opus", "sonnet", "haiku"] where lower.contains(family) { return family.capitalized }
    return model
}

/// "850 tok" below a thousand, "12.3k tok" from there.
func tokenText(_ count: Int) -> String {
    count < 1000 ? "\(count) tok" : String(format: "%.1fk tok", Double(count) / 1000)
}

/// The mode's display name, or nil for the default mode (and for modes this build does not know).
func modeBadge(_ mode: String?) -> String? {
    guard let mode, let m = PermissionMode(rawValue: mode), m != .default_ else { return nil }
    return m.displayName
}

/// What a session row's menu can do.
enum SessionRowAction { case fork, rename, close, delete }

struct SessionRow: Component {
    let workspace: Workspace
    let session: Session
    var warnings: [CoordinationWarning] = []
    /// Set for a row of a repo that is not shown: every menu action goes through it, so the repo is shown (and live) first.
    var route: (@MainActor (SessionRowAction) -> Void)?
    @State var renaming = false
    @State var draft = ""
    /// The rename field's selection: the whole name when it opens, so typing replaces it.
    @State var renameSelection: Range<Int>?
    @FocusState var renameFocused: Bool

    var content: some ElementGroup {
        let _ = BodyProbe.hit("SessionRow", tag: session.name)
        let id = session.id
        HStack(spacing: Pixels(8)) {
            Circle().fill(Color.sessionColor(session.colorIndex)).frame(width: Pixels(10), height: Pixels(10))
            VStack(alignment: .leading, spacing: Pixels(1)) {
                if renaming {
                    TextField("Name", text: $draft, selectedOffsets: $renameSelection)
                        .onSubmit { commit() }
                        .focused($renameFocused)
                        .onAppear { renameFocused = true }
                        .onChange(of: renameFocused) { old, new in if old && !new { commit() } }
                        .onKeyPress(.escape) { renaming = false; return .handled }
                        .accessibilityIdentifier("rename-\(id.uuidString)")
                } else {
                    Text(session.name).font(size: 13).lineLimit(1)
                        .onTapGesture(count: 2) { beginRename() }
                        .accessibilityIdentifier("session-name-\(id.uuidString)")
                }
                HStack(spacing: Pixels(6)) {
                    // The status word keeps its room (layout priority): the usage figures give way, not "Needs appr...".
                    Text(statusWord(session)).font(size: 11).foregroundColor(.mutedInk).lineLimit(1).layoutPriority(2)
                    if session.backend.isACP {
                        ForEach(Array(Self.usageParts(session).enumerated()), id: \.offset) { _, part in
                            Text(part).font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                        }
                    } else {
                        // Nothing used yet shows no figure (a new session reads "Ready", not "Ready $0.00 0 tok").
                        if session.costUSD > 0 {
                            Text(String(format: "$%.2f", session.costUSD)).font(size: 11).foregroundColor(.mutedInk).lineLimit(1).layoutPriority(1)
                        }
                        if session.totalTokens > 0 {
                            Text(tokenText(session.totalTokens)).font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                                .accessibilityIdentifier("session-tokens-\(id.uuidString)")
                        }
                    }
                }
                HStack(spacing: Pixels(6)) {
                    if session.backend.isACP {
                        Text(Self.agentLine(session)).font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                            .accessibilityIdentifier("session-agent-\(id.uuidString)")
                    } else if let model = session.model {
                        Text(modelShortName(model)).font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                            .accessibilityIdentifier("session-model-\(id.uuidString)")
                    }
                    if session.redundantReads > 0, workspace.settings.shareKnowledge {
                        Text("\(session.redundantReads) re-reads").font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                            .accessibilityIdentifier("session-rereads-\(id.uuidString)")
                    }
                    if let badge = modeBadge(session.permissionMode) {
                        Text(badge).font(size: 10).foregroundColor(.mutedInk)
                            .padding(inset(5, 1))
                            .background(Color.sessionColor(session.colorIndex).opacity(0.15))
                            .accessibilityIdentifier("session-mode-\(id.uuidString)")
                    }
                }
            }
            Spacer()
            if let warning = CoordinationStyle.headline(warnings.filter { $0.sessions.contains(id) }) {
                WarningMark(warning: warning, identifier: "session-warning-\(id.uuidString)")
            }
            Menu {
                Self.menuItems(workspace: workspace, session: session, route: route, beginRename: { beginRename() })
            } label: {
                Text(verbatim: "\u{22EF}").foregroundColor(.mutedInk).padding(Pixels(4))
            }
            .menuIndicator(.hidden)   // the glyph alone; MetalUI's Menu would append " \u{2304}" (MN-AV)
            .background(Color.clear)   // not MetalUI's filled button chrome, which reads as pressed on an unselected row
            .accessibilityLabel("Session menu")
            .accessibilityIdentifier("session-menu-\(id.uuidString)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(inset(10, 4))
        // A right-click on the row opens the same menu as its ⋯ button, for this row (not the selection).
        .contextMenu { Self.menuItems(workspace: workspace, session: session, route: route, beginRename: { beginRename() }) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session-row-\(id.uuidString)")
        .accessibilityLabel(session.name)
    }

    /// The row's actions, shared by the ⋯ button and the right-click menu so the two cannot drift.
    @MainActor @MenuContentBuilder
    static func menuItems(workspace: Workspace, session: Session, route: (@MainActor (SessionRowAction) -> Void)? = nil,
                          beginRename: @escaping @MainActor () -> Void) -> some MenuContent {
        let id = session.id
        Button("Fork") { if let route { route(.fork) } else { Task { await workspace.fork(id, name: nil) } } }
            .disabled(!session.hasConversation || session.backend.isACP)
            .help(session.backend.isACP ? "Not available for \(session.agentName)"
                  : session.hasConversation ? "" : "Nothing to fork yet")
            .accessibilityIdentifier("fork-\(id.uuidString)")
        Button("Rename") { if let route { route(.rename) } else { beginRename() } }
            .accessibilityIdentifier("session-rename-\(id.uuidString)")
        Divider()
        Button("Close Session") { if let route { route(.close) } else { workspace.requestClose(id) } }
            .accessibilityIdentifier("session-close-\(id.uuidString)")
        // SwiftUI draws a destructive menu item plainly too, so MetalUI's plain row matches it (MetalUI ruling MN-AW).
        Button("Delete Session\u{2026}", role: .destructive) { if let route { route(.delete) } else { workspace.requestDelete(id) } }
            .accessibilityIdentifier("session-delete-\(id.uuidString)")
    }

    /// "Codex", or "Codex · GPT-5" once the agent's model is known (its display name when it offered one).
    static func agentLine(_ session: Session) -> String {
        guard let model = session.model, !model.isEmpty else { return session.agentName }
        let name = session.modelOptions.first { $0.id == model }?.name ?? model
        return "\(session.agentName) \u{00B7} \(name)"
    }

    /// Only what the agent reported: cost, context use (`12.3k/200k`), or tokens when it counted them.
    static func usageParts(_ session: Session) -> [String] {
        var parts: [String] = []
        if let u = session.usage {
            if let cost = u.cost, cost > 0 { parts.append((u.currency ?? "USD") == "USD" ? String(format: "$%.2f", cost) : String(format: "%.2f %@", cost, u.currency ?? "")) }
            if let used = u.used, let size = u.size, size > 0 { parts.append("\(shortCount(used))/\(shortCount(size))") }
        }
        if session.totalTokens > 0 { parts.append(tokenText(session.totalTokens)) }
        return parts
    }

    private static func shortCount(_ n: Int) -> String { n < 1000 ? "\(n)" : String(format: "%.1fk", Double(n) / 1000) }

    private func beginRename() {
        draft = session.name
        renameSelection = 0..<session.name.count
        renaming = true
    }

    private func commit() {
        guard renaming else { return }
        workspace.rename(session.id, to: draft)
        renaming = false
    }
}

/// The shared-knowledge totals since Alloy started (they are not saved, so a restart begins again at zero), quiet:
/// how many lookups the notes answered (a lookup of a file nobody has read, or with only stale notes, answers nothing and
/// is not counted), and how many reads repeated what a session or a note already held.
/// Shown only while sharing is on and a count is above zero; with it off nothing is collected that the user could act on.
struct KnowledgeStats: Component {
    let workspace: Workspace

    /// "Saved 5 file reads · 3 repeated reads"; a zero count drops its part, both zero gives nil (hidden).
    static func knowledgeStatsText(served: Int, redundant: Int) -> String? {
        var parts: [String] = []
        if served > 0 { parts.append("Saved \(served) file read\(served == 1 ? "" : "s")") }
        if redundant > 0 { parts.append("\(redundant) repeated read\(redundant == 1 ? "" : "s")") }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    var content: some ElementGroup {
        // Hidden while both counts are zero, as a new session shows no "$0.00 0 tok".
        if workspace.settings.shareKnowledge, workspace.notesServed > 0 || workspace.redundantReads > 0 {
            Text(Self.knowledgeStatsText(served: workspace.notesServed, redundant: workspace.redundantReads) ?? "")
                .font(size: 11).foregroundColor(.mutedInk)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(inset(10, 2))
                .accessibilityIdentifier("knowledge-stats")
        }
    }
}

struct ChangedFilesSection: Component {
    let workspace: Workspace
    var warnings: [CoordinationWarning] = []

    var content: some ElementGroup {
        let files = workspace.changedFiles
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "Changed files")
            if files.isEmpty {
                Text("No changes yet").font(size: 12).foregroundColor(.mutedInk).padding(inset(10, 4))
            }
            ForEach(files, id: \.path) { file in
                ChangedFileRow(workspace: workspace, file: file, warnings: warnings.filter { $0.path == file.path })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Edges(top: 0, right: 0, bottom: Pixels(8), left: 0))
    }
}

struct ChangedFileRow: Component {
    let workspace: Workspace
    let file: ChangedFile
    var warnings: [CoordinationWarning] = []

    var content: some ElementGroup {
        HStack(spacing: Pixels(4)) {
            ForEach(Array(file.authors.enumerated()), id: \.offset) { index, author in
                Circle().fill(color(for: author)).frame(width: Pixels(8), height: Pixels(8))
                    .accessibilityIdentifier("author-dot-\(index)")
            }
            Text(file.path).font(size: 12).lineLimit(1).truncationMode(.middle)
            Spacer()
            if let warning = CoordinationStyle.headline(warnings) {
                WarningMark(warning: warning, identifier: "changed-file-warning-\(file.path)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(inset(10, 3))
        .background(workspace.activeTab == file.path ? Color.sessionColor(0).opacity(0.12) : Color.clear)
        .onTapGesture { workspace.requestOpen(file.path) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("changed-file-\(file.path)")
    }

    private func color(for author: Author) -> Color { authorColor(author, sessions: workspace.sessions) }
}

/// The colour that marks an author: the session's hue, or a fixed one for the user and for outside edits.
@MainActor func authorColor(_ author: Author, sessions: [Session]) -> Color {
    switch author {
    case .session(let id): Color.sessionColor(sessions.first { $0.id == id }?.colorIndex ?? 0)
    case .user: .userAuthor
    case .outside: .outsideAuthor
    }
}

struct ErrorList: Component {
    let errors: [String]

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(4)) {
            ForEach(Array(errors.enumerated()), id: \.offset) { _, message in
                Text(message).font(size: 11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(inset(8, 4))
                    .background(.warningTint)
            }
        }
        .padding(inset(8, 8))
        .accessibilityIdentifier("workspace-errors")
    }
}
