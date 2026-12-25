import AlloyCore
import Foundation
import MetalUI
import Observation

/// Why a connection to a server failed, in the terms the window shows. `init(_: SSHError)` (LiveRemoteBrowser.swift) maps
/// the SSH link's errors onto it.
public enum ConnectFailure: Error, Equatable, Sendable {
    case auth
    case hostKey(fingerprint: String)
    case unreachable(String)
    case notInstalled
    case unsupported(String)
    /// This copy of Alloy ships no server program for the server's platform ("Linux x86_64").
    case noServerProgram(String)
    case versionMismatch(String)
    case other(String)

    /// The sentence the window shows for `alias`.
    public func message(alias: String) -> String {
        switch self {
        case .auth:
            return "Couldn't sign in to \(alias). Alloy only uses ssh keys; see \"Connecting to a server\" in the README."
        case .hostKey(let fingerprint) where fingerprint.isEmpty:
            // ssh under BatchMode names no key for one it has never seen.
            return "Alloy doesn't know this server's key yet. Open Terminal to check and accept it."
        case .hostKey(let fingerprint):
            return "\(alias) isn't a trusted host yet (key \(fingerprint)). Open Terminal, accept it, then connect again."
        case .unreachable(let detail):
            return "Alloy couldn't reach \(alias): \(detail)"
        case .notInstalled:
            return "Alloy isn't installed on \(alias) yet."
        case .unsupported(let uname):
            return "This server isn't supported yet (\(uname))."
        case .noServerProgram(let platform):
            return "This copy of Alloy has no server program for \(platform). Install the full Alloy download, then try again."
        case .versionMismatch(let detail):
            return "Alloy on \(alias) is a different version (\(detail)). Update both."
        case .other(let detail):
            return "Connecting to \(alias) failed: \(detail)"
        }
    }
}

/// What the window needs of a server: connect, then list folders. The live one, over the SSH link, is provided by the app.
@MainActor
public protocol RemoteBrowsing: AnyObject {
    /// Connects to `alias` and returns the home folder on the server.
    func connect(alias: String) async throws -> String
    func list(_ path: String) async throws -> [HostDirEntry]
    /// Ends the connection `connect` opened, if any (the window closed). Browsing again needs a new `connect`.
    func close() async
}

extension RemoteBrowsing {
    public func close() async {}
}

/// The state of one Connect window: the host choice, the connection, then the folder browser.
@MainActor @Observable
public final class ConnectModel {
    public enum Phase: Equatable {
        case choosing
        case connecting(String)
        case failed(alias: String, ConnectFailure)
        case browsing
    }

    public private(set) var phase = Phase.choosing
    /// Recent hosts first, then the ssh config's, once each.
    public let hosts: [String]
    /// The free-text host field: `user@host` or a Tailscale name.
    public var freeText = ""
    public private(set) var inputError: String?

    public private(set) var alias = ""
    public private(set) var path = "/"
    /// Folder names of `path`, sorted.
    public private(set) var folders: [String] = []
    public var selected: String?
    public private(set) var isListing = false
    public private(set) var listError: String?

    @ObservationIgnored private let browsing: any RemoteBrowsing
    @ObservationIgnored private let launch: @MainActor (RemoteTarget) -> Void
    @ObservationIgnored private let openTerminal: @MainActor (String) -> Void
    /// Runs after a project was launched, so the window can close.
    @ObservationIgnored var launched: (@MainActor () -> Void)?
    /// Bumped by every connect and Back, so the answer of an abandoned one is ignored.
    @ObservationIgnored private var generation = 0
    /// Bumped by every connect, listing, Back: only the newest listing may change what the window shows.
    @ObservationIgnored private var loadToken = 0
    @ObservationIgnored private var work: Task<Void, Never>?

    /// `sshConfigHosts` are the aliases of the user's ssh config; `recents` supply their remote hosts first.
    init(browsing: any RemoteBrowsing, sshConfigHosts: [String], recents: [RecentProject],
         launch: @escaping @MainActor (RemoteTarget) -> Void, openTerminal: @escaping @MainActor (String) -> Void) {
        self.browsing = browsing
        self.launch = launch
        self.openTerminal = openTerminal
        var seen = Set<String>()
        hosts = (recents.compactMap { $0.remote?.alias } + sshConfigHosts).filter { seen.insert($0).inserted }
    }

    /// Starts a connection from a button or Return. The tests await `connect(alias:)` itself.
    func beginConnect(alias: String) {
        work?.cancel()
        work = Task { [weak self] in await self?.connect(alias: alias) }
    }

    /// Connects to the host typed into the free-text field.
    func connectToFreeText() {
        let text = freeText.trimmingCharacters(in: .whitespaces)
        guard RemoteTarget.isValidAlias(text) else {
            inputError = text.isEmpty ? "Type a host, or pick one below." : "That isn't a host name ssh can use. Type user@host or a Tailscale name, without spaces."
            return
        }
        inputError = nil
        beginConnect(alias: text)
    }

    public func connect(alias: String) async {
        guard RemoteTarget.isValidAlias(alias) else {
            phase = .failed(alias: alias, .other("that isn't a valid host name."))
            return
        }
        generation += 1
        loadToken += 1
        let mine = generation
        phase = .connecting(alias)
        do {
            let home = try await browsing.connect(alias: alias)
            guard mine == generation else { return }
            self.alias = alias
            path = home
            folders = []; selected = nil; listError = nil
            phase = .browsing
            await load(home)
        } catch let failure as ConnectFailure {
            guard mine == generation else { return }
            phase = .failed(alias: alias, failure)
        } catch {
            guard mine == generation else { return }
            phase = .failed(alias: alias, .other("\(error)"))
        }
    }

    /// Shows `failure` for `alias`, as a failed connect would (a remote project that could not open).
    public func show(_ failure: ConnectFailure, alias: String) {
        generation += 1
        loadToken += 1
        work?.cancel()
        isListing = false
        phase = .failed(alias: alias, failure)
    }

    /// Back to the host choice, from a failure, a connection in progress or the browser.
    func back() {
        generation += 1
        loadToken += 1
        work?.cancel()
        isListing = false
        phase = .choosing
    }

    /// Lists `target`; on success it becomes the shown folder, on failure the old one stays with the error.
    func load(_ target: String) async {
        // A listing cancelled before it started never shows anything.
        if Task.isCancelled { return }
        loadToken += 1
        let mine = loadToken
        isListing = true
        listError = nil
        do {
            let entries = try await browsing.list(target)
            guard mine == loadToken else { return }
            path = target
            folders = entries.filter(\.isDirectory).map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            selected = nil
        } catch is CancellationError {
            return
        } catch {
            guard mine == loadToken else { return }
            listError = "Couldn't list \(target): \(error)"
        }
        isListing = false
    }

    private func child(_ name: String) -> String { path == "/" ? "/" + name : path + "/" + name }

    func enter(_ name: String) { work?.cancel(); work = Task { [weak self] in guard let self else { return }; await load(child(name)) } }

    func up() {
        guard path != "/" else { return }
        let parent = (path as NSString).deletingLastPathComponent
        work?.cancel()
        work = Task { [weak self] in await self?.load(parent.isEmpty ? "/" : parent) }
    }

    /// Opens the selected folder, or the shown one when none is selected, in a new Alloy.
    func openSelected() {
        guard phase == .browsing else { return }
        let target = RemoteTarget(alias: alias, path: selected.map(child) ?? path)
        launch(target)
        launched?()
    }

    /// The host-key failure's button: `ssh <alias>` in Terminal.app.
    func openTerminalForFailure() {
        if case .failed(let alias, .hostKey) = phase { openTerminal(alias) }
    }

    /// Waits for the connection or listing in flight (tests).
    func settle() async { await work?.value }
}

/// The root of the Connect window, in the Settings window's layout: a title island over one content island.
public struct ConnectWindowRoot: Component {
    let model: ConnectModel
    var themes: ThemeController?
    let close: @MainActor () -> Void
    let gone: @MainActor () -> Void

    init(model: ConnectModel, themes: ThemeController?, close: @escaping @MainActor () -> Void, gone: @escaping @MainActor () -> Void) {
        self.model = model; self.themes = themes; self.close = close; self.gone = gone
    }

    public var content: some ElementGroup {
        let close = close, gone = gone, model = model
        let style = themes?.style ?? .defaults
        let gutter = Pixels(Float(style.gutter))
        ZStack {
            VStack(spacing: 0) {
                SettingsTitleIsland(style: style, title: "Connect to Server", textIdentifier: "connect-title",
                                    islandIdentifier: "island-connect-title").equatable()
                VStack(spacing: 0) {
                    ConnectView(model: model, style: style)
                        .island(style: style, identifier: "island-connect")
                }
                .padding(Edges(top: Pixels(0), right: gutter, bottom: gutter, left: gutter))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .windowTitleBarMetrics(height: Pixels(Float(style.titleBandHeight)),
                                   controlsLeading: Pixels(Float(style.titleControlsLeading)))
            Button("Close Connect") { close() }
                .keyboardShortcut(.cancelAction)
                .frame(width: Pixels(0), height: Pixels(0))
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { WindowBackdropView(style: style).equatable() }
        .onDisappear { gone() }
    }
}

/// The window's root as an element.
@MainActor
public func connectWindowElement(_ root: ConnectWindowRoot) -> some Element {
    VStack(spacing: 0) { root }
}

struct ConnectView: Component {
    let model: ConnectModel
    let style: AppearanceStyle

    var content: some ElementGroup {
        let model = model, style = style
        VStack(alignment: .leading, spacing: Pixels(12)) {
            switch model.phase {
            case .choosing: chooser(model)
            case .connecting(let alias): progress(alias, model)
            case .failed(let alias, let failure): failed(alias, failure, model)
            case .browsing: browser(model)
            }
        }
        .padding(Pixels(20))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .buttonStyle(PillButtonStyle(style: style))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("connect-view")
    }

    @ElementBuilder
    private func chooser(_ model: ConnectModel) -> some ElementGroup {
        Text("Pick a server from your ssh config, or type a host.").font(size: 12).foregroundColor(.mutedInk)
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(0)) {
                ForEach(model.hosts, id: \.self) { host in
                    HStack(spacing: Pixels(8)) {
                        Image(systemName: "server.rack").font(.system(size: 12)).foregroundColor(.mutedInk).accessibilityHidden(true)
                        Text(verbatim: host).font(size: 13)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Edges(top: Pixels(6), right: Pixels(10), bottom: Pixels(6), left: Pixels(10)))
                    .onTapGesture { model.beginConnect(alias: host) }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("connect-host-\(host)")
                }
                if model.hosts.isEmpty {
                    Text("No hosts in ~/.ssh/config yet.").font(size: 12).foregroundColor(.mutedInk)
                        .padding(Edges(top: Pixels(6), right: Pixels(10), bottom: Pixels(6), left: Pixels(10)))
                        .accessibilityIdentifier("connect-no-hosts")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        Text("Other host (user@host or a Tailscale name)").font(size: 12).foregroundColor(.mutedInk)
        HStack(spacing: Pixels(8)) {
            TextField("user@host", text: Binding(get: { model.freeText }, set: { model.freeText = $0 }))
                .onSubmit { model.connectToFreeText() }
                .accessibilityIdentifier("connect-free-text")
            Button("Connect") { model.connectToFreeText() }.accessibilityIdentifier("connect-go")
        }
        if let error = model.inputError {
            Text(verbatim: error).font(size: 11).foregroundColor(.errorInk).accessibilityIdentifier("connect-input-error")
        }
    }

    @ElementBuilder
    private func progress(_ alias: String, _ model: ConnectModel) -> some ElementGroup {
        Text(verbatim: "Connecting to \(alias)\u{2026}").font(size: 13).accessibilityIdentifier("connect-progress")
        Button("Cancel") { model.back() }.accessibilityIdentifier("connect-back")
        Spacer()
    }

    @ElementBuilder
    private func failed(_ alias: String, _ failure: ConnectFailure, _ model: ConnectModel) -> some ElementGroup {
        Text(verbatim: failure.message(alias: alias)).font(size: 12).foregroundColor(.errorInk)
            .accessibilityIdentifier("connect-error")
        if case .hostKey(let fingerprint) = failure {
            if !fingerprint.isEmpty { Text(verbatim: fingerprint).font(size: 12).accessibilityIdentifier("connect-fingerprint") }
            Button("Open Terminal") { model.openTerminalForFailure() }.accessibilityIdentifier("connect-open-terminal")
        }
        Button("Back") { model.back() }.accessibilityIdentifier("connect-back")
        Spacer()
    }

    @ElementBuilder
    private func browser(_ model: ConnectModel) -> some ElementGroup {
        HStack(spacing: Pixels(8)) {
            Button("Up") { model.up() }.disabled(model.path == "/").accessibilityIdentifier("connect-up")
            Text(verbatim: "\(model.alias):\(model.path)").font(size: 12).lineLimit(1).accessibilityIdentifier("connect-path")
            Spacer()
        }
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(0)) {
                ForEach(model.folders, id: \.self) { name in
                    HStack(spacing: Pixels(8)) {
                        Image(systemName: "folder").font(.system(size: 12)).foregroundColor(.mutedInk).accessibilityHidden(true)
                        Text(verbatim: name).font(size: 13).lineLimit(1)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Edges(top: Pixels(5), right: Pixels(10), bottom: Pixels(5), left: Pixels(10)))
                    .background(model.selected == name ? Color.commandTint : Color.clear)
                    // One gesture: select at once, open on the second click of a double-click.
                    .gesture(SpatialTapGesture().onEnded { value in
                        model.selected = name
                        if value.clickCount == 2 { model.enter(name) }
                    })
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("connect-dir-\(name)")
                }
                if model.isListing {
                    Text("Loading\u{2026}").font(size: 12).foregroundColor(.mutedInk).accessibilityIdentifier("connect-listing")
                        .padding(Edges(top: Pixels(5), right: Pixels(10), bottom: Pixels(5), left: Pixels(10)))
                } else if model.folders.isEmpty && model.listError == nil {
                    Text("No folders here.").font(size: 12).foregroundColor(.mutedInk).accessibilityIdentifier("connect-empty")
                        .padding(Edges(top: Pixels(5), right: Pixels(10), bottom: Pixels(5), left: Pixels(10)))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        if let error = model.listError {
            Text(verbatim: error).font(size: 11).foregroundColor(.errorInk).accessibilityIdentifier("connect-list-error")
        }
        HStack(spacing: Pixels(8)) {
            Button("Back") { model.back() }.accessibilityIdentifier("connect-back")
            Spacer()
            Button("Open") { model.openSelected() }.accessibilityIdentifier("connect-open")
        }
    }
}

/// Opens the Connect window, one at a time (asking again fronts the open one), as Settings does.
@MainActor
public final class ConnectWindowController {
    public typealias Opener = @MainActor (_ title: String, _ size: Size<Pixels>, _ minSize: Size<Pixels>,
                                          _ root: ConnectWindowRoot) throws -> Window

    public static let windowSize = Size(width: Pixels(520), height: Pixels(560))
    public static let minimumSize = Size(width: Pixels(420), height: Pixels(360))

    private let opener: Opener
    private let browsing: any RemoteBrowsing
    private let sshConfig: @MainActor () -> [String]
    private let recents: @MainActor () -> [RecentProject]
    private let launch: @MainActor (RemoteTarget) -> Void
    private let openTerminal: @MainActor (String) -> Void
    public private(set) var window: Window?
    /// The shown window's model (tests drive it).
    public private(set) var model: ConnectModel?

    /// `launch` starts a new Alloy with the target's argument and records it as a recent; `openTerminal` runs `ssh <alias>` in Terminal.
    public init(opener: @escaping Opener, browsing: any RemoteBrowsing,
                sshConfig: @escaping @MainActor () -> [String], recents: @escaping @MainActor () -> [RecentProject],
                launch: @escaping @MainActor (RemoteTarget) -> Void, openTerminal: @escaping @MainActor (String) -> Void) {
        self.opener = opener; self.browsing = browsing; self.sshConfig = sshConfig; self.recents = recents
        self.launch = launch; self.openTerminal = openTerminal
    }

    public var isOpen: Bool { window != nil }

    public func open(themes: ThemeController?) {
        if let window {
            window.makeKeyAndOrderFront()
            return
        }
        let model = ConnectModel(browsing: browsing, sshConfigHosts: sshConfig(), recents: recents(),
                                 launch: launch, openTerminal: openTerminal)
        let box = WindowBox()
        model.launched = { box.window?.close() }
        let browsing = browsing
        let root = ConnectWindowRoot(model: model, themes: themes, close: { box.window?.close() },
                                     gone: { [weak self] in
                                         self?.window = nil; self?.model = nil
                                         // The browser's short-lived link ends with the window.
                                         Task { await browsing.close() }
                                     })
        guard let opened = try? opener("Connect to Server", Self.windowSize, Self.minimumSize, root) else { return }
        box.window = opened
        window = opened
        self.model = model
    }

    /// Opens the window (or fronts it) showing `failure` for `alias`: a remote project that could not open.
    public func open(themes: ThemeController?, showing failure: ConnectFailure, alias: String) {
        open(themes: themes)
        model?.show(failure, alias: alias)
    }

    public func close() {
        window?.close()
        window = nil
        model = nil
        let browsing = browsing
        Task { await browsing.close() }
    }

    @MainActor private final class WindowBox { var window: Window? }
}
