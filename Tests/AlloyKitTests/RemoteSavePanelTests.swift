@testable import AlloyCore
@testable import AlloyKit
@testable import AlloyRemote
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Save As… and the first save of an Untitled tab in a remote window pick the target on the server (never this Mac's save
/// panel), ask before replacing a file there, and never overwrite one that changed after the user chose it. Over the fake
/// ssh to a real daemon (`RemoteWindowRig`).
@MainActor
@Suite(.serialized) struct RemoteSavePanelTests {
    /// A rig whose window never reaches this Mac's save panel: `chooseSaveURL` records an issue if it is asked.
    func openRig() async throws -> RemoteWindowRig {
        let rig = try RemoteWindowRig()
        try FileManager.default.createDirectory(at: rig.project.file("src"), withIntermediateDirectories: true)
        try "let b = 1\n".write(to: rig.project.file("src/b.swift"), atomically: true, encoding: .utf8)
        try "old\n".write(to: rig.project.file("src/taken.swift"), atomically: true, encoding: .utf8)
        try await rig.open()
        rig.center.chooseSaveURL = { _, _ in
            Issue.record("a remote window used this Mac's save panel")
            return nil
        }
        return rig
    }

    /// The picker the command asks for, driven by `answer` (which gets the model once its first listing is in).
    func pick(_ rig: RemoteWindowRig, _ answer: @escaping @MainActor (RemoteSavePanelModel) async -> Void) -> Requests {
        let requests = Requests()
        rig.center.chooseRemoteSaveTarget = { request in
            requests.all.append(request)
            return await withCheckedContinuation { continuation in
                let model = RemoteSavePanelModel(request) { continuation.resume(returning: $0) }
                Task { @MainActor in
                    model.start()
                    await model.settle()
                    await answer(model)
                }
            }
        }
        return requests
    }

    final class Requests { var all: [RemoteSaveRequest] = [] }

    @Test func saveAsPicksOnTheServerAndAsksBeforeReplacing() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let ws = try #require(rig.workspace)
        await ws.open("src/b.swift")
        _ = try #require(ws.document("src/b.swift")).buffer.replace(0..<0, with: "// copy\n")
        var question: String?
        let requests = pick(rig) { model in
            // It starts in the file's folder on the server and lists what is there.
            #expect(model.path == rig.project.url.appendingPathComponent("src").path)
            #expect(model.files == ["b.swift", "taken.swift"])
            model.pick("taken.swift")
            await model.save()
            question = model.replaceQuestion
            model.answerReplace(true)
        }
        #expect(rig.center.registry.run(id: "file.saveAs"))
        await rig.until("saved as") { ws.activeTab(in: ws.defaultPane) == "src/taken.swift" }
        #expect(question == "\u{201C}taken.swift\u{201D} already exists on \(rig.alias). Replace it?")
        #expect(requests.all.first?.name == "b.swift" && requests.all.first?.alias == rig.alias)
        #expect(RemoteE2EFixtures.read(rig.project.file("src/taken.swift")) == "// copy\nlet b = 1\n")
        await rig.close()
    }

    @Test func cancellingTheReplaceQuestionWritesNothing() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let ws = try #require(rig.workspace)
        await ws.open("src/b.swift")
        var finished = false
        _ = pick(rig) { model in
            model.name = "taken.swift"
            await model.save()
            #expect(model.replaceQuestion != nil)
            model.answerReplace(false)
            #expect(model.replaceQuestion == nil, "back to the picker")
            model.cancel()
            finished = true
        }
        #expect(rig.center.registry.run(id: "file.saveAs"))
        await rig.until("cancelled") { finished }
        try await Task.sleep(for: .milliseconds(100))
        #expect(RemoteE2EFixtures.read(rig.project.file("src/taken.swift")) == "old\n")
        #expect(ws.activeTab(in: ws.defaultPane) == "src/b.swift")
        await rig.close()
    }

    /// The file the user agreed to replace changes on the server before the write: nothing is written over it.
    @Test func aTargetThatChangedAfterTheChoiceIsNotOverwritten() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let ws = try #require(rig.workspace)
        await ws.open("src/b.swift")
        let target = URL.hostPath(rig.project.file("src/taken.swift").path)
        let stamp = try #require(await ws.host.fs.stamp(target))
        try "changed on the server\n".write(to: rig.project.file("src/taken.swift"), atomically: true, encoding: .utf8)
        await #expect(throws: RemoteTargetChanged(name: "taken.swift", host: rig.alias, created: false)) {
            try await ws.saveAs("src/b.swift", to: target, replacing: stamp)
        }
        #expect(RemoteE2EFixtures.read(rig.project.file("src/taken.swift")) == "changed on the server\n")
        // A new name that a file took meanwhile: not written either.
        let fresh = URL.hostPath(rig.project.file("src/fresh.swift").path)
        try "appeared\n".write(to: rig.project.file("src/fresh.swift"), atomically: true, encoding: .utf8)
        await #expect(throws: RemoteTargetChanged(name: "fresh.swift", host: rig.alias, created: true)) {
            try await ws.saveAs("src/b.swift", to: fresh, replacing: nil)
        }
        #expect(RemoteE2EFixtures.read(rig.project.file("src/fresh.swift")) == "appeared\n")
        await rig.close()
    }

    @Test func untitledFirstSaveIsChosenOnTheServer() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let ws = try #require(rig.workspace)
        let key = ws.newUntitled(in: ws.defaultPane)
        _ = try #require(ws.document(key)).buffer.replace(0..<0, with: "new text\n")
        let requests = pick(rig) { model in
            #expect(model.path == rig.project.url.path, "starts at the project root")
            #expect(!model.canGoUp, "never above the project root")
            model.up()
            #expect(model.path == rig.project.url.path)
            model.name = "a/b"
            await model.save()
            #expect(model.error != nil)
            model.name = "src"
            await model.save()
            #expect(model.error == "\u{201C}src\u{201D} is a folder on \(rig.alias).")
            model.enter("src")
            await model.settle()
            #expect(model.canGoUp)
            model.name = "new.swift"
            await model.save()
        }
        #expect(rig.center.registry.run(id: "file.save"))
        await rig.until("saved") { ws.activeTab(in: ws.defaultPane) == "src/new.swift" }
        #expect(requests.all.first?.name == "Untitled")
        #expect(RemoteE2EFixtures.read(rig.project.file("src/new.swift")) == "new text\n")
        #expect(!ws.isUntitled(ws.activeTab(in: ws.defaultPane) ?? ""))
        await rig.close()
    }

    /// The picker's window: the list, the name field, Save, and the Replace question for a file that is there.
    @Test func thePickerWindowAsksBeforeReplacing() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let ws = try #require(rig.workspace)
        var chosen: RemoteSaveTarget??
        let request = RemoteSaveRequest(fs: ws.host.fs, alias: rig.alias, root: rig.root, folder: rig.root, name: "Untitled")
        let model = RemoteSavePanelModel(request) { chosen = .some($0) }
        let window = try TestWindow(size: RemoteSavePanelController.windowSize) {
            remoteSavePanelElement(RemoteSavePanelRoot(model: model, themes: nil, gone: { model.gone() }))
        }
        model.start()
        await model.settle()
        window.tick(); window.tick()
        #expect((try? window.element(identifier: "remote-save-dir-src")) != nil)
        #expect((try? window.element(identifier: "remote-save-file-a.swift")) != nil)
        #expect(!model.canGoUp)
        model.name = "a.swift"
        try window.click(window.element(identifier: "remote-save-save"))
        await rig.until("asked") { model.replaceQuestion != nil }
        for _ in 0..<3 { window.tick(); await Task.yield() }
        let alert = try #require(window.platformWindow.presentedAlerts.last, "no alert is showing")
        #expect(alert.title == "\u{201C}a.swift\u{201D} already exists on \(rig.alias). Replace it?")
        #expect(alert.buttons.map(\.title) == ["Replace", "Cancel"])
        try window.respondToAlert(button: "Replace")
        await rig.until("chosen") { chosen != nil }
        #expect(chosen??.url.path == rig.project.file("a.swift").path)
        #expect(chosen??.replacing == (await ws.host.fs.stamp(URL.hostPath(rig.project.file("a.swift").path))))
        await rig.close()
    }

    /// A first save into a project folder that links outside the project on the server: refused before anything is
    /// written, the tab stays Untitled, and no Alloy is started on this Mac for the server's path.
    @Test func untitledFirstSaveOutsideTheProjectIsRefused() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let ws = try #require(rig.workspace)
        let elsewhere = TempDir("u2-elsewhere", resolveSymlinks: true)
        try FileManager.default.createSymbolicLink(at: rig.project.file("out"), withDestinationURL: elsewhere.url)
        rig.center.openOutsideProject = { url in Issue.record("a remote window opened \(url.path) on this Mac") }
        let key = ws.newUntitled(in: ws.defaultPane)
        _ = try #require(ws.document(key)).buffer.replace(0..<0, with: "escaped\n")
        var asked = false
        rig.center.chooseRemoteSaveTarget = { _ in
            asked = true
            return RemoteSaveTarget(url: rig.root.appendingHostPath("out/new.swift"), replacing: nil)
        }
        #expect(rig.center.registry.run(id: "file.save"))
        await rig.until("refused") { asked && ws.errors.contains { $0.contains("outside the project on \(rig.alias)") } }
        #expect(!FileManager.default.fileExists(atPath: elsewhere.file("new.swift").path), "nothing written outside")
        #expect(ws.isUntitled(key) && ws.document(key)?.buffer.snapshot().text == "escaped\n")
        await rig.close()
    }

    /// The picker is a window of its own: closing the project window must close it and choose nothing, so nothing is written.
    @Test func closingTheProjectWindowClosesThePickerAndWritesNothing() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let ws = try #require(rig.workspace)
        let picker = try TestApp()
        let controller = RemoteSavePanelController { title, size, minSize, root in
            try picker.app.openWindow(title: title, size: size, minSize: minSize, windowStyle: .hiddenTitleBar) { remoteSavePanelElement(root) }
        }
        rig.launcher.remotePickers = [controller]
        await ws.open("src/b.swift")
        var asked = false
        rig.center.chooseRemoteSaveTarget = { request in
            asked = true
            return await controller.choose(request, themes: nil)
        }
        #expect(rig.center.registry.run(id: "file.saveAs"))
        await rig.until("picker shown") { asked && controller.isShowing }
        // Closing the project window (File > Close Window, or quit) begins the shutdown.
        var replies: [Bool] = []
        _ = rig.launcher.shutdownRequested { replies.append($0) }
        await rig.until("picker closed with its project window") { !controller.isShowing }
        await rig.until("closed") { replies == [true] }
        try await Task.sleep(for: .milliseconds(100))
        #expect(ws.activeTab(in: ws.defaultPane) == "src/b.swift", "the save chose nothing")
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.project.file("src").path).sorted() == ["b.swift", "taken.swift"])
        await rig.close()
    }

    /// File > Open… in a remote window browses the server (the picker in open mode), never this Mac's panel; a file inside
    /// the project opens in the window's own tab.
    @Test func openBrowsesTheServerAndOpensInTheWindow() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let ws = try #require(rig.workspace)
        rig.center.chooseFiles = { _ in
            Issue.record("a remote window used this Mac's open panel")
            return []
        }
        rig.center.openOutsideProject = { url in Issue.record("a remote window opened \(url.path) on this Mac") }
        var request: RemoteSaveRequest?
        rig.center.chooseRemoteOpenURL = { asked in
            request = asked
            return await withCheckedContinuation { continuation in
                let model = RemoteSavePanelModel(asked) { continuation.resume(returning: $0?.url) }
                Task { @MainActor in
                    model.start()
                    await model.settle()
                    #expect(model.folders == ["src"] && model.files.contains("a.swift"))
                    model.enter("src")
                    await model.settle()
                    model.pick("b.swift")
                    await model.open()
                }
            }
        }
        #expect(rig.center.registry.run(id: "file.open"))
        await rig.until("opened") { ws.activeTab(in: ws.defaultPane) == "src/b.swift" }
        #expect(request?.mode == .open && request?.alias == rig.alias && request?.root.path == rig.project.url.path)
        await rig.close()
    }

    /// A picked file outside the project is refused in the window: no Alloy starts on this Mac for a server path.
    @Test func openOutsideTheProjectIsRefusedInTheWindow() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let ws = try #require(rig.workspace)
        rig.center.chooseFiles = { _ in
            Issue.record("a remote window used this Mac's open panel")
            return []
        }
        rig.center.openOutsideProject = { url in Issue.record("a remote window opened \(url.path) on this Mac") }
        rig.center.chooseRemoteOpenURL = { _ in URL.hostPath("/etc/hosts") }
        #expect(rig.center.registry.run(id: "file.open"))
        await rig.until("refused") { ws.errors.contains { $0.contains("outside the project on \(rig.alias)") && $0.contains("nothing was opened") } }
        #expect(ws.tabs.isEmpty || ws.tabs.allSatisfy { !$0.contains("hosts") })
        await rig.close()
    }

    /// The open picker's Open: a file finishes with its path, a folder opens in the list, a missing name says so.
    @Test func theOpenPickerOpensFilesAndEntersFolders() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let ws = try #require(rig.workspace)
        var chosen: RemoteSaveTarget??
        let request = RemoteSaveRequest(fs: ws.host.fs, alias: rig.alias, root: rig.root, folder: rig.root, name: "", mode: .open)
        let model = RemoteSavePanelModel(request) { chosen = .some($0) }
        model.start()
        await model.settle()
        model.name = "nope.swift"
        await model.open()
        #expect(model.error == "\u{201C}nope.swift\u{201D} isn't on \(rig.alias).")
        model.name = "src"
        await model.open()
        await model.settle()
        #expect(model.path == rig.project.file("src").path && model.canGoUp && chosen == nil)
        model.pick("b.swift")
        await model.open()
        #expect(chosen??.url.path == rig.project.file("src/b.swift").path && chosen??.replacing == nil)
        await rig.close()
    }

    /// The open picker closes with its project window too, and chooses nothing.
    @Test func closingTheProjectWindowClosesTheOpenPickerToo() async throws {
        let rig = try await openRig()
        defer { rig.ssh.shutdown() }
        let picker = try TestApp()
        let controller = RemoteSavePanelController { title, size, minSize, root in
            try picker.app.openWindow(title: title, size: size, minSize: minSize, windowStyle: .hiddenTitleBar) { remoteSavePanelElement(root) }
        }
        rig.launcher.remotePickers = [controller]
        var asked = false, result: URL?? = nil
        rig.center.chooseRemoteOpenURL = { request in
            asked = true
            let url = await controller.choose(request, themes: nil)?.url
            result = .some(url)
            return url
        }
        #expect(rig.center.registry.run(id: "file.open"))
        await rig.until("picker shown") { asked && controller.isShowing }
        var replies: [Bool] = []
        _ = rig.launcher.shutdownRequested { replies.append($0) }
        await rig.until("picker closed") { !controller.isShowing }
        await rig.until("closed") { replies == [true] }
        #expect(result == .some(nil), "nothing was chosen")
        await rig.close()
    }
}
