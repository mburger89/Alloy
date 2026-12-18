import AlloyCore
import Foundation
import MetalUI

/// The title island's project name when the window holds two or more repos: a menu of the open repos (a check on the
/// current one, `● needs you` on a repo with sessions that want the user), then Open…. A dot beside it says a repo
/// other than the shown one needs you. Choosing a repo shows it, in Chat or Code mode alike.
struct RepoMenu: Component, Equatable {
    let launcher: LauncherModel

    nonisolated static func == (a: Self, b: Self) -> Bool { a.launcher === b.launcher }

    var content: some ElementGroup {
        let _ = BodyProbe.hit("RepoMenu")
        let launcher = launcher
        let repos = launcher.repos, current = launcher.current
        let attention = repos.contains { $0 !== current && $0.needsYouCount > 0 }
        let open = Binding<Bool>(get: { launcher.repoMenuOpen }, set: { launcher.repoMenuOpen = $0 })
        HStack(spacing: Pixels(5)) {
            Menu(isPresented: open, content: {
                for (index, repo) in repos.enumerated() {
                    let suffix = repo.needsYouCount > 0 ? "  \u{25CF} needs you" : ""
                    Toggle("\(repo.workspace.displayName)\(suffix)", isOn: Binding(
                        get: { launcher.current === repo },
                        set: { _ in Task { await launcher.show(repo) } }))
                        .accessibilityIdentifier("title-repo-item-\(index)")
                }
                Divider()
                Button("Open\u{2026}") { launcher.openFromRepoMenu?() }
                    .accessibilityIdentifier("title-repo-open")
            }, label: {
                Text("\(current?.workspace.displayName ?? "") \u{2304}").font(size: 13)
            })
            .accessibilityIdentifier("title-repo-menu")
            if attention {
                Image(systemName: "circle.fill").font(.system(size: 7)).foregroundColor(.warningInk)
                    .accessibilityLabel("A repo needs you")
                    .accessibilityIdentifier("title-repo-attention")
            }
        }
    }
}
