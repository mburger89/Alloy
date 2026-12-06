import AlloyCore
import Foundation

extension CommandCenter {
    /// The hint rows in order, with the title each shows. The mode row is the other mode's command.
    private func hintTitles(mode: WorkspaceMode) -> [(id: String, title: String)] {
        [("session.new", "New Session"), ("file.open", "Open Folder"), ("go.quickOpen", "Quick Open"),
         ("view.commandPalette", "Command Palette"),
         mode == .chat ? ("view.codeMode", "Code Mode") : ("view.chatMode", "Chat Mode"),
         ("file.connect", "Connect to Server"), ("window.new", "New Window"), ("app.settings", "Settings")]
    }

    /// The empty chat's rows: the keys come from the registry's keymap (so an override shows), and a command that is missing or
    /// disabled in this window has no row. Reading the registry's revision and the keymap's makes the view follow a change.
    func emptyChatHints(for workspace: Workspace) -> [EmptyChatHint] {
        let registry = registry
        _ = registry.revision
        _ = registry.keymap.revision
        return hintTitles(mode: workspace.mode).compactMap { row in
            guard let command = registry.command(id: row.id), command.isEnabled() else { return nil }
            return EmptyChatHint(id: row.id, title: row.title, keys: registry.keymap.chord(for: row.id)?.glyphs,
                                 run: { [weak registry] in registry?.run(id: row.id) })
        }
    }
}
