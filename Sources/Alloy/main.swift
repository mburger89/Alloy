import AlloyACP
import AlloyCLIProtocol
import AlloyCore
import AlloyKit
import AlloyPlugins
import AlloyRemote
import AppKit
import Foundation
import MetalUI
import SystemConfiguration

// The `alloy` command's cold-launch request: read and removed before anything else runs, so no terminal, agent or child inherits it.
let coldCLIRequest: String? = ProcessInfo.processInfo.environment[CLIChannel.requestEnvironmentKey]
unsetenv(CLIChannel.requestEnvironmentKey)
let processStarted = Date()
StartupTrace.mark("main-entered")

// Usage: Alloy [<project-dir> [<file-to-open>]] or Alloy <file>. A single file opens in its enclosing git
// repository, else in its folder. Without arguments the last opened project is used, else an open-folder panel
// asks. "/" and the home directory are never a project root.
// ALLOY_DATA_DIR (set by the benchmark) replaces Application Support for settings, ledgers and sessions.
let appSupport = AlloySettings.appSupportDirectory(default: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
try? AlloySettings.ensureSupportDirectory(appSupport: appSupport)
let settingsLoad = AlloySettings.loadReportingCorruption(appSupport: appSupport)
var settings = settingsLoad.settings
/// Shown by the first workspace only.
var startupNotice: String? = settingsLoad.movedAside.map { AlloySettings.corruptNotice(movedTo: $0) }
StartupTrace.mark("settings-loaded")
let appLog = AlloyLog.logger(.app)
appLog.notice("Alloy \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev", privacy: .public) started, pid \(getpid(), privacy: .public)")
GitExecutable.configure(gitPath: settings.git.gitPath)
let home = NSHomeDirectory()
StartupTrace.mark("git-configured")

func isDirectory(_ path: String) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
}

/// New Window's scratch folders: `<data dir>/Alloy/Scratch`. Only named here; a window makes its folder at its first prompt.
let scratchDirectory = ScratchFolder.directory(appSupport: appSupport)

@MainActor
func choose(_ arguments: [String]) -> (choice: ProjectChoice, reason: String?) {
    ProjectChoice.resolveDetailed(arguments: arguments, settings: settings, isDirectory: isDirectory, home: home,
                                  cwd: FileManager.default.currentDirectoryPath,
                                  resolveSymlinks: ProjectChoice.systemResolver,
                                  fileExists: { FileManager.default.fileExists(atPath: $0) },
                                  scratchDirectory: scratchDirectory)
}

/// The workspace of a project folder the resolver accepted: initialised and nothing more. No watcher, git, language server, agent
/// detection or terminal starts until the repo is first shown (`startServices`); only its session list is read, by `LauncherModel.add`.
/// Its settings are the window's one copy (a theme chosen on the launcher included), which every repo shares from then on.
@MainActor
func makeDormantWorkspace(root: URL) -> Workspace {
    let workspace = Workspace(projectRoot: root, appSupport: appSupport, settings: themeController.currentSettings,
                              host: LocalHost(),
                              makeACPTransport: { ACPTransport(configuration: $0) },
                              loginPATH: { ClaudeLocator.loginShell().path })
    workspace.claudeDefaults = .loadFromDisk(home: FileManager.default.homeDirectoryForCurrentUser, projectRoot: root)
    if let notice = startupNotice { workspace.reportStartupProblem(notice); startupNotice = nil }
    StartupTrace.mark("makeDormantWorkspace-workspace-init")
    return workspace
}

/// What a repo needs once it is shown for the first time (`LauncherModel.show` calls it): language servers, git, the file watcher
/// and the agent lookup.
@MainActor
func startServices(_ workspace: Workspace) {
    // Language servers start lazily, on the first open of a file one handles; they stop with the sessions on quit. A local
    // project is never refused, so a refusal here is a bug.
    do {
        try LSPCoordinator.installLive(on: workspace, loginPATH: { ClaudeLocator.loginShell().path })
    } catch {
        AlloyLog.logger(.lsp).error("language servers refused for a local project: \(error.localizedDescription, privacy: .public)")
        assertionFailure("LSPCoordinator.installLive refused a local project: \(error)")
    }
    StartupTrace.mark("startServices-lsp-installed")
    GitCoordinator.installLive(on: workspace)
    StartupTrace.mark("startServices-git-installed")
    workspace.startWatching()
    // Which agents are installed, for the New Session menu: one login-shell lookup, off the main actor.
    Task { await workspace.detectAgents() }
    StartupTrace.mark("startServices-watching-started")
}

/// The workspace of a New Window: chat ready, no folder on disk. It records nothing (no saved repo set, no Recents entry) and starts no
/// watcher, git or language server until its first prompt makes the folder; then the folder is listed in Recents (only: a window
/// whose only repo is an Untitled folder leaves the saved repo set alone) and the project services start as for any project.
@MainActor
func makeScratchWorkspace(root: URL) -> Workspace {
    let workspace = Workspace(projectRoot: root, appSupport: appSupport, settings: themeController.currentSettings,
                              host: LocalHost(),
                              makeACPTransport: { ACPTransport(configuration: $0) },
                              loginPATH: { ClaudeLocator.loginShell().path })
    workspace.claudeDefaults = .loadFromDisk(home: FileManager.default.homeDirectoryForCurrentUser, projectRoot: root)
    workspace.enterScratchMode()
    // Which agents are installed, for the New Session menu: one login-shell lookup, off the main actor.
    Task { await workspace.detectAgents() }
    if let notice = startupNotice { workspace.reportStartupProblem(notice); startupNotice = nil }
    themeController.bind(workspace)
    workspace.onScratchFolderCreated = { [weak workspace] root in
        guard let workspace else { return }
        try? themeController.recordRecent(RecentProject(local: root.path))
        model.recents = themeController.currentSettings.recentProjects
        do {
            try LSPCoordinator.installLive(on: workspace, loginPATH: { ClaudeLocator.loginShell().path })
        } catch {
            AlloyLog.logger(.lsp).error("language servers refused for a local project: \(error.localizedDescription, privacy: .public)")
        }
        GitCoordinator.installLive(on: workspace)
        workspace.startWatching()
    }
    return workspace
}

// AppKit and Metal, text through CoreText. Closing the window quits.
let app = try App()
StartupTrace.mark("app-created")
// The theme is installed on the app before any window opens (the launcher included), so there is no flash of the
// default look. The controller lives for the whole process: it watches the themes folder.
let themeController = ThemeController(appSupport: appSupport, settings: settings, host: app,
                                      watcher: FSEventsSource(root: ThemeLibrary.userDirectory(appSupport: appSupport)))
// The only places Alloy writes outside its own data (`~/.claude/skills`, `~/.agents/skills`), and only when the user
// clicks "Install theme skill" in Settings.
let skillHome = FileManager.default.homeDirectoryForCurrentUser
themeController.skillInstallers = Dictionary(uniqueKeysWithValues: ThemeSkillTarget.allCases.map {
    ($0, ThemeSkillInstaller(home: skillHome, target: $0))
})
themeController.folderOpener = { NSWorkspace.shared.open($0) }
TerminalLinkHooks.openURL = { NSWorkspace.shared.open($0) }
FileTreeHooks.revealInFinder = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
// The system's own appearance (the windows' scheme follows the forced one, so it can't answer this).
themeController.systemScheme = { NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light }
StartupTrace.mark("theme-controller-ready")
let arguments = Array(CommandLine.arguments.dropFirst())
let initial = choose(arguments)
StartupTrace.mark("project-chosen")
let model: LauncherModel
/// The scratch name this process holds (nil unless it is a New Window).
var scratchClaim: ScratchFolder.Claim?
if case .open = initial.choice {
    // A local project (the argument's, or the saved set's): the repos are added after the window exists (below), so each starts
    // its services when it is first shown.
    model = LauncherModel()
} else if case .scratch(let asked) = initial.choice {
    // The name is claimed before anything is built, and held for the life of the process: no other window can have it, so the folder
    // made at the first prompt is this window's alone. A taken name (folder, stored sessions, or another process's claim) moves on.
    if let claim = ScratchFolder.claim(startingAt: asked.lastPathComponent, directory: scratchDirectory, appSupport: appSupport,
                                       exists: { FileManager.default.fileExists(atPath: $0.path) }) {
        scratchClaim = claim
        // host-local: a folder under Alloy's own data on this Mac
        model = LauncherModel(workspace: makeScratchWorkspace(root: scratchDirectory.appendingPathComponent(claim.name, isDirectory: true)))
    } else {
        model = LauncherModel()
    }
} else {
    model = LauncherModel()
}
model.recents = settings.recentProjects
StartupTrace.mark("workspace-created")
// The registry and quick open, shared by the window and the menu bar. Created before the window.
let center = CommandCenter(launcher: model)
// File > New Window starts another Alloy on a scratch folder; this window's own name (if it is one) is taken.
center.scratchDirectory = scratchDirectory
// A name is taken by its folder, and by a project store that still holds sessions.
// Another process's claim counts too (only a hint: the new window's own claim is the real check).
center.scratchExists = {
    ScratchFolder.isTaken($0, appSupport: appSupport, exists: { FileManager.default.fileExists(atPath: $0.path) }) || ScratchFolder.isLocked($0)
}
if let claim = scratchClaim { center.reservedScratchNames.insert(claim.name) }

/// This Mac's name (System Settings > Sharing), as another Mac's "This project is open on <name>" shows it. Read from the
/// dynamic store, which answers at once (`Host.current()` can block on name resolution); the host name only if it has none.
@MainActor
func macName() -> String {
    if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty { return name }
    return ProcessInfo.processInfo.hostName
}

/// The remote project this process opens (`alloy alloy-remote://<alias><path>`): its connection, made now so Stop Server
/// is registered for this window. Nil with the chooser's line when it can't be made.
@MainActor
func makeRemoteWindow(_ target: RemoteTarget) -> RemoteWindow? {
    guard let sshTarget = try? SSHTarget(target.alias) else {
        model.notice = ConnectFailure(.badAlias).message(alias: target.alias)
        return nil
    }
    let connection = RemoteConnection(target: sshTarget, binaries: { HostBinary.locate(for: $0) }, clientID: themeController.remoteClientID(),
                                      clientName: macName())
    return RemoteWindow(target: target, connection: connection)
}
if case .openRemote(let target) = initial.choice { center.remote = makeRemoteWindow(target) }
if let remote = center.remote { model.disconnect = { await remote.close() } }
center.plugins = PluginCoordinator.live(appSupport: appSupport, center: center, themes: themeController)
if let workspace = model.workspace { center.bind(workspace) }
model.resolveProject = { choose([$0]) }
model.makeDormantWorkspace = { makeDormantWorkspace(root: $0) }
model.startServices = { startServices($0) }
// The theme follows the repo the window shows (registered before the repo is made current, so the first frame is themed).
model.addCurrentObserver { repo in
    if let repo { themeController.bind(repo.workspace) }
}
/// Folders already in the Recents list this run (the restored dormant ones are not bumped by a launch).
var recordedRoots = Set<String>()
/// A local project launch: the repos exist and the target is current before the window opens, so its first frame is the project.
/// Only the bring-up (services, restore) runs later. With no argument the saved set comes back; with one, only that project.
var launchTarget: OpenRepo?
var launchFile: String?
if case .open(let root, let file) = initial.choice {
    launchFile = file
    if arguments.isEmpty, let set = ProjectChoice.launchRepoSet(settings: settings, isDirectory: isDirectory, home: home) {
        recordedRoots = Set(set.projects.filter { $0 != set.current })
        launchTarget = model.prepare(set.projects, current: set.current)
    } else {
        launchTarget = model.prepare([root.path], current: root.path)
    }
}
StartupTrace.mark("command-center-ready")
center.standardMenuClaims = { app.standardMenuShortcuts() }
// The app menu's Settings… (⌘,) and the Go menu; see alloyCommands. It only needs `app`, so it exists before the window.
let settingsWindow = SettingsWindowController { title, size, minSize, root in
    try app.openWindow(title: title, size: size, minSize: minSize, windowStyle: .hiddenTitleBar) { settingsWindowElement(root) }
}
/// Starts a new Alloy process with `argument` (a folder, a file or an `alloy-remote://` address), as `alloy <argument>` would.
@MainActor
/// With `cascade`, the new window opens down and to the right of this process's frontmost window (see `WindowCascade`).
func startNewAlloy(argument: String, cascade: Bool = false) {
    let cascadeEnvironment = cascade ? (NSApp.keyWindow ?? NSApp.mainWindow).map { WindowCascade.environment(from: $0.frame) } ?? [:] : [:]
    let bundle = Bundle.main.bundleURL
    if bundle.pathExtension == "app" {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = [argument]
        // LaunchServices gives the new process the system's environment, not this one's: pass the data folder override on.
        configuration.environment = NewInstanceEnvironment.forwarded().merging(cascadeEnvironment) { $1 }
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
    } else if let executable = Bundle.main.executableURL {
        // `swift run` and development builds have no bundle: start the executable itself.
        let process = Process()
        process.executableURL = executable
        process.arguments = [argument]
        if !cascadeEnvironment.isEmpty { process.environment = ProcessInfo.processInfo.environment.merging(cascadeEnvironment) { $1 } }
        try? process.run()
    }
}

/// Runs `ssh <alias>` in Terminal.app through a throwaway `.command` file; the alias is validated and single-quoted.
@MainActor
func openSSHInTerminal(alias: String) {
    guard let script = RemoteTarget.sshCommandScript(alias: alias) else { return }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("alloy-ssh-\(UUID().uuidString).command")
    // Created with its final mode, never readable or runnable by others at any moment.
    guard FileManager.default.createFile(atPath: url.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]) else { return }
    NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                            configuration: NSWorkspace.OpenConfiguration())
    // Terminal has read the file long before this.
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { try? FileManager.default.removeItem(at: url) }
}

let connectWindow = ConnectWindowController(
    opener: { title, size, minSize, root in
        try app.openWindow(title: title, size: size, minSize: minSize, windowStyle: .hiddenTitleBar) { connectWindowElement(root) }
    },
    browsing: LiveRemoteBrowser.live(binaries: { HostBinary.locate(for: $0) }, clientID: { themeController.remoteClientID() },
                                     clientName: { macName() }),
    sshConfig: { SSHConfigHosts.load(from: SSHConfigHosts.defaultFile) },
    recents: { themeController.currentSettings.recentProjects },
    launch: { target in
        try? themeController.recordRecent(RecentProject(remote: target))
        startNewAlloy(argument: target.argument)
    },
    openTerminal: { openSSHInTerminal(alias: $0) })
// The updater starts only in a real bundled app that has a feed URL and a public key (never under `swift run` or in
// tests). Its UI is Alloy's own: a sidebar banner, a Settings section and the menu item below. An update installs
// only on quit or through the banner's "Restart to update", both after the normal shutdown stopped every session.
StartupTrace.mark("settings-window-controller-ready")
let updateModel = UpdateModel()
let sparkleDriver = SparkleDriver()
let updateController = UpdateController(driver: sparkleDriver, model: updateModel, busySessions: {
    model.busySessionCount
}, shutdown: {
    await withCheckedContinuation { continuation in
        if model.shutdownRequested(reply: { _ in continuation.resume() }) == .now { continuation.resume() }
    }
})
sparkleDriver.controller = updateController
sparkleDriver.feedURLOverride = UpdateFeedPolicy.override(info: Bundle.main.infoDictionary ?? [:], environment: ProcessInfo.processInfo.environment)
StartupTrace.mark("sparkle-driver-created")
let updatesEnabled = updateController.start(bundleURL: Bundle.main.bundleURL,
                                            info: Bundle.main.infoDictionary ?? [:],
                                            environment: ProcessInfo.processInfo.environment)
StartupTrace.mark("updater-started")
model.onShutdownComplete = {
    appLog.notice("Alloy shutdown complete; quitting")
    // An unused scratch window leaves no lock file behind; a used one keeps it (the lock itself goes with the process).
    scratchClaim?.finish(folderCreated: model.holdsCreatedScratchFolder)
    updateController.applicationWillQuit()
}
settingsWindow.updates = updatesEnabled ? updateModel : nil
StartupTrace.mark("before-openWindow")
let window = try app.openWindow(title: model.workspace?.displayName ?? "Alloy", size: alloyWindowSize, minSize: Size(width: Pixels(900), height: Pixels(500)),
                           windowStyle: .hiddenTitleBar) {
    launcherRoot(model: model, themes: themeController, updates: updatesEnabled ? updateModel : nil, center: center)
}
StartupTrace.mark("openWindow-returned")
// The window's title and the saved repo set follow the repo the window shows. The settings file is written through the theme
// controller (one copy for every repo), never straight from a workspace.
model.addCurrentObserver { repo in window.title = repo?.workspace.displayName ?? "Alloy" }
model.onRepoSetChanged = {
    // A quit or close leaves the saved set as it was; a window with only an Untitled folder and a remote window save nothing.
    guard let next = model.settingsAfterRepoSetChange(themeController.currentSettings, recorded: &recordedRoots) else { return }
    if next != themeController.currentSettings { try? themeController.commitSettings(next) }
    model.recents = themeController.currentSettings.recentProjects
}
// A window opened by File > New Window starts beside the one that opened it, not exactly on top of it. MetalUI centred it; there is
// no saved frame to respect today.
if let source = WindowCascade.source(in: ProcessInfo.processInfo.environment),
   let nsWindow = NSApp.windows.first(where: { $0.isVisible }) {
    let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: source.midX, y: source.midY)) } ?? NSScreen.main
    if let visible = screen?.visibleFrame {
        nsWindow.setFrame(WindowCascade.frame(size: nsWindow.frame.size, cascadingFrom: source, visible: visible), display: true)
    }
}
// The cascade hint is for this window only: shells and agents started from here must not inherit it.
unsetenv(WindowCascade.environmentKey)

// The benchmark (ALLOY_FRAME_TIMING=1 with ALLOY_DATA_DIR) reads MetalUI's frame timing: it is written on SIGTERM.
// Without the flag nothing is installed and SIGTERM keeps its default behaviour.
// The handler runs on the main queue: if the main thread stays blocked past the harness's 5 s SIGTERM grace period,
// the harness SIGKILLs Alloy and the dump is lost; the harness then simply has no attribution for that run.
var frameTimingTerm: DispatchSourceSignal?
if let dumpURL = FrameTimingRecorder.install(on: window, environment: ProcessInfo.processInfo.environment),
   let timing = window.frameTiming {
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    source.setEventHandler {
        MainActor.assumeIsolated { try? FrameTimingRecorder.write(timing, to: dumpURL) }
        exit(0)
    }
    source.resume()
    frameTimingTerm = source
}

StartupTrace.mark("frame-timing-installed")
FrameTimingRecorder.installStartupTrace(on: window)
BuiltinCommands.register(into: center, launcher: model, settings: { settingsWindow }, themes: { themeController },
                         connect: { connectWindow })
StartupTrace.mark("builtin-commands-registered")
// File > Open…: the system open dialog (any file type, several files), and, for a file outside the project, a new Alloy
// started with the file as its argument, which is what `alloy <file>` does (the file's own repository becomes the project).
center.chooseFiles = { directory in
    do {
        return try await window.fileDialogs.openFiles(allowedContentTypes: [.item, .folder], allowsMultipleSelection: true, directory: directory)
    } catch { return [] }
}
center.chooseSaveURL = { name, directory in
    // A cancelled dialog and a dialog error both save nothing.
    (try? await window.fileDialogs.saveFile(defaultFilename: name, directory: directory)) ?? nil
}
// A remote window's Save As and first save of an Untitled tab: a picker of the server's folders, never this Mac's panel.
let remoteSavePanel = RemoteSavePanelController { title, size, minSize, root in
    try app.openWindow(title: title, size: size, minSize: minSize, windowStyle: .hiddenTitleBar) { remoteSavePanelElement(root) }
}
center.chooseRemoteSaveTarget = { request in await remoteSavePanel.choose(request, themes: themeController) }
// File > Open… in a remote window: the same picker in open mode (its own window, so Save As and Open can't collide).
let remoteOpenPanel = RemoteSavePanelController { title, size, minSize, root in
    try app.openWindow(title: title, size: size, minSize: minSize, windowStyle: .hiddenTitleBar) { remoteSavePanelElement(root) }
}
center.chooseRemoteOpenURL = { request in await remoteOpenPanel.choose(request, themes: themeController)?.url }
model.remotePickers = [remoteSavePanel, remoteOpenPanel]
// "Save Copies to This Mac…" when a remote window closes with edits its server can't take: a folder on this Mac.
model.chooseCopiesFolder = {
    (try? await window.fileDialogs.openFiles(allowedContentTypes: [.folder]))?.first
}
// File > Close Window, and ⌘W with no project: the key window's own close, which asks as its close button does.
center.isProjectWindowKey = { window.controlActiveState == .key }
center.closeKeyWindow = { NSApp.keyWindow?.performClose(nil) }
center.openOutsideProject = { url in model.openOutsideProject(url) }
center.startNewInstance = { startNewAlloy(argument: $0, cascade: true) }
Task { await center.plugins?.activate() }
app.commands {
    alloyCommands(center: center, updates: updatesEnabled ? updateModel : nil, checkForUpdates: { updateController.checkForUpdates() },
                  openAcknowledgements: {
                      // The notices ship in Contents/Resources; a development build run from .build has none.
                      guard let url = Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "md") else {
                          NSSound.beep()
                          return
                      }
                      NSWorkspace.shared.open(url)
                  })
}
StartupTrace.mark("app-commands-set")

// Closing the window or quitting stops every claude process first.
installWindowShutdown(on: window, model: model, settings: settingsWindow)
app.onTerminateRequest = { model.shutdownRequested { app.replyToTerminateRequest($0) } }
StartupTrace.mark("shutdown-hooks-installed")

// The panel asks for a folder; cancelling quits, a refused folder or a dialog error explains and asks again.
var choosing = false
model.chooseFolder = {
    guard !choosing, model.workspace == nil else { return }
    choosing = true
    Task { @MainActor in
        defer { choosing = false }
        let urls: [URL]
        do {
            urls = try await window.fileDialogs.openFiles(allowedContentTypes: [.folder])
        } catch {
            model.message = "The folder panel failed: \(error)"
            return
        }
        // Cancel quits only a launch that never had a project; after Close Repo it returns to the welcome view.
        guard !urls.isEmpty else { if !model.everHadRepo { app.terminate() }; return }
        await model.open(urls)
        if model.workspace != nil { center.plugins?.noteStartupComplete() }
    }
}

/// Connects the remote window, then opens its project here: the workspace over the connection's host, attached (taken over
/// from another Mac that had it), restored. A failure before there is a project shows the Connect error in its window.
@MainActor
func openRemoteProject(_ remote: RemoteWindow) async {
    model.remoteOpening = remote
    defer { model.remoteOpening = nil }
    let root = URL.hostPath(remote.target.path, isDirectory: true)
    let outcome = await remote.open { host in
        // Agents run in the host's daemon: the factories start (or attach to) the session there, so nothing starts on this Mac,
        // and the workspace reads neither the Keychain nor any launch file for them.
        Workspace(projectRoot: root, appSupport: appSupport,
                  settings: themeController.currentSettings, host: host,
                  makeTransport: RemoteSessionTransport.claudeFactory(host: host, root: root),
                  makeACPTransport: RemoteSessionTransport.acpFactory(host: host, root: root), loginPATH: { nil })
    }
    switch outcome {
    case .opened(let workspace):
        model.notice = nil
        if let notice = startupNotice { workspace.reportStartupProblem(notice); startupNotice = nil }
        // No language servers or plugin processes yet: `LSPCoordinator.installLive` would refuse, so it is not installed.
        // Terminals and agents run on the host (`TerminalPanelStore.forWindow` gives the window a `RemotePtySpawner`; the workspace's
        // transports start sessions in the daemon). Git runs on the host.
        GitCoordinator.installLive(on: workspace)
        // The restore imports what agents wrote while this Mac was away, then calls this: the watches start behind the import (so no
        // such write is first seen as an outside edit) and ahead of the sessions' attach.
        workspace.remoteAfterImport = { [weak workspace] in workspace?.startWatching() }
        model.adopt(workspace)
        await workspace.restore()
        // A host without agents never imports: its watches start now (starting twice is a no-op).
        workspace.startWatching()
        center.plugins?.noteStartupComplete()
    case .failed(let failure):
        model.notice = failure.message(alias: remote.alias)
        connectWindow.open(themes: themeController, showing: failure, alias: remote.alias)
    case .cancelled:
        break
    }
}

// A recent on the chooser: a local folder opens here, a server project in a new Alloy.
model.openRecent = { recent in
    if let remote = recent.remote { startNewAlloy(argument: remote.argument) }
    else if let local = recent.local {
        Task { @MainActor in
            await model.open([URL(fileURLWithPath: local, isDirectory: true)])
            if model.workspace != nil { center.plugins?.noteStartupComplete() }
        }
    }
}

var launchTask: Task<Void, Never>?
if let target = launchTarget {
    // The command-line file opens after the saved layout is back, so it lands in the restored mode's pane.
    launchTask = Task {
        await model.show(target, opening: launchFile)
        // `restore` opens the first session (a New Window's too, its folder still to come).
        StartupTrace.mark("restore-finished")
        center.plugins?.noteStartupComplete()
    }
} else if let workspace = model.workspace {
    // A New Window: its folder and services come at its first prompt.
    launchTask = Task {
        await workspace.restore()
        StartupTrace.mark("restore-finished")
        center.plugins?.noteStartupComplete()
    }
} else if case .openRemote = initial.choice {
    // The chooser shows the connection's progress (or why it can't start) until the project opens; no folder panel.
    if let remote = center.remote { launchTask = Task { await openRemoteProject(remote) } }
} else if !arguments.isEmpty, let reason = initial.reason {
    model.message = reason
} else if let json = coldCLIRequest, let cold = try? CLIOpenRequest.decode(json), !cold.items.isEmpty {
    // A cold `alloy <path>` with no saved set opens its own path; no folder panel under it.
} else {
    model.chooseFolder?()
}
// Opening a folder or file with Alloy from outside (Finder, the Dock, `open -a Alloy`) while it runs, or on a cold launch (after the
// saved set came back): it is added to this window like ⌘O does. MetalUI delivers one URL at a time; they are queued and opened in order.
enum ExternalOpen {
    case system(String)
    case cli(CLIOpenRequest, CheckedContinuation<CLIOpenOutcome, Never>)
}
var externalOpens: [ExternalOpen] = []
var drainingExternalOpens = false
/// One ordered queue for Finder URLs and `alloy` requests, so the two never interleave; the window is activated and keyed after.
@MainActor
func enqueueExternalOpen(_ item: ExternalOpen) {
    externalOpens.append(item)
    guard !drainingExternalOpens else { return }
    drainingExternalOpens = true
    Task { @MainActor in
        // Nothing opens during the launch restore: warm CLI and Finder opens wait for the saved set to come back.
        await launchTask?.value
        while !externalOpens.isEmpty {
            switch externalOpens.removeFirst() {
            case .system(let first):
                // Consecutive Finder URLs open as one batch.
                var batch = [first]
                while case .system(let next)? = externalOpens.first { batch.append(next); externalOpens.removeFirst() }
                await model.openFromSystem(batch)
            case .cli(let request, let reply):
                reply.resume(returning: await model.openFromCLI(request))
            }
        }
        drainingExternalOpens = false
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront()
        if model.workspace != nil { center.plugins?.noteStartupComplete() }
    }
}
app.onOpenURL = { url in enqueueExternalOpen(.system(url.absoluteString)) }

// The `alloy` command: two distributed-notification observers, added once. A process answers when it is not a remote window, not
// shutting down, and either launched as a main or now holds a real local project (a New Window that opened a folder). Decided at
// answer time, so a converted New Window is not launched over.
let cliLaunchedAsMain: Bool = {
    switch initial.choice { case .scratch, .openRemote: return false; default: return true }
}()
let cliIsRemoteWindow: Bool = {
    if case .openRemote = initial.choice { return true }
    return false
}()
@MainActor func cliCanOpen() -> Bool { !cliIsRemoteWindow && model.answersCLI(launchedAsMain: cliLaunchedAsMain) }
let cliResponder = CLIResponder(
    transport: DistributedNotificationTransport(listening: []), bundleID: Bundle.main.bundleIdentifier ?? CLIChannel.defaultBundleID,
    pid: getpid(), launched: NSRunningApplication.current.launchDate ?? processStarted,
    answers: { cliCanOpen() },
    quitting: { model.isShuttingDown },
    handle: { request in
        // A process that does not answer pings does not open the command's paths either.
        guard cliCanOpen() else { return .refused("This window can't open files from the command line") }
        return await withCheckedContinuation { continuation in enqueueExternalOpen(.cli(request, continuation)) }
    })
// The tokens are kept for the app's whole life: the observers are never removed.
let cliObservers: [NSObjectProtocol] = cliResponder.listenedNames.map { name in
    DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil, queue: .main) { note in
        guard let payload = note.userInfo?[CLIChannel.payloadKey] as? String else { return }
        Task { @MainActor in await cliResponder.received(name: name, payload: payload) }
    }
}
// A cold launch's request opens after the saved set is back, where a cold Finder batch would.
if let json = coldCLIRequest {
    Task { @MainActor in await cliResponder.handleColdRequest(json) }
}
StartupTrace.mark("before-app-run")
app.run()
