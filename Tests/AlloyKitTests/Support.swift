import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The app's real root element in a headless 1200x800 window, settled so lists have built their rows.
@MainActor
func alloyWindow(_ workspace: Workspace, terminal: TerminalPanelStore? = nil,
                 height: Double = 800, filePanelWidth: Float? = nil) throws -> TestWindow {
    // Scripted ptys, so a test that opens the panel never starts a real shell.
    let store = terminal ?? TerminalPanelStore(workspace: workspace, spawner: ScriptedPtySpawner())
    let window = try TestWindow(size: Size(width: Pixels(1200), height: Pixels(Float(height)))) {
        rootView(workspace: workspace, themes: nil, center: testCenter(for: workspace), terminal: store)
    }
    // The menu bar as main.swift installs it: Settings… lives there now.
    window.installAlloyMenu(workspace)
    window.tick()
    window.tick()
    // Side by side needs a pane wide enough for two columns; the default Chat panel is narrower.
    if let filePanelWidth { try window.widenFilePanel(to: filePanelWidth) }
    return window
}

extension TestWindow {
    /// Drags the divider between the chat and the file panel left until the file panel is at least `width` wide (a
    /// default Chat panel is too narrow for Side by side). The drag autosaves the split into this process's defaults;
    /// the key is removed again at once so no other test window starts with it.
    func widenFilePanel(to width: Float) throws {
        defer { UserDefaults.standard.removeObject(forKey: "MetalUI.SplitView.alloy-main") }
        let chat = try element(identifier: "island-chat").frame, files = try element(identifier: "island-files").frame
        let grab = Point(x: Pixels((chat.maxX.value + files.minX.value) / 2), y: Pixels(chat.origin.y.value + chat.size.height.value / 2))
        drag(from: grab, to: Point(x: Pixels(grab.x.value - (width - files.size.width.value + 20)), y: grab.y))
        tick()
    }

    /// Every rect the last frame draws: the scene's own and, recursively, those of each offscreen group (the islands'
    /// clipped content is drawn in groups), as `allGlyphs` does for text.
    var allRects: [MUIRect] {
        func collect(_ scene: Scene, into out: inout [MUIRect]) {
            out.append(contentsOf: scene.rects)
            for group in scene.groupScenes { collect(group, into: &out) }
        }
        var rects: [MUIRect] = []
        collect(scene, into: &rects)
        return rects
    }

    /// The menu bar as main.swift installs it: Settings… lives there, and opens a Settings window of this test app.
    /// `themes` is what the Settings window picks themes through; install the menu again once the controller exists.
    func installAlloyMenu(_ workspace: Workspace, themes: ThemeController? = nil, center: CommandCenter? = nil) {
        installAlloyMenu(model: LauncherModel(workspace: workspace), themes: themes, center: center ?? testCenter(for: workspace))
    }

    /// The same for a launcher model (without a project, Settings… is disabled).
    func installAlloyMenu(model: LauncherModel, themes: ThemeController? = nil, center: CommandCenter? = nil) {
        let center = center ?? testCenter(for: model)
        let testApp = self.testApp
        let log = WindowLog()
        let controller = SettingsWindowController { title, size, minSize, root in
            // As tall as every section needs, so the tests find all of them without scrolling.
            let tall = Size(width: size.width, height: Pixels(2400))
            let opened = try testApp.openWindow(title: title, size: tall, minSize: minSize, windowStyle: .hiddenTitleBar) { settingsWindowElement(root) }
            opened.tick()
            log.items.append(opened)
            return opened.window
        }
        let rig = SettingsRig(controller: controller, windows: log)
        settingsRigs[ObjectIdentifier(testApp)] = rig
        // The center's built-in commands read these through closures, so installing again swaps them.
        testSettingsControllers[ObjectIdentifier(center)] = controller
        let connectLog = WindowLog()
        let connect = ConnectWindowController(
            opener: { title, size, minSize, root in
                let opened = try testApp.openWindow(title: title, size: size, minSize: minSize, windowStyle: .hiddenTitleBar) { connectWindowElement(root) }
                opened.tick()
                connectLog.items.append(opened)
                return opened.window
            },
            browsing: FakeRemoteBrowsing(), sshConfig: { [] }, recents: { [] }, launch: { _ in }, openTerminal: { _ in })
        connectRigs[ObjectIdentifier(testApp)] = ConnectRig(controller: connect, windows: connectLog)
        testConnectControllers[ObjectIdentifier(center)] = connect
        testThemeControllers[ObjectIdentifier(center)] = themes
        center.standardMenuClaims = { [app = testApp.app] in app.standardMenuShortcuts() }
        testApp.app.commands { alloyCommands(center: center) }
    }

    /// The test app's Settings controller (from `installAlloyMenu`).
    var settingsController: SettingsWindowController { settingsRigs[ObjectIdentifier(testApp)]!.controller }

    /// Opens Settings through the application menu's "Settings…" item and returns its window (the open one, if it was).
    @discardableResult
    func openSettingsFromMenu() throws -> TestWindow {
        try testApp.performMenuBarItem(accessibilityIdentifier: "app-settings")
        return try #require(settingsRigs[ObjectIdentifier(testApp)]?.windows.items.last)
    }
}

/// One center per workspace (or launcher model) for the life of the test: the root closure runs every frame and the
/// menu is installed separately, and both must see the same registry and quick-open model. The entry holds the key
/// weakly and is only reused while that very object is alive, so a recycled address never returns a stale center.
@MainActor private var testCenters: [ObjectIdentifier: (key: WeakBox, center: CommandCenter)] = [:]
private final class WeakBox { weak var object: AnyObject?; init(_ o: AnyObject) { object = o } }

@MainActor
func testCenter(for workspace: Workspace) -> CommandCenter {
    cachedCenter(key: workspace) {
        let launcher = LauncherModel(workspace: workspace)
        let center = makeTestCenter(launcher: launcher)
        center.bind(workspace)
        return center
    }
}

@MainActor
func testCenter(for model: LauncherModel) -> CommandCenter {
    cachedCenter(key: model) {
        let center = makeTestCenter(launcher: model)
        if let workspace = model.workspace { center.bind(workspace) }
        return center
    }
}

/// The Settings controller and theme controller a center's built-in commands use, keyed by the center; set by `installAlloyMenu`.
@MainActor private var testSettingsControllers: [ObjectIdentifier: SettingsWindowController] = [:]
@MainActor private var testThemeControllers: [ObjectIdentifier: ThemeController] = [:]
@MainActor private var testConnectControllers: [ObjectIdentifier: ConnectWindowController] = [:]

/// The Connect windows a test app opened, in order.
@MainActor
final class ConnectRig {
    let controller: ConnectWindowController
    let windows: WindowLog
    init(controller: ConnectWindowController, windows: WindowLog) { self.controller = controller; self.windows = windows }
}
@MainActor private var connectRigs: [ObjectIdentifier: ConnectRig] = [:]

extension TestWindow {
    /// The Connect windows this test app's File > Connect to Server… opened.
    var connectRig: ConnectRig { connectRigs[ObjectIdentifier(testApp)]! }
}

@MainActor
private func makeTestCenter(launcher: LauncherModel) -> CommandCenter {
    let center = CommandCenter(launcher: launcher)
    // New Window needs a data folder to name scratch folders in; tests never start a process (`startNewInstance` stays a no-op).
    center.scratchDirectory = URL(fileURLWithPath: "/home/me/data/Alloy/Scratch", isDirectory: true)
    let id = ObjectIdentifier(center)
    BuiltinCommands.register(into: center, launcher: launcher, settings: { testSettingsControllers[id] },
                             themes: { testThemeControllers[id] }, connect: { testConnectControllers[id] })
    return center
}

@MainActor
private func cachedCenter(key: AnyObject, make: () -> CommandCenter) -> CommandCenter {
    let id = ObjectIdentifier(key)
    if let entry = testCenters[id], entry.key.object === key { return entry.center }
    let center = make()
    testCenters[id] = (WeakBox(key), center)
    return center
}

/// The Settings windows a test app opened, in order.
@MainActor
final class SettingsRig {
    let controller: SettingsWindowController
    let windows: WindowLog
    init(controller: SettingsWindowController, windows: WindowLog) {
        self.controller = controller
        self.windows = windows
    }
}

/// The windows a Settings controller opened, shared with its open closure (which exists before the rig does).
@MainActor
final class WindowLog {
    var items: [TestWindow] = []
}

@MainActor private var settingsRigs: [ObjectIdentifier: SettingsRig] = [:]

/// A workspace whose sessions run on `ScriptedTransport`s, collected in order.
@MainActor
final class Rig {
    let workspace: Workspace
    let root: URL
    /// Alloy's own data folder. Outside `root`, so a test that makes the project a git repo never sees it as project content.
    let appSupport: URL
    let transports = TransportBag()
    /// Autosave never fires on its own, so a save in a test comes from the code under test.
    let clock = ManualClock()
    /// Delivers file-system events by hand, so a test decides when an outside change arrives.
    let changes = ScriptedChangeSource()
    let secrets: any AgentSecretStore
    /// Where the project's files really are: `root` itself, or for a remote-host rig the tripwire folder behind its virtual root.
    let realRoot: URL

    /// `followEdits` is off by default: the UI tests drive the panel by hand and expect it to stay where they put it.
    init(followEdits: Bool = false, branch: String? = nil, agents: [AgentDefinition]? = nil, defaultAgentID: String? = nil,
         secrets: any AgentSecretStore = InMemorySecretStore(), detector customDetector: AgentDetector? = nil,
         remote: (host: any ProjectHost, virtual: URL, real: URL)? = nil) {
        self.secrets = secrets
        var settings = AlloySettings()
        settings.followEdits = followEdits
        settings.defaultAgentID = defaultAgentID
        if let remote {
            root = remote.virtual
            realRoot = remote.real
        } else {
            root = TempFiles.url("alloy-ui").resolvingSymlinksInPath()
            realRoot = root
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        appSupport = TempFiles.url("alloy-ui-support").resolvingSymlinksInPath()
        if let branch {
            try? FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try? "ref: refs/heads/\(branch)\n".write(to: root.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
        }
        let bag = transports, source = changes
        // With `agents`, ACP sessions run on scripted transports too (collected in the same bag, in launch order), and
        // every listed command counts as installed. Without, the workspace is exactly what the Claude-only tests had.
        var acpFactory: ACPTransportFactory?
        if agents != nil { acpFactory = { _ in bag.make() } }
        let definitions = agents ?? AgentPresets.all
        let found: @Sendable ([String]) -> [String: String] = { names in
            var out: [String: String] = [:]
            for n in names { out[n] = "/fake/" + n }
            return out
        }
        let detector = customDetector ?? AgentDetector(resolve: found, isExecutable: { _ in true }, home: "/nohome", helpRunner: { _ in nil })
        workspace = Workspace(projectRoot: root, appSupport: appSupport, settings: settings, host: remote?.host ?? LocalHost(),
                              locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                              makeTransport: { _ in bag.make() }, makeACPTransport: acpFactory,
                              agentDefinitions: { definitions }, agentSecrets: secrets,
                              agentDetector: detector,
                              autosaveClock: clock, changes: { _ in source })
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: appSupport)
    }
}

final class TransportBag: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [ScriptedTransport] = []
    func make() -> ScriptedTransport {
        let t = ScriptedTransport()
        lock.withLock { all.append(t) }
        return t
    }
    subscript(i: Int) -> ScriptedTransport { lock.withLock { all[i] } }
    var count: Int { lock.withLock { all.count } }
    var isEmpty: Bool { lock.withLock { all.isEmpty } }
}

/// Every element below `element` in the last published tree, pre-order.
@MainActor
func descendants(of element: TestElement, in window: TestWindow) -> [TestElement] {
    guard let all = try? window.elements(where: { _ in true }) else { return [] }
    let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    var out: [TestElement] = []
    var stack = element.children.reversed().map { $0 }
    while let id = stack.popLast() {
        guard let e = byID[id] else { continue }
        out.append(e)
        stack.append(contentsOf: e.children.reversed())
    }
    return out
}

extension Workspace {
    /// Shows the terminal as `toggleTerminal()` did before it took keyboard focus: for tests whose subject starts from
    /// an unfocused terminal.
    func showTerminalWithoutFocus() {
        var layout = terminalLayout
        layout.toggle(defaultCwd: terminalDefaultCwd)
        terminalLayout = layout
    }
}

// MARK: Multi-repo windows

extension Rig {
    /// A second workspace over this rig's folder and data (a restart, or another spelling of the folder via `root`), its
    /// sessions on this rig's scripted transports.
    func freshWorkspace(root other: URL? = nil) -> Workspace {
        var settings = AlloySettings()
        settings.followEdits = false
        let bag = transports, source = changes
        return Workspace(projectRoot: other ?? root, appSupport: appSupport, settings: settings,
                         locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                         makeTransport: { _ in bag.make() },
                         autosaveClock: clock, changes: { _ in source })
    }
}

/// The terminal stores of a multi-repo test window: one scripted spawner per workspace, made when a repo first asks for its
/// store, so a spawner that was never made proves a store was never touched.
@MainActor
final class ScriptedTerminals {
    private var spawners: [ObjectIdentifier: ScriptedPtySpawner] = [:]
    private(set) var stores: [TerminalPanelStore] = []

    func make(_ workspace: Workspace) -> TerminalPanelStore {
        let spawner = ScriptedPtySpawner()
        spawners[ObjectIdentifier(workspace)] = spawner
        let store = TerminalPanelStore(workspace: workspace, spawner: spawner)
        stores.append(store)
        return store
    }

    /// The spawner of `workspace`'s store; nil while the repo never asked for one.
    func spawner(for workspace: Workspace) -> ScriptedPtySpawner? { spawners[ObjectIdentifier(workspace)] }
    /// How many shells `workspace`'s store started (0 when it has no store).
    func spawnCount(for workspace: Workspace) -> Int { spawner(for: workspace)?.spawned.count ?? 0 }
}

/// A launcher over `count` rigs, each added dormant, with scripted terminals and a log of the repos it started services for.
@MainActor
final class MultiRepo {
    let model = LauncherModel()
    let rigs: [Rig]
    let repos: [OpenRepo]
    let terminals = ScriptedTerminals()
    private(set) var started: [String] = []

    init(_ count: Int) {
        rigs = (0..<count).map { _ in Rig() }
        let model = model
        repos = rigs.map { model.add($0.workspace) }
        let terminals = terminals
        model.makeTerminal = { terminals.make($0) }
        model.startServices = { [weak self] in self?.started.append($0.projectRoot.path) }
    }

    /// The app's root view over the launcher, in a headless window.
    func window() throws -> TestWindow {
        let model = model
        return try TestWindow(size: Size(width: Pixels(1200), height: Pixels(800))) {
            launcherRoot(model: model, center: testCenter(for: model))
        }
    }
}
