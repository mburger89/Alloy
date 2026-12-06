import Foundation

/// New Window's scratch workspace: a chat with no project folder yet. The folder (`<data dir>/Alloy/Scratch/Untitled-<date>-<n>`)
/// is made at the first prompt, through the host's file system, and never gets a git repository.
extension Workspace {
    /// Marks this workspace as a scratch window. Call it once, before the first session.
    public func enterScratchMode() { isScratch = true }

    /// A scratch window whose folder is not made yet.
    var scratchPending: Bool { isScratch && !scratchFolderCreated }

    /// Whether the scratch window has a conversation: any session shows a message (a prompt whose folder could not be made too), so
    /// its work is not to be thrown away by switching the window to another project.
    public var hasScratchConversation: Bool { isScratch && sessions.contains { !$0.isTranscriptEmpty || $0.hasConversation } }

    /// What the title shows: "Untitled" in a scratch window, "Untitled (<date>)" for a scratch folder opened later from Recents,
    /// else the folder's name.
    public var displayName: String {
        if isScratch { return "Untitled" }
        let name = projectRoot.lastPathComponent
        return ScratchFolder.displayTitle(forFolderName: name) ?? name
    }

    /// The scratch window's first session, ready for typing: selected, dormant (nothing runs and nothing is written until the first
    /// prompt) and with the composer asked to take focus.
    @discardableResult
    public func openScratchSession() async -> Session {
        let s = await newSessionFromUser(name: "Session 1")
        composerFocusRequest = s.id
        return s
    }

    /// Makes the scratch folder before the first launch. The name was claimed when the process started (`ScratchFolder.claim`), so the
    /// creation is exclusive only as a safety net: a folder that exists anyway is an error shown in the window, never a move to
    /// another name. Every launch that arrives while the folder is being made waits on the same creation, so it is made, saved and
    /// announced once. Fails the launch, visibly; the window then stays unused and the next prompt tries again. True to go on.
    func createScratchFolder(for s: Session) async -> Bool {
        guard scratchPending else { return true }
        let creation: Task<String?, Never>
        if let running = scratchCreation { creation = running } else {
            creation = Task { await makeScratchFolder() }
            scratchCreation = creation
        }
        let failure = await creation.value
        scratchCreation = nil
        if let failure {
            failLaunch(s, failure)
            return false
        }
        return true
    }

    /// The creation itself; a message when it failed.
    private func makeScratchFolder() async -> String? {
        do {
            guard try await host.fs.createDirectoryExclusively(projectRoot) else {
                return "Could not create the scratch folder: \(projectRoot.lastPathComponent) already exists."
            }
        } catch {
            return "Could not create the scratch folder: \(error.localizedDescription)"
        }
        scratchFolderCreated = true
        // The window now has a project folder, so its session list and window state may be saved.
        persistSessions()
        onScratchFolderCreated?(projectRoot)
        return nil
    }
}

/// One row of the empty chat's shortcut list: what the command is called there, the keys it has now (nil when unbound) and what a
/// click runs.
public struct EmptyChatHint: Identifiable {
    /// The command's id, e.g. `session.new`.
    public let id: String
    public let title: String
    public let keys: String?
    public let run: @MainActor () -> Void

    public init(id: String, title: String, keys: String?, run: @escaping @MainActor () -> Void) {
        self.id = id; self.title = title; self.keys = keys; self.run = run
    }
}
