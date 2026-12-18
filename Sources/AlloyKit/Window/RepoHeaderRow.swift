import AlloyCore
import Foundation
import MetalUI

/// One repo's header in the sidebar, shown once the window holds two or more repos: a disclosure triangle, the folder's
/// name, and (folded, with sessions that need the user) a `● N needs you` summary. Tapping it shows the repo; the
/// right-click menu closes it, reveals it in Finder or copies its path.
struct RepoHeaderRow: Component {
    let launcher: LauncherModel
    let repo: OpenRepo
    @Environment(\.clipboard) var clipboard

    var content: some ElementGroup {
        let launcher = launcher, repo = repo, clipboard = clipboard
        let isCurrent = launcher.current === repo
        let needs = repo.needsYouCount
        HStack(spacing: Pixels(4)) {
            Button {
                repo.isCollapsed.toggle()
            } label: {
                Image(systemName: repo.isCollapsed ? "chevron.right" : "chevron.down").font(.system(size: 10))
                    .foregroundColor(.mutedInk).padding(Pixels(4))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(repo.isCollapsed ? "Expand \(repo.workspace.displayName)" : "Collapse \(repo.workspace.displayName)")
            .accessibilityIdentifier("repo-disclosure-\(repo.id)")
            Text(verbatim: repo.workspace.displayName).font(size: 13).lineLimit(1)
            Spacer()
            if repo.isCollapsed, needs > 0 {
                Text(verbatim: "\u{25CF} \(needs) needs you").font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                    .accessibilityIdentifier("repo-attention-\(repo.id)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(inset(8, 4))
        .background(isCurrent ? Color.sessionColor(0).opacity(0.12) : Color.clear)
        .onTapGesture { Task { await launcher.show(repo) } }
        .contextMenu { Self.menuItems(launcher: launcher, repo: repo, clipboard: clipboard) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("repo-header-\(repo.id)")
        .accessibilityLabel(repo.workspace.displayName)
    }

    @MainActor @MenuContentBuilder
    static func menuItems(launcher: LauncherModel, repo: OpenRepo, clipboard: Clipboard) -> some MenuContent {
        Button("Close Repo") { launcher.requestClose(repo) }
            .accessibilityIdentifier("repo-close-\(repo.id)")
        Button("Reveal in Finder") { FileTreeHooks.revealInFinder(repo.workspace.projectRoot) }
            .accessibilityIdentifier("repo-reveal-\(repo.id)")
        Button("Copy Path") { _ = clipboard.write(repo.workspace.projectRoot.path) }
            .accessibilityIdentifier("repo-copy-path-\(repo.id)")
    }
}

/// One repo's sessions under its header. The shown repo's list selects in its workspace as the single-repo sidebar does and
/// handles Delete; another repo's list highlights nothing, and choosing a row there shows that repo and then selects the row.
struct RepoSessionsList: Component {
    let launcher: LauncherModel
    let repo: OpenRepo

    var content: some ElementGroup {
        let launcher = launcher, repo = repo
        let workspace = repo.workspace
        let isCurrent = launcher.current === repo
        let warnings = workspace.coordinationWarnings
        let selection = Binding<Session.ID?>(
            get: { isCurrent ? workspace.selectedSessionID : nil },
            set: { id in
                if isCurrent { workspace.selectedSessionID = id; return }
                guard let id else { return }
                // After the switch returns, so a dormant repo's restore does not overwrite the choice.
                Task { @MainActor in await launcher.select(session: id, in: repo) }
            })
        if isCurrent {
            List(workspace.sessions, selection: selection, rowHeight: Pixels(62)) { session in
                Column { SessionRow(workspace: workspace, session: session, warnings: warnings).equatable() }.tint(Color(ColorToken.accent))
            }
            .tint(.sessionSelection)
            .onKey { event in SidebarView.deleteKey(event, workspace: workspace) }
        } else {
            List(workspace.sessions, selection: selection, rowHeight: Pixels(62)) { session in
                let id = session.id
                Column {
                    SessionRow(workspace: workspace, session: session, warnings: warnings,
                               route: { action in Task { @MainActor in await launcher.perform(action, onSession: id, in: repo) } }).equatable()
                }.tint(Color(ColorToken.accent))
            }
            .tint(.sessionSelection)
        }
    }
}
