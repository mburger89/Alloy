import AlloyCore
@testable import AlloyKit
import AlloyRemote
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// A server in memory: no network, no ssh.
@MainActor
final class FakeRemoteBrowsing: RemoteBrowsing {
    var home = "/home/me"
    var tree: [String: [HostDirEntry]] = [:]
    var failure: (any Error)?
    /// Suspends `connect` until it returns, so a test can act while the connection is in flight.
    var gate: (@MainActor () async -> Void)?
    /// Suspends `list` for a path until it returns.
    var listGate: (@MainActor (String) async -> Void)?
    private(set) var connected: [String] = []
    private(set) var listed: [String] = []

    func connect(alias: String) async throws -> String {
        connected.append(alias)
        await gate?()
        if let failure { throw failure }
        return home
    }

    func list(_ path: String) async throws -> [HostDirEntry] {
        listed.append(path)
        await listGate?(path)
        guard let entries = tree[path] else { throw ConnectFailure.other("no such folder") }
        return entries
    }

    static func dir(_ name: String) -> HostDirEntry { HostDirEntry(name: name, isDirectory: true, isSymlink: false, isRegularFile: false) }
    static func file(_ name: String) -> HostDirEntry { HostDirEntry(name: name, isDirectory: false, isSymlink: false, isRegularFile: true) }
}

@MainActor @Suite struct ConnectWindowTests {
    private struct Harness {
        let fake: FakeRemoteBrowsing
        let model: ConnectModel
        let window: TestWindow
        let launched: Box<[RemoteTarget]>
        let terminals: Box<[String]>
    }

    final class Box<T> { var value: T; init(_ v: T) { value = v } }

    private func harness(sshConfig: [String] = ["mini", "work"], recents: [RecentProject] = []) throws -> Harness {
        let fake = FakeRemoteBrowsing()
        fake.tree = ["/home/me": [FakeRemoteBrowsing.dir("src"), FakeRemoteBrowsing.file("notes.txt"), FakeRemoteBrowsing.dir("Docs")],
                     "/home/me/src": [FakeRemoteBrowsing.dir("app")],
                     "/home/me/Docs": [], "/home/me/src/app": [], "/": [FakeRemoteBrowsing.dir("home")]]
        let launched = Box<[RemoteTarget]>([]), terminals = Box<[String]>([])
        let model = ConnectModel(browsing: fake, sshConfigHosts: sshConfig, recents: recents,
                                 launch: { launched.value.append($0) }, openTerminal: { terminals.value.append($0) })
        let window = try TestWindow(size: ConnectWindowController.windowSize) {
            connectWindowElement(ConnectWindowRoot(model: model, themes: nil, close: {}, gone: {}))
        }
        window.tick(); window.tick()
        return Harness(fake: fake, model: model, window: window, launched: launched, terminals: terminals)
    }

    private func text(_ window: TestWindow, _ id: String) throws -> String {
        let e = try window.element(identifier: id)
        return e.label ?? e.value ?? ""
    }

    private func settle(_ h: Harness, until condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { await Task.yield(); h.window.tick() }
        h.window.tick(); h.window.tick()
    }

    @Test func connectWindowListsHostsAndBrowses() async throws {
        let recent = RecentProject(remote: RemoteTarget(alias: "vps", path: "/srv"))
        let h = try harness(recents: [recent, RecentProject(local: "/work/x"), RecentProject(remote: RemoteTarget(alias: "mini", path: "/a"))])
        #expect(h.model.hosts == ["vps", "mini", "work"])
        for host in ["vps", "mini", "work"] { _ = try h.window.element(identifier: "connect-host-\(host)") }

        try h.window.click(h.window.element(identifier: "connect-host-mini"))
        await settle(h) { h.model.phase == .browsing && !h.model.isListing }
        #expect(h.fake.connected == ["mini"])
        #expect(try text(h.window, "connect-path") == "mini:/home/me")
        // Folders only, sorted naturally.
        #expect(h.model.folders == ["Docs", "src"])
        #expect(throws: (any Error).self) { try h.window.element(identifier: "connect-dir-notes.txt") }

        try h.window.click(h.window.element(identifier: "connect-dir-src"))
        #expect(h.model.selected == "src", "a single click selects at once")
        try h.window.doubleClick(h.window.element(identifier: "connect-dir-src"))
        await settle(h) { h.model.path == "/home/me/src" && !h.model.isListing }
        #expect(h.model.folders == ["app"])
        try h.window.click(h.window.element(identifier: "connect-up"))
        await settle(h) { h.model.path == "/home/me" && !h.model.isListing }
        #expect(h.model.folders == ["Docs", "src"])

        // Select and Open.
        try h.window.click(h.window.element(identifier: "connect-dir-src"))
        #expect(h.model.selected == "src")
        try h.window.click(h.window.element(identifier: "connect-open"))
        #expect(h.launched.value == [RemoteTarget(alias: "mini", path: "/home/me/src")])
    }

    @Test func openWithoutASelectionOpensTheShownFolderAndRootJoinsCleanly() async throws {
        let h = try harness()
        h.fake.home = "/"
        await h.model.connect(alias: "mini")
        h.model.selected = "home"
        h.model.openSelected()
        #expect(h.launched.value == [RemoteTarget(alias: "mini", path: "/home")])
        h.model.selected = nil
        h.model.openSelected()
        #expect(h.launched.value.last == RemoteTarget(alias: "mini", path: "/"))
    }

    @Test func freeTextHostIsValidatedLikeAnAlias() async throws {
        let h = try harness()
        h.model.freeText = "-oProxyCommand=evil"
        h.model.connectToFreeText()
        #expect(h.model.phase == .choosing)
        #expect(h.fake.connected.isEmpty)
        h.window.tick()
        _ = try h.window.element(identifier: "connect-input-error")
        h.model.freeText = "a b"
        h.model.connectToFreeText()
        #expect(h.fake.connected.isEmpty)
        h.model.freeText = "  me@box.tailnet.ts.net "
        h.model.connectToFreeText()
        await h.model.settle()
        #expect(h.fake.connected == ["me@box.tailnet.ts.net"])
        #expect(h.model.phase == .browsing)
    }

    @Test func connectWindowShowsHostKeyFingerprint() async throws {
        let h = try harness()
        h.fake.failure = ConnectFailure.hostKey(fingerprint: "SHA256:abc123")
        await h.model.connect(alias: "mini")
        h.window.tick(); h.window.tick()
        #expect(try text(h.window, "connect-fingerprint") == "SHA256:abc123")
        #expect(try text(h.window, "connect-error").contains("SHA256:abc123"))
        try h.window.click(h.window.element(identifier: "connect-open-terminal"))
        #expect(h.terminals.value == ["mini"])
        try h.window.click(h.window.element(identifier: "connect-back"))
        h.window.tick()
        #expect(h.model.phase == .choosing)
    }

    @Test func everyFailureHasASentenceAndOnlyHostKeyHasTheTerminalButton() async throws {
        let failures: [ConnectFailure] = [.auth, .hostKey(fingerprint: "SHA256:x"), .unreachable("timed out"), .notInstalled,
                                          .unsupported("Linux x86_64"), .noServerProgram("Linux aarch64"), .versionMismatch("v1 vs v2"), .other("boom")]
        for failure in failures {
            let h = try harness()
            h.fake.failure = failure
            await h.model.connect(alias: "mini")
            h.window.tick(); h.window.tick()
            let sentence = try text(h.window, "connect-error")
            let sentences = failure.message(alias: "mini").split { ".!?".contains($0) }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            #expect(!sentence.isEmpty && sentences.count <= 2, "\(failure): \(sentences.count) sentences")
            #expect(sentence.contains("mini") || sentence.contains("server"), "\(failure)")
            let hasButton = (try? h.window.element(identifier: "connect-open-terminal")) != nil
            #expect(hasButton == { if case .hostKey = failure { true } else { false } }(), "\(failure)")
        }
        #expect(ConnectFailure.auth.message(alias: "m").contains("README"))
        #expect(ConnectFailure.unsupported("Linux x86_64").message(alias: "m") == "This server isn't supported yet (Linux x86_64).")
        #expect(ConnectFailure.noServerProgram("Linux x86_64").message(alias: "m")
                == "This copy of Alloy has no server program for Linux x86_64. Install the full Alloy download, then try again.")
        #expect(ConnectFailure(SSHError.noServerProgram("macOS arm64")) == .noServerProgram("macOS arm64"))
    }

    @Test func aStaleAnswerAfterBackIsIgnored() async throws {
        let h = try harness()
        var release: CheckedContinuation<Void, Never>?
        h.fake.gate = { await withCheckedContinuation { release = $0 } }
        let first = Task { await h.model.connect(alias: "mini") }
        for _ in 0..<200 where release == nil { await Task.yield() }
        #expect(h.model.phase == .connecting("mini"))
        h.model.back()
        release?.resume()
        await first.value
        #expect(h.model.phase == .choosing)
    }

    @Test func staleListingNeverOverwritesNewer() async throws {
        let h = try harness()
        await h.model.connect(alias: "mini")
        h.fake.tree["/home/me/Docs"] = [FakeRemoteBrowsing.dir("newer")]
        // The first list is held until the second has answered.
        var release: CheckedContinuation<Void, Never>?
        h.fake.listGate = { path in if path == "/home/me/src" { await withCheckedContinuation { release = $0 } } }
        h.model.enter("src")
        for _ in 0..<200 where release == nil { await Task.yield() }
        h.model.enter("Docs")
        await h.model.settle()
        #expect(h.model.path == "/home/me/Docs" && h.model.folders == ["newer"] && !h.model.isListing)
        release?.resume()
        for _ in 0..<50 { await Task.yield() }
        #expect(h.model.path == "/home/me/Docs" && h.model.folders == ["newer"] && h.model.listError == nil)
        // A stale failure does not show either.
        h.fake.tree["/home/me/src"] = nil
        release = nil
        h.model.enter("src")
        for _ in 0..<200 where release == nil { await Task.yield() }
        h.model.up()
        await h.model.settle()
        release?.resume()
        for _ in 0..<50 { await Task.yield() }
        #expect(h.model.listError == nil && !h.model.isListing)
    }

    @Test func aListingErrorKeepsTheShownFolder() async throws {
        let h = try harness()
        await h.model.connect(alias: "mini")
        h.fake.tree["/home/me/src"] = nil
        await h.model.load("/home/me/src")
        #expect(h.model.path == "/home/me")
        #expect(h.model.listError != nil)
        h.window.tick()
        _ = try h.window.element(identifier: "connect-list-error")
    }

    @Test func connectCommandWorksWithoutWorkspace() async throws {
        let model = LauncherModel()
        let window = try TestWindow(size: Size(width: Pixels(900), height: Pixels(600))) { launcherRoot(model: model, center: testCenter(for: model)) }
        window.tick(); window.tick()
        window.installAlloyMenu(model: model)
        let file = try #require(window.testApp.menuBar.first { $0.title == "File" })
        let item = try #require(file.items.first { $0.title == "Connect to Server\u{2026}" })
        #expect(item.shortcut == PlatformKeyEquivalent(key: "k", modifiers: [.command, .control]))
        #expect(item.isEnabled)
        try window.testApp.performMenuBarItem(accessibilityIdentifier: "file-connect")
        let opened = try #require(window.connectRig.windows.items.last)
        opened.tick(); opened.tick()
        _ = try opened.element(identifier: "connect-free-text")
        #expect(window.connectRig.controller.isOpen)
        // Asking again fronts the same window.
        try window.testApp.performMenuBarItem(accessibilityIdentifier: "file-connect")
        #expect(window.connectRig.windows.items.count == 1)
    }

    @Test func chooserListsRecentsWithServersMarked() throws {
        let model = LauncherModel()
        model.recents = [RecentProject(local: "/work/app"), RecentProject(remote: RemoteTarget(alias: "mini", path: "/srv/api"))]
        model.notice = "Remote projects aren't wired up in this build yet."
        var opened: [RecentProject] = []
        model.openRecent = { opened.append($0) }
        let window = try TestWindow(size: Size(width: Pixels(900), height: Pixels(600))) { launcherRoot(model: model, center: testCenter(for: model)) }
        window.tick(); window.tick()
        #expect(try text(window, "chooser-notice") == "Remote projects aren't wired up in this build yet.")
        try window.click(window.element(identifier: "recent-row-1"))
        #expect(opened.map(\.remote) == [RemoteTarget(alias: "mini", path: "/srv/api")])
        #expect(ChooseProjectView.detail(of: model.recents[1]) == "mini:/srv/api")
        #expect(ChooseProjectView.title(of: model.recents[1]) == "api")
        #expect(ChooseProjectView.title(of: model.recents[0]) == "app")
    }

    @Test func recentsAreRecordedWithoutExtraWrites() throws {
        let dir = TempFiles.directory("connect-recents")
        defer { TempFiles.remove(dir) }
        let host = try TestWindow(size: Size(width: Pixels(200), height: Pixels(200))) { VStack(spacing: 0) { Spacer() } }
        let controller = ThemeController(appSupport: dir, settings: AlloySettings(recentProjects: [RecentProject(local: "/old")]),
                                         host: host.window, watcher: nil)
        // A local open adds its recent to the settings the caller already saves: nothing is written here.
        let s = controller.settingsForNewWorkspace(lastProjectPath: "/new")
        #expect(s.recentProjects.map(\.local) == ["/new", "/old"])
        #expect(AlloySettings.load(appSupport: dir).recentProjects.isEmpty)
        // A server open (Open pressed) is one save.
        try controller.recordRecent(RecentProject(remote: RemoteTarget(alias: "mini", path: "/srv")))
        #expect(AlloySettings.load(appSupport: dir).recentProjects.map(\.remote) == [RemoteTarget(alias: "mini", path: "/srv"), nil])
    }

    /// The client id lives in its own per-Mac file, never in settings.json: an id an older Alloy kept in the settings moves
    /// there once, and a new one is made there when there is none.
    @Test func remoteClientIDLivesInItsOwnFileAndMigratesOnce() throws {
        let dir = TempFiles.directory("client-id")
        defer { TempFiles.remove(dir) }
        let host = try TestWindow(size: Size(width: Pixels(200), height: Pixels(200))) { VStack(spacing: 0) { Spacer() } }
        let legacy = UUID()
        try AlloySettings(remoteClientID: legacy).save(appSupport: dir)
        let first = ThemeController(appSupport: dir, settings: AlloySettings.load(appSupport: dir), host: host.window, watcher: nil)
        #expect(first.remoteClientID() == legacy)
        #expect(first.remoteClientID() == legacy)
        let file = RemoteClientIDFile.url(appSupport: dir)
        #expect(RemoteClientIDFile.read(file) == legacy)
        #expect(AlloySettings.load(appSupport: dir).remoteClientID == nil, "the id left settings.json")
        #expect(file.path == dir.appendingPathComponent("Alloy/remote-client-id").path, "beside settings.json")
        #expect(!(try String(contentsOf: dir.appendingPathComponent("Alloy/settings.json"), encoding: .utf8)).contains(legacy.uuidString))
        // A later run reads the file. A settings.json synced from another Mac (carrying that Mac's id) does not change it.
        let other = UUID()
        let second = ThemeController(appSupport: dir, settings: AlloySettings(remoteClientID: other), host: host.window, watcher: nil)
        #expect(second.remoteClientID() == legacy)

        // No id anywhere: a new one, written to the file and kept.
        let fresh = TempFiles.directory("client-id-new")
        defer { TempFiles.remove(fresh) }
        let made = ThemeController(appSupport: fresh, settings: AlloySettings(), host: host.window, watcher: nil).remoteClientID()
        #expect(RemoteClientIDFile.read(RemoteClientIDFile.url(appSupport: fresh)) == made)
        #expect(ThemeController(appSupport: fresh, settings: AlloySettings(), host: host.window, watcher: nil).remoteClientID() == made)
        #expect(AlloySettings.load(appSupport: fresh).remoteClientID == nil)
    }

    /// Two Alloys making the first id at once end up with the same one; a file holding no id is replaced.
    @Test func remoteClientIDFileIsMadeOnceUnderARace() throws {
        let dir = TempFiles.directory("client-id-race")
        defer { TempFiles.remove(dir) }
        let file = RemoteClientIDFile.url(appSupport: dir)
        let ids = IDList()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in ids.add(RemoteClientIDFile.load(at: file, migrating: nil)) }
        #expect(ids.all.count == 8 && Set(ids.all).count == 1)
        #expect(RemoteClientIDFile.read(file) == ids.all.first)
        #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) == ["remote-client-id"],
                "no temp file left")
        try Data("junk".utf8).write(to: file)
        let replaced = RemoteClientIDFile.load(at: file, migrating: nil)
        #expect(RemoteClientIDFile.read(file) == replaced)
    }
}

/// Ids collected from several threads.
private final class IDList: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [UUID] = []
    var all: [UUID] { lock.withLock { ids } }
    func add(_ id: UUID) { lock.withLock { ids.append(id) } }
}
