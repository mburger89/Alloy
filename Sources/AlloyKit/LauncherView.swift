import AlloyCore
import Foundation
import MetalUI
import Observation

/// The window's root before and after a project is chosen: a chooser until `workspace` is set, then the app.
@MainActor @Observable
public final class LauncherModel {
    public private(set) var workspace: Workspace?
    /// Why the last folder was refused; shown in an alert.
    public var message: String?
    /// Presents the open-folder panel (set by the entry point).
    public var chooseFolder: (@MainActor () -> Void)?
    /// Projects opened lately, newest first, listed on the chooser.
    public var recents: [RecentProject] = []
    /// Opens a recent project: a local one in this window, a remote one in a new Alloy (set by the entry point).
    public var openRecent: (@MainActor (RecentProject) -> Void)?
    /// A line shown on the chooser, for what the launch could not do.
    public var notice: String?
    /// The remote project this window is opening: while it connects, the chooser shows its progress with Cancel.
    public var remoteOpening: RemoteWindow?
    /// Runs when a shutdown has stopped every session, just before the quit or close is allowed.
    public var onShutdownComplete: (@MainActor () -> Void)?
    /// A remote window's connection: ended last, after the final saves went through it (and at once when the window
    /// closes before it had a project). Nil in a local window.
    public var disconnect: (@MainActor () async -> Void)?
    /// The folder on this Mac that "Save Copies to This Mac…" writes to (set by the entry point: the folder panel); nil for
    /// Cancel.
    public var chooseCopiesFolder: (@MainActor () async -> URL?)?
    /// The remote window's server-side pickers (save, open). They are windows of their own, so a shutdown closes them
    /// without a choice: none outlives its project window.
    public var remotePickers: [RemoteSavePanelController] = []

    public init(workspace: Workspace? = nil) { self.workspace = workspace }

    public func adopt(_ workspace: Workspace) { self.workspace = workspace }

    /// Gives this window `new` as its project when that throws nothing away: the chooser has no workspace to lose, and a scratch
    /// window with no message is stopped (nothing of it was made). A scratch window that holds a conversation, a prompt whose folder
    /// could not be made included, or a project window is left as it is and this returns false, so the caller opens a new window.
    /// Decided here, on the main actor, right before the swap, so a prompt sent while the project was being made is not lost.
    @discardableResult
    public func replaceScratch(with new: Workspace) -> Bool {
        let old = workspace
        if let old, !old.isScratch || old.hasScratchConversation { return false }
        adopt(new)
        if let old { Task { await old.stopAll() } }
        return true
    }

    /// Whether a shutdown (window close or quit) is already running.
    private var shuttingDown = false
    /// Every close or quit reply waiting on the running shutdown; all are called when it finishes.
    private var pendingReplies: [@MainActor (Bool) -> Void] = []

    /// Answers a close or quit request. With sessions to stop it replies `.later`, awaits
    /// `workspace.saveAll()` (unsaved typing reaches disk) and then `workspace.stopAll()` (every `claude` exits first), then calls `reply(true)`.
    public func shutdownRequested(reply: @escaping @MainActor (Bool) -> Void) -> CloseRequestReply {
        guard let workspace else {
            guard let disconnect else { return .now }
            // A remote window still connecting: end the connection, then go.
            pendingReplies.append(reply)
            guard !shuttingDown else { return .later }
            shuttingDown = true
            Task { @MainActor [weak self] in
                await disconnect()
                guard let self else { return }
                let replies = pendingReplies
                pendingReplies = []
                shuttingDown = false
                for r in replies { r(true) }
            }
            return .later
        }
        pendingReplies.append(reply)
        guard !shuttingDown else { return .later }
        // One alert covers every request that arrives while it is open.
        guard quitPrompt == nil, unsavedPrompt == nil, !askingAboutUntitled, !checkingRemoteSaves else { return .later }
        // Untitled tabs with text ask first (Save… / Don't Save / Cancel), in tab order; a Cancel stops the quit.
        let untitled = workspace.untitledKeysWithText()
        if !untitled.isEmpty {
            askingAboutUntitled = true
            Task { @MainActor [weak self] in
                for key in untitled {
                    guard await workspace.resolveUntitled(key) else {
                        self?.askingAboutUntitled = false
                        self?.refuseWaitingRequests()
                        return
                    }
                }
                self?.askingAboutUntitled = false
                self?.continueShutdown(workspace)
            }
            return .later
        }
        continueShutdown(workspace)
        return .later
    }

    /// True while the Untitled tabs are being asked about, so a second request waits on the same answers.
    private var askingAboutUntitled = false

    /// The busy-terminal check, then the shutdown itself.
    private func continueShutdown(_ workspace: Workspace) {
        let busy = workspace.busyTerminalCount?() ?? 0
        if busy > 0 {
            quitPrompt = busy == 1
                ? "1 terminal is running a process. Quit anyway?"
                : "\(busy) terminals are running a process. Quit anyway?"
            return
        }
        saveRemoteThenShutDown(workspace)
    }

    /// Replies `false` to every waiting close or quit request.
    private func refuseWaitingRequests() {
        let replies = pendingReplies
        pendingReplies = []
        for r in replies { r(false) }
    }

    /// Non-nil while the busy-terminal alert is showing; its text is the alert message.
    public private(set) var quitPrompt: String?

    /// The alert's answer. Quit runs the normal shutdown; Cancel refuses every waiting request and does nothing else.
    public func answerQuitPrompt(_ quit: Bool) {
        guard quitPrompt != nil else { return }
        quitPrompt = nil
        if quit, let workspace {
            saveRemoteThenShutDown(workspace)
        } else {
            refuseWaitingRequests()
        }
    }

    // MARK: Unsaved edits a remote window can't save

    /// Non-nil while the "can't be saved" alert shows: a remote window is closing with edits its server can't take now.
    public private(set) var unsavedPrompt: UnsavedPrompt?
    /// True while a remote window's closing saves run, so a second request waits on them.
    private var checkingRemoteSaves = false

    /// A remote window saves first and asks about what it couldn't save (read-only, or a save that threw), before anything
    /// stops. A local window goes straight to the shutdown, which saves as it always did.
    private func saveRemoteThenShutDown(_ workspace: Workspace) {
        guard case .remote(let alias) = workspace.host.id else { beginShutdown(workspace); return }
        checkingRemoteSaves = true
        Task { @MainActor [weak self] in
            let unsaved = await workspace.saveForClosing()
            guard let self else { return }
            checkingRemoteSaves = false
            if unsaved.isEmpty { beginShutdown(workspace) } else { unsavedPrompt = UnsavedPrompt(paths: unsaved, host: alias) }
        }
    }

    /// The alert's answer. Keep Window Open refuses every waiting request; Discard Changes closes without saving those files;
    /// Save Copies to This Mac… asks for a folder here, writes each buffer there, then closes without saving them to the
    /// server (Cancel in the folder panel keeps the window open; a copy that can't be written asks again, saying why).
    public func answerUnsavedPrompt(_ answer: UnsavedPrompt.Answer) {
        guard let prompt = unsavedPrompt, let workspace else { return }
        unsavedPrompt = nil
        switch answer {
        case .keepOpen:
            refuseWaitingRequests()
        case .discard:
            beginShutdown(workspace, skipping: Set(prompt.paths))
        case .saveCopies:
            checkingRemoteSaves = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { checkingRemoteSaves = false }
                guard let folder = await chooseCopiesFolder?() else { refuseWaitingRequests(); return }
                do {
                    try UnsavedPrompt.writeCopies(of: prompt.paths, from: workspace, to: folder)
                    beginShutdown(workspace, skipping: Set(prompt.paths))
                } catch {
                    var again = prompt
                    again.failure = "Couldn't save the copies to \(folder.lastPathComponent): \(error.localizedDescription)"
                    unsavedPrompt = again
                }
            }
        }
    }

    /// The alert went away without a button (a button's action has already run and cleared the prompt): Keep Window Open.
    public func unsavedPromptDismissed() {
        answerUnsavedPrompt(.keepOpen)
    }

    private func beginShutdown(_ workspace: Workspace, skipping discarded: Set<String> = []) {
        shuttingDown = true
        for picker in remotePickers { picker.dismiss() }
        Task { @MainActor [weak self] in
            await workspace.saveAll(skipping: discarded)
            await workspace.stopAll()
            // A tool result that arrived while the sessions stopped may have changed an open file.
            await workspace.settle()
            await workspace.saveAll(skipping: discarded)
            // Let the ledger write for those saves finish before the app is told it may quit.
            await workspace.settle()
            await self?.disconnect?()
            guard let self else { return }
            // Every session has stopped: a waiting update may now install as the app exits.
            onShutdownComplete?()
            let replies = pendingReplies
            pendingReplies = []
            shuttingDown = false
            for r in replies { r(true) }
        }
    }
}

/// A remote window closing (or quitting) with edits it can't save to its server now: the alert's text, its answers, and
/// what "Save Copies to This Mac…" writes.
public struct UnsavedPrompt: Equatable, Sendable {
    public enum Answer: Sendable { case saveCopies, keepOpen, discard }

    /// The project-relative paths of the unsaved files, sorted.
    public var paths: [String]
    /// The server's name.
    public var host: String
    /// Why the last "Save Copies" failed, shown under the list.
    public var failure: String?

    public init(paths: [String], host: String, failure: String? = nil) { self.paths = paths; self.host = host; self.failure = failure }

    /// "N unsaved changes can't be saved to <host> right now."
    public var title: String {
        "\(paths.count) unsaved \(paths.count == 1 ? "change" : "changes") can't be saved to \(host) right now."
    }

    public var message: String {
        let list = paths.count <= 8 ? paths.joined(separator: "\n") : (paths.prefix(7) + ["and \(paths.count - 7) more"]).joined(separator: "\n")
        return failure.map { "\(list)\n\n\($0)" } ?? list
    }

    /// Writes each path's buffer to `folder/<path>` on this Mac (the project's folders made as needed). A name that is taken
    /// there gets " 2", " 3"… before its extension, as the Finder does, so no file on this Mac is overwritten. Throws on
    /// the first copy that can't be written.
    @MainActor
    static func writeCopies(of paths: [String], from workspace: Workspace, to folder: URL) throws {
        for path in paths {
            guard let text = workspace.document(path)?.buffer.snapshot().text else { continue }
            // host-local: the copies go to a folder the user picked on this Mac, never to the project's host
            let wanted = folder.appendingPathComponent(path)
            // host-local: as above (the copy's folder on this Mac)
            try FileManager.default.createDirectory(at: wanted.deletingLastPathComponent(), withIntermediateDirectories: true)
            var target = wanted, n = 1
            // host-local: as above (a free name on this Mac)
            while FileManager.default.fileExists(atPath: target.path) {
                n += 1
                let ext = wanted.pathExtension, base = wanted.deletingPathExtension().lastPathComponent
                // host-local: as above
                target = wanted.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            }
            // host-local: as above (never over an existing file)
            try Data(text.utf8).write(to: target, options: [.withoutOverwriting])
        }
    }
}

/// Closing the window stops every session before the window goes. The Settings window goes first, so the app, with
/// no window left, quits.
@MainActor
public func installWindowShutdown(on window: Window, model: LauncherModel, settings: SettingsWindowController? = nil) {
    window.onCloseRequest = { [weak window] in
        model.shutdownRequested {
            if $0 { settings?.close() }
            window?.replyToCloseRequest($0)
        }
    }
}

@MainActor
public func launcherRoot(model: LauncherModel, themes: ThemeController? = nil, updates: UpdateModel? = nil,
                         center: CommandCenter) -> some Element {
    VStack(spacing: 0) {
        if let workspace = model.workspace {
            // One screen per workspace: its terminal and split stores are State, which a swapped workspace must not inherit.
            AlloyScreen(workspace: workspace, themes: themes, updates: updates, center: center)
                .id("screen-\(ObjectIdentifier(workspace).hashValue)")
        } else {
            ChooseProjectView(model: model, updates: updates)
        }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background { WindowBackdropView(style: themes?.style ?? .defaults).equatable() }
    .alert("Quit Alloy?", isPresented: Binding(get: { model.quitPrompt != nil }, set: { if !$0 { model.answerQuitPrompt(false) } })) {
        Button("Quit") { model.answerQuitPrompt(true) }
            .accessibilityIdentifier("quit-terminal-confirm")
        Button("Cancel") { model.answerQuitPrompt(false) }
            .accessibilityIdentifier("quit-terminal-cancel")
    } message: {
        Text(verbatim: model.quitPrompt ?? "")
    }
    // "Keep Window Open" is the default (the first plain button); none is destructive, so Return keeps the window.
    .alert(model.unsavedPrompt?.title ?? "", isPresented: Binding(get: { model.unsavedPrompt != nil },
                                                                 set: { if !$0 { model.unsavedPromptDismissed() } })) {
        Button("Keep Window Open") { model.answerUnsavedPrompt(.keepOpen) }
            .accessibilityIdentifier("unsaved-keep-open")
        Button("Save Copies to This Mac\u{2026}") { model.answerUnsavedPrompt(.saveCopies) }
            .accessibilityIdentifier("unsaved-save-copies")
        Button("Discard Changes") { model.answerUnsavedPrompt(.discard) }
            .accessibilityIdentifier("unsaved-discard")
    } message: {
        Text(verbatim: model.unsavedPrompt?.message ?? "")
    }
    .alert(model.workspace?.sessionPrompt?.question ?? "",
           isPresented: Binding(get: { model.workspace?.sessionPrompt != nil },
                                set: { if !$0 { model.workspace?.sessionPrompt?.answer(false) } })) {
        Button(model.workspace?.sessionPrompt?.confirmTitle ?? "OK",
               role: model.workspace?.sessionPrompt?.kind == .delete ? .destructive : nil) { model.workspace?.sessionPrompt?.answer(true) }
            .accessibilityIdentifier("session-prompt-confirm")
        Button("Cancel", role: .cancel) { model.workspace?.sessionPrompt?.answer(false) }
            .accessibilityIdentifier("session-prompt-cancel")
    } message: {
        Text(verbatim: model.workspace?.sessionPrompt?.message ?? "")
    }
    .alert(UntitledPrompt.question(for: model.workspace?.untitledPrompt?.title ?? ""),
           isPresented: Binding(get: { model.workspace?.untitledPrompt != nil },
                                set: { if !$0 { model.workspace?.untitledPrompt?.answer(.cancel) } })) {
        Button("Save\u{2026}") { model.workspace?.untitledPrompt?.answer(.save) }
            .accessibilityIdentifier("untitled-save")
        Button("Don't Save") { model.workspace?.untitledPrompt?.answer(.discard) }
            .accessibilityIdentifier("untitled-discard")
        Button("Cancel", role: .cancel) { model.workspace?.untitledPrompt?.answer(.cancel) }
            .accessibilityIdentifier("untitled-cancel")
    } message: {
        Text(verbatim: UntitledPrompt.message)
    }
}

struct ChooseProjectView: Component {
    let model: LauncherModel
    /// A waiting update shows here too (its banner and release notes), so it is not hidden until a project opens.
    var updates: UpdateModel?

    var content: some ElementGroup {
        let model = model
        ZStack {
            VStack(spacing: 0) {
                if let updates {
                    UpdateBanner(model: updates).equatable()
                }
                chooser(model)
            }
            if let updates { UpdateNotesOverlay(model: updates) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The folder's name, whichever machine it is on.
    static func title(of recent: RecentProject) -> String {
        let path = recent.remote?.path ?? recent.local ?? ""
        let name = (path as NSString).lastPathComponent
        // A scratch folder that was used: "Untitled (<date>)", so its conversation can be found again.
        if recent.remote == nil, let scratch = ScratchFolder.displayTitle(forFolderName: name) { return scratch }
        return name.isEmpty ? path : name
    }

    /// Where it is: the path, with the server's name in front for a remote one.
    static func detail(of recent: RecentProject) -> String {
        if let remote = recent.remote { return "\(remote.alias):\(remote.path)" }
        return recent.local ?? ""
    }

    @ElementBuilder
    private func chooser(_ model: LauncherModel) -> some ElementGroup {
        VStack(spacing: Pixels(12)) {
            Text("Choose a project folder to open in Alloy.").font(size: 14)
            Button("Choose folder…") { model.chooseFolder?() }
                .accessibilityIdentifier("choose-folder")
            if let remote = model.remoteOpening, let progress = remote.openProgress {
                Text(verbatim: progress).font(size: 12).foregroundColor(.mutedInk).accessibilityIdentifier("chooser-remote-progress")
                Button("Cancel") { Task { await remote.close() } }
                    .accessibilityIdentifier("chooser-remote-cancel")
            } else if let notice = model.notice {
                Text(verbatim: notice).font(size: 12).foregroundColor(.mutedInk).accessibilityIdentifier("chooser-notice")
            }
            if !model.recents.isEmpty {
                Text("Recent").font(size: 12).foregroundColor(.mutedInk)
                VStack(alignment: .leading, spacing: Pixels(0)) {
                    ForEach(Array(model.recents.enumerated()), id: \.offset) { index, recent in
                        HStack(spacing: Pixels(8)) {
                            // A server project carries a server icon.
                            Image(systemName: recent.remote == nil ? "folder" : "server.rack").font(.system(size: 12))
                                .foregroundColor(.mutedInk).accessibilityHidden(true)
                            Text(verbatim: Self.title(of: recent)).font(size: 13).lineLimit(1)
                            Text(verbatim: Self.detail(of: recent)).font(size: 11).foregroundColor(.mutedInk).lineLimit(1)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Edges(top: Pixels(5), right: Pixels(10), bottom: Pixels(5), left: Pixels(10)))
                        .onTapGesture { model.openRecent?(recent) }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("recent-row-\(index)")
                    }
                }
                .frame(width: Pixels(420))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert("Alloy can't use that folder", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("Choose another folder…") { model.chooseFolder?() }
        } message: {
            Text(verbatim: model.message ?? "")
        }
    }
}
