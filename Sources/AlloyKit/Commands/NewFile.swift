import AlloyCore
import Foundation

extension CommandCenter {
    /// The first save of an Untitled tab: asks where (the project folder, named "Untitled"), writes the text, and turns the
    /// tab into that file in place (see `Workspace.saveUntitled`). A file outside every repo of this window adds the project it belongs to, as Open… does.
    /// Returns false when the dialog was cancelled or the write failed (the tab is untouched), true once it is saved.
    /// In a remote window the place is chosen on the server (`chooseRemoteSaveTarget`), never with this Mac's panel.
    @discardableResult
    func saveUntitledTab(_ key: String, in workspace: Workspace) async -> Bool {
        guard workspace.isUntitled(key), let pane = workspace.paneHolding(key) else { return false }
        let target: URL, replacing: FileStamp?
        if case .remote(let alias) = workspace.host.id {
            let request = RemoteSaveRequest(fs: workspace.host.fs, alias: alias, root: workspace.projectRoot,
                                            folder: workspace.projectRoot, name: "Untitled")
            guard let chosen = await chooseRemoteSaveTarget(request) else { return false }
            (target, replacing) = (chosen.url, chosen.replacing)
        } else {
            guard let chosen = await chooseSaveURL("Untitled", workspace.projectRoot) else { return false }
            (target, replacing) = (chosen, nil)
        }
        // The dialog is async: the tab may have gone meanwhile (closed, or dropped by another answer).
        guard workspace.isUntitled(key), let pane = workspace.paneHolding(key) ?? Optional(pane) else { return false }
        do {
            // Only a local project opens a file outside it, in this window (its repo is added): a remote window's path is the
            // server's, and `saveUntitled` refuses such a target there before writing.
            if let outside = try await workspace.saveUntitled(key, to: target, in: pane, replacing: replacing),
               workspace.host.id == .local {
                openOutsideProject(outside)
            }
            return true
        } catch {
            return false
        }
    }

    /// ⌘N: a new Untitled tab in the focused code group; Chat mode switches to the code view first, as Open… does.
    func newFile(in workspace: Workspace) {
        if workspace.mode != .code { workspace.setMode(.code) }
        workspace.newUntitled(in: workspace.defaultPane)
    }
}
