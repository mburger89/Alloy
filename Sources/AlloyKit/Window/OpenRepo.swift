import AlloyCore
import Foundation
import Observation

/// One repo in the window: its workspace and the stores the screen draws it with. The stores live here, not in the
/// screen, so switching repos (which rebuilds the view tree) loses none of a repo's terminals, editor tabs or scroll.
/// A repo added but not shown is dormant: only its session list is read, and `terminal` is never touched.
@MainActor @Observable
public final class OpenRepo: Identifiable {
    public let id = UUID()
    public let workspace: Workspace
    /// False until the repo is first shown: then its server, git and the rest start.
    public internal(set) var isLive: Bool
    /// The sidebar section is folded to its header.
    public var isCollapsed = false
    /// The folder, compared across spellings (trailing slash, symlinks); worked out once.
    let rootKey: String
    /// Files an Open asked for while the repo was dormant; they open, in order, when it is first shown (after its restore).
    @ObservationIgnored var pendingFiles: [String] = []
    /// The repo replaced an unused scratch window (so it is live), and its services and restore have not run yet.
    @ObservationIgnored var awaitingStart = false
    /// The restore that runs after the repo was first shown; opens that arrive meanwhile wait for it.
    @ObservationIgnored var restoring: Task<Void, Never>?

    @ObservationIgnored let store = SessionUIStore()
    @ObservationIgnored let panel = CodePanelStore()
    @ObservationIgnored let splitStore: UIStateSplitStore
    @ObservationIgnored var makeTerminal: @MainActor (Workspace) -> TerminalPanelStore
    @ObservationIgnored private var madeTerminal: TerminalPanelStore?

    /// The terminal panel's store, made on first use (a dormant repo never asks for it).
    var terminal: TerminalPanelStore {
        if let madeTerminal { return madeTerminal }
        let made = makeTerminal(workspace)
        madeTerminal = made
        return made
    }

    init(workspace: Workspace, isLive: Bool, terminal: TerminalPanelStore? = nil,
         makeTerminal: @escaping @MainActor (Workspace) -> TerminalPanelStore = TerminalPanelStore.forWindow) {
        self.workspace = workspace
        self.rootKey = Self.key(workspace.projectRoot)
        self.isLive = isLive
        self.makeTerminal = makeTerminal
        self.madeTerminal = terminal
        self.splitStore = UIStateSplitStore(workspace: workspace)
    }

    /// The sessions that need the user's attention now.
    public var needsYouCount: Int { workspace.sessions.filter(\.needsYou).count }

    /// A path compared across spellings (trailing slash, symlinks, `/private`). Links resolve on the deepest part that exists and the
    /// rest is appended, so a file that is not on disk yet spells like its folder does.
    static func key(_ url: URL) -> String {
        // host-local: link resolution on this Mac's disk (a remote project's key is only compared with its own)
        var base = url.standardizedFileURL
        var rest: [String] = []
        // host-local: as above
        while base.path != "/", !FileManager.default.fileExists(atPath: base.path) {
            rest.insert(base.lastPathComponent, at: 0)
            base = base.deletingLastPathComponent()
        }
        // host-local: as above
        var path = base.resolvingSymlinksInPath().standardizedFileURL.path
        for part in rest { path += (path.hasSuffix("/") ? "" : "/") + part }
        return path
    }
}
