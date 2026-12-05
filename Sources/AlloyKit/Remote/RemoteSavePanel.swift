import AlloyCore
import Foundation
import MetalUI
import Observation

/// What the server-side picker is for: choosing where to save, or a file to open.
public enum RemotePickerMode: Sendable { case save, open }

/// What Save As (or the first save of an Untitled tab), or File > Open…, asks of a remote window's server-side picker.
public struct RemoteSaveRequest: Sendable {
    /// The server's file system (the window's `RemoteHost`).
    public var fs: any HostFileSystem
    /// The server's name, as the window shows it.
    public var alias: String
    /// The project root on the server: the picker starts in `folder` and never goes above this.
    public var root: URL
    public var folder: URL
    /// The name the field starts with.
    public var name: String
    public var mode: RemotePickerMode

    public init(fs: any HostFileSystem, alias: String, root: URL, folder: URL, name: String, mode: RemotePickerMode = .save) {
        self.fs = fs; self.alias = alias; self.root = root; self.folder = folder; self.name = name; self.mode = mode
    }
}

/// Where the user chose to save on the server: the path, and the stamp of the file there when they agreed to replace it
/// (nil for a new file). `Workspace.saveAs(…, replacing:)` writes only if the file is still that one.
public struct RemoteSaveTarget: Equatable, Sendable {
    public var url: URL
    public var replacing: FileStamp?
    public init(url: URL, replacing: FileStamp?) { self.url = url; self.replacing = replacing }
}

/// The state of one server-side save picker: the project's folders on the server (listed through the window's own host,
/// as the Connect window's browser lists them), a file name, and the "Replace it?" question for a file that is there.
/// A remote window never uses this Mac's save panel: it would browse this Mac's disk and the write would land on the server.
@MainActor @Observable
public final class RemoteSavePanelModel {
    public let alias: String
    public let mode: RemotePickerMode
    /// The project root on the server (normalized, no trailing slash): Up stops here.
    public let root: String
    /// The folder shown.
    public private(set) var path: String
    /// Its folders and files, sorted.
    public private(set) var folders: [String] = []
    public private(set) var files: [String] = []
    public var name: String
    public private(set) var isListing = false
    public private(set) var error: String?
    /// "“<name>” already exists on <host>. Replace it?" while that question shows.
    public private(set) var replaceQuestion: String?

    @ObservationIgnored private let fs: any HostFileSystem
    @ObservationIgnored private var finish: ((RemoteSaveTarget?) -> Void)?
    @ObservationIgnored private var pending: RemoteSaveTarget?
    @ObservationIgnored private var loadToken = 0
    @ObservationIgnored private var work: Task<Void, Never>?

    /// `finish` runs once, with the target or nil (cancelled, or the window closed).
    init(_ request: RemoteSaveRequest, finish: @escaping (RemoteSaveTarget?) -> Void) {
        fs = request.fs
        alias = request.alias
        mode = request.mode
        root = RemoteSavePanelModel.plain(request.root.path)
        let folder = RemoteSavePanelModel.plain(request.folder.path)
        path = RemoteSavePanelModel.isInside(folder, root) ? folder : RemoteSavePanelModel.plain(request.root.path)
        name = request.name
        self.finish = finish
    }

    /// Lists `target`; on success it becomes the shown folder, on failure the old one stays with the error.
    func load(_ target: String) async {
        loadToken += 1
        let mine = loadToken
        isListing = true
        error = nil
        do {
            let entries = try await fs.list(URL.hostPath(target, isDirectory: true))
            guard mine == loadToken else { return }
            path = target
            let order: (String, String) -> Bool = { $0.localizedStandardCompare($1) == .orderedAscending }
            folders = entries.filter(\.isDirectory).map(\.name).sorted(by: order)
            files = entries.filter { !$0.isDirectory }.map(\.name).sorted(by: order)
        } catch {
            guard mine == loadToken else { return }
            self.error = "Couldn't list \(target) on \(alias): \(error.localizedDescription)"
        }
        isListing = false
    }

    /// The folder shown first.
    func start() { run { await $0.load($0.path) } }

    func enter(_ folder: String) {
        let target = path == "/" ? "/" + folder : path + "/" + folder
        run { await $0.load(target) }
    }

    /// Up one folder, never above the project root.
    var canGoUp: Bool { path != root }

    func up() {
        guard canGoUp else { return }
        let parent = (path as NSString).deletingLastPathComponent
        run { await $0.load(parent.isEmpty ? "/" : parent) }
    }

    /// A file of the list fills the name field (saving then asks to replace it).
    func pick(_ file: String) { name = file }

    /// Open (an open picker): the named file finishes with its path; a folder opens in the list; nothing there says so.
    /// Nothing is ever written.
    func open() async {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/") else {
            error = trimmed.isEmpty ? "Choose a file." : "A file name can't contain \u{201C}/\u{201D} or be \u{201C}.\u{201D} or \u{201C}..\u{201D}."
            return
        }
        error = nil
        let url = URL.hostPath(path, isDirectory: true).appendingHostPath(trimmed)
        switch await fs.kind(url) {
        case .file:
            done(RemoteSaveTarget(url: url, replacing: nil))
        case .directory:
            name = ""
            enter(trimmed)
        case .missing:
            error = "\u{201C}\(trimmed)\u{201D} isn't on \(alias)."
        case .other:
            error = "Can't open \u{201C}\(trimmed)\u{201D} on \(alias)."
        }
    }

    /// Save: checks the name, then the server. A folder there is refused; a file there asks "Replace it?" (its stamp is
    /// what the write later checks); nothing there finishes with a new file.
    func save() async {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/") else {
            error = trimmed.isEmpty ? "Type a file name." : "A file name can't contain \u{201C}/\u{201D} or be \u{201C}.\u{201D} or \u{201C}..\u{201D}."
            return
        }
        error = nil
        let url = URL.hostPath(path, isDirectory: true).appendingHostPath(trimmed)
        switch await fs.kind(url) {
        case .missing:
            done(RemoteSaveTarget(url: url, replacing: nil))
        case .directory:
            error = "\u{201C}\(trimmed)\u{201D} is a folder on \(alias)."
        case .file, .other:
            guard let stamp = await fs.stamp(url) else { done(RemoteSaveTarget(url: url, replacing: nil)); return }
            pending = RemoteSaveTarget(url: url, replacing: stamp)
            replaceQuestion = Self.replaceQuestion(name: trimmed, host: alias)
        }
    }

    /// The answer to "Replace it?": Replace finishes with that file's stamp; Cancel goes back to the picker.
    func answerReplace(_ replace: Bool) {
        replaceQuestion = nil
        let target = pending
        pending = nil
        if replace, let target { done(target) }
    }

    /// The question went away without a button (a button's action has already run and cleared it): Cancel.
    func replaceDismissed() {
        guard replaceQuestion != nil else { return }
        answerReplace(false)
    }

    func cancel() { done(nil) }

    /// The window went: nothing is chosen.
    func gone() { done(nil) }

    public static func replaceQuestion(name: String, host: String) -> String {
        "\u{201C}\(name)\u{201D} already exists on \(host). Replace it?"
    }

    /// Waits for the listing in flight (tests).
    func settle() async { await work?.value }

    private func done(_ target: RemoteSaveTarget?) {
        work?.cancel()
        let finish = finish
        self.finish = nil
        finish?(target)
    }

    private func run(_ body: @escaping @MainActor (RemoteSavePanelModel) async -> Void) {
        work?.cancel()
        work = Task { [weak self] in
            guard let self else { return }
            await body(self)
        }
    }

    static func plain(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    static func isInside(_ path: String, _ root: String) -> Bool {
        root == "/" ? path.hasPrefix("/") : path == root || path.hasPrefix(root + "/")
    }
}

/// The picker's window root: a title island over the browser, as the Connect window is laid out.
public struct RemoteSavePanelRoot: Component {
    let model: RemoteSavePanelModel
    var themes: ThemeController?
    let gone: @MainActor () -> Void

    public var content: some ElementGroup {
        let model = model, gone = gone
        let style = themes?.style ?? .defaults
        let gutter = Pixels(Float(style.gutter))
        VStack(spacing: 0) {
            SettingsTitleIsland(style: style, title: "\(model.mode == .open ? "Open" : "Save") on \(model.alias)", textIdentifier: "remote-save-title",
                                islandIdentifier: "island-remote-save-title").equatable()
            VStack(spacing: 0) {
                RemoteSavePanelView(model: model, style: style)
                    .island(style: style, identifier: "island-remote-save")
            }
            .padding(Edges(top: Pixels(0), right: gutter, bottom: gutter, left: gutter))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .windowTitleBarMetrics(height: Pixels(Float(style.titleBandHeight)),
                               controlsLeading: Pixels(Float(style.titleControlsLeading)))
        .background { WindowBackdropView(style: style).equatable() }
        .onDisappear { gone() }
    }
}

/// The picker's root as an element.
@MainActor
public func remoteSavePanelElement(_ root: RemoteSavePanelRoot) -> some Element {
    VStack(spacing: 0) { root }
}

struct RemoteSavePanelView: Component {
    let model: RemoteSavePanelModel
    let style: AppearanceStyle

    var content: some ElementGroup {
        let model = model
        VStack(alignment: .leading, spacing: Pixels(10)) {
            HStack(spacing: Pixels(8)) {
                Button("Up") { model.up() }.disabled(!model.canGoUp).accessibilityIdentifier("remote-save-up")
                Text(verbatim: "\(model.alias):\(model.path)").font(size: 12).lineLimit(1).accessibilityIdentifier("remote-save-path")
                Spacer()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Pixels(0)) {
                    // A folder opens on a double-click; a file fills the name field.
                    ForEach(model.folders, id: \.self) { folder in
                        row(icon: "folder", name: folder, muted: false, identifier: "remote-save-dir-\(folder)") { clicks in
                            if clicks == 2 { model.enter(folder) }
                        }
                    }
                    ForEach(model.files, id: \.self) { file in
                        row(icon: "doc", name: file, muted: true, identifier: "remote-save-file-\(file)") { clicks in
                            model.pick(file)
                            if clicks == 2, model.mode == .open { Task { await model.open() } }
                        }
                    }
                    if model.isListing {
                        Text("Loading\u{2026}").font(size: 12).foregroundColor(.mutedInk)
                            .padding(Edges(top: Pixels(5), right: Pixels(10), bottom: Pixels(5), left: Pixels(10)))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let error = model.error {
                Text(verbatim: error).font(size: 11).foregroundColor(.errorInk).accessibilityIdentifier("remote-save-error")
            }
            HStack(spacing: Pixels(8)) {
                Text(model.mode == .open ? "Open" : "Save as").font(size: 12).foregroundColor(.mutedInk)
                TextField("Name", text: Binding(get: { model.name }, set: { model.name = $0 }))
                    .onSubmit { Task { await (model.mode == .open ? model.open() : model.save()) } }
                    .accessibilityIdentifier("remote-save-name")
            }
            HStack(spacing: Pixels(8)) {
                Spacer()
                Button("Cancel") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("remote-save-cancel")
                Button(model.mode == .open ? "Open" : "Save") { Task { await (model.mode == .open ? model.open() : model.save()) } }
                    .accessibilityIdentifier("remote-save-save")
            }
        }
        .padding(Pixels(20))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .buttonStyle(PillButtonStyle(style: style))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-save-view")
        .alert(model.replaceQuestion ?? "", isPresented: Binding(get: { model.replaceQuestion != nil },
                                                                 set: { if !$0 { model.replaceDismissed() } })) {
            Button("Replace") { model.answerReplace(true) }
                .accessibilityIdentifier("remote-save-replace")
            Button("Cancel", role: .cancel) { model.answerReplace(false) }
                .accessibilityIdentifier("remote-save-replace-cancel")
        } message: {
            Text(verbatim: "Saving replaces the file on the server.")
        }
    }

    private func row(icon: String, name: String, muted: Bool, identifier: String,
                     tapped: @escaping @MainActor (Int) -> Void) -> some Element {
        HStack(spacing: Pixels(8)) {
            Image(systemName: icon).font(.system(size: 12)).foregroundColor(.mutedInk).accessibilityHidden(true)
            if muted {
                Text(verbatim: name).font(size: 13).lineLimit(1).foregroundColor(.mutedInk)
            } else {
                Text(verbatim: name).font(size: 13).lineLimit(1)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Edges(top: Pixels(5), right: Pixels(10), bottom: Pixels(5), left: Pixels(10)))
        .gesture(SpatialTapGesture().onEnded { value in tapped(value.clickCount) })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

/// Opens the server-side save or open picker, one at a time (asking again while one is open fronts it and chooses nothing).
@MainActor
public final class RemoteSavePanelController {
    public typealias Opener = @MainActor (_ title: String, _ size: Size<Pixels>, _ minSize: Size<Pixels>,
                                          _ root: RemoteSavePanelRoot) throws -> Window

    public static let windowSize = Size(width: Pixels(520), height: Pixels(520))
    public static let minimumSize = Size(width: Pixels(420), height: Pixels(360))

    private let opener: Opener
    private var window: Window?
    /// The shown picker's model (tests drive it).
    public private(set) var model: RemoteSavePanelModel?
    /// Whether a picker window is open.
    public var isShowing: Bool { window != nil }

    /// The project window is going: closes the picker, choosing nothing (so the caller writes nothing).
    public func dismiss() { model?.cancel() }

    public init(opener: @escaping Opener) { self.opener = opener }

    /// Shows the picker for `request` and returns what the user chose (nil when cancelled or closed).
    public func choose(_ request: RemoteSaveRequest, themes: ThemeController?) async -> RemoteSaveTarget? {
        if let window {
            window.makeKeyAndOrderFront()
            return nil
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<RemoteSaveTarget?, Never>) in
            let box = WindowBox()
            let model = RemoteSavePanelModel(request) { [weak self] target in
                self?.window = nil
                self?.model = nil
                box.window?.close()
                box.window = nil
                continuation.resume(returning: target)
            }
            let root = RemoteSavePanelRoot(model: model, themes: themes, gone: { model.gone() })
            guard let opened = try? opener("\(request.mode == .open ? "Open" : "Save") on \(request.alias)", Self.windowSize, Self.minimumSize, root) else {
                model.cancel()
                return
            }
            box.window = opened
            window = opened
            self.model = model
            model.start()
        }
    }

    @MainActor private final class WindowBox { var window: Window? }
}
