import AlloyCore
import Foundation
import MetalUI

/// The island across the top: room for the traffic lights, a remote project's host (`title-host`: a server icon and the
/// alias), the project's folder name and branch, then the New Session and Quick Open pills. Equatable on the workspace,
/// the quick-open model, the host and the style, so the bodies that read them (the branch) are its only reasons to re-run. The spacer reserves the lights' cluster up front and grows
/// only for a wider reported one, so insets that arrive a frame late and fit the reserve move nothing.
struct TitleIsland: Component, Equatable {
    let workspace: Workspace
    let quickOpen: QuickOpenModel
    let style: AppearanceStyle
    /// The alias of a remote project's host; nil for a local project.
    let hostAlias: String?
    /// The window's repos; with two or more the project name becomes a menu of them.
    var launcher: LauncherModel?
    @Environment(\.titleBarInsets) var titleBarInsets

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.workspace === b.workspace && a.quickOpen === b.quickOpen && a.style == b.style && a.hostAlias == b.hostAlias
            && a.launcher === b.launcher
    }

    var content: some ElementGroup {
        let _ = BodyProbe.hit("TitleIsland")
        let workspace = workspace, quickOpen = quickOpen, style = style
        VStack(spacing: 0) {
        HStack(spacing: 0) {
            Spacer().frame(width: Pixels(Float(style.titleLightsSpacer(rightEdge: Double(titleBarInsets.left.value)))))
            if let hostAlias {
                HStack(spacing: Pixels(4)) {
                    Image(systemName: "server.rack").font(.system(size: 11)).foregroundColor(.mutedInk).accessibilityHidden(true)
                    Text(verbatim: hostAlias).font(size: 13).foregroundColor(.mutedInk)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Server \(hostAlias)")
                .accessibilityIdentifier("title-host")
                Spacer().frame(width: Pixels(8))
            }
            if let launcher, launcher.repos.count >= 2 {
                RepoMenu(launcher: launcher).equatable()
            } else {
                Text(workspace.displayName).font(size: 13)
                    .accessibilityIdentifier("title-project")
            }
            if let branch = workspace.branchName, let coordinator = workspace.gitServices as? GitCoordinator {
                Spacer().frame(width: Pixels(10))
                BranchMenu(coordinator: coordinator, branch: branch).equatable()
            } else if let branch = workspace.branchName {
                Text("\u{2387} \(branch)").font(size: 11).foregroundColor(.mutedInk)
                    .padding(Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(0), left: Pixels(10)))
                    .accessibilityIdentifier("title-branch")
            }
            Spacer()
            Picker("Mode", selection: Binding(get: { workspace.mode }, set: { workspace.setMode($0) })) {
                Text("Chat").accessibilityIdentifier("mode-chat").tag(WorkspaceMode.chat)
                Text("Code").accessibilityIdentifier("mode-code").tag(WorkspaceMode.code)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .segmentedPickerShape(style.buttonShape)
            .accessibilityIdentifier("mode-switch")
            Spacer()
            HStack(spacing: Pixels(6)) {
                if workspace.remoteAgentsOff {
                    Button {} label: { HStack(spacing: 0) { Text("New Session").font(size: 11) } }
                        .buttonStyle(PillButtonStyle(style: style))
                        .disabled(true)
                        .help(workspace.remoteAgentsOffNotice)
                        .accessibilityLabel("New Session")
                        .accessibilityIdentifier("title-new-session")
                } else {
                    pill(style, label: "New Session", id: "title-new-session") {
                        Text("New Session").font(size: 11)
                    } action: {
                        workspace.startNewSession()
                    }
                }
                pill(style, label: "Quick Open", id: "title-quick-open") {
                    Text("Quick Open").font(size: 11)
                } action: {
                    if quickOpen.isShowing { quickOpen.hide() } else { quickOpen.show(workspace: workspace) }
                }
            }
            .padding(Edges(top: Pixels(0), right: Pixels(10), bottom: Pixels(0), left: Pixels(0)))
        }
        .frame(maxWidth: .infinity)
        .frame(height: Pixels(Float(style.titleIslandHeight)))
        .island(style: style, identifier: "island-title")
        }
        // One gutter around the island: with the island's height, the title-bar band the window reserves.
        .padding(style.gutterInsets)
    }

    private func pill<Label: ElementGroup>(_ style: AppearanceStyle, label name: String, id: String, @ElementBuilder label: () -> Label,
                                           action: @escaping @MainActor () -> Void) -> some ElementGroup {
        return Button(action: action) {
            HStack(spacing: 0) { label() }
        }
        .buttonStyle(PillButtonStyle(style: style))
        .accessibilityLabel(name)
        .accessibilityIdentifier(id)
    }
}
