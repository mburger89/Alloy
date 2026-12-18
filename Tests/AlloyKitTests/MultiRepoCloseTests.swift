@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import AlloyTerminal
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Quit, window close, the update check and Close Repo look at every repo in the window, not just the shown one.
@MainActor
@Suite struct MultiRepoCloseTests {
    private func pump(_ window: TestWindow, _ n: Int = 10) async {
        for _ in 0..<n { try? await Task.sleep(nanoseconds: 10_000_000); window.tick() }
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200_000 where !condition() { await Task.yield() }
    }

    /// Shows `repo` (making it live), gives it `count` busy terminal tabs, and returns.
    private func makeBusy(_ multi: MultiRepo, _ repo: OpenRepo, _ count: Int = 1) async throws {
        await multi.model.show(repo)
        _ = repo.terminal
        repo.workspace.toggleTerminal()
        for _ in 1..<count { repo.workspace.newTerminalTab() }
        let spawner = try #require(multi.terminals.spawner(for: repo.workspace))
        #expect(spawner.spawned.count == count)
        for pty in spawner.spawned { pty.foreground = pty.processID + 500 }
    }

    private func stopLive(_ multi: MultiRepo) async {
        for repo in multi.model.repos where repo.isLive { await repo.workspace.stopAll() }
    }

    @Test func quitWarnsAboutABusyTerminalInABackgroundRepo() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        try await makeBusy(multi, b)
        await multi.model.show(a)
        var replies: [Bool] = []
        _ = multi.model.shutdownRequested { replies.append($0) }
        await settle { multi.model.quitPrompt != nil }
        #expect(multi.model.quitPrompt == "1 terminal is running a process. Quit anyway?")
        #expect(multi.model.current === a)
        multi.model.answerQuitPrompt(false)
        #expect(replies == [false])
        await stopLive(multi)
    }

    @Test func quitSumsBusyTerminalsOverLiveRepos() async throws {
        let multi = MultiRepo(2)
        try await makeBusy(multi, multi.repos[0], 2)
        try await makeBusy(multi, multi.repos[1], 1)
        #expect(multi.model.busyTerminalCount == 3)
        _ = multi.model.shutdownRequested { _ in }
        await settle { multi.model.quitPrompt != nil }
        #expect(multi.model.quitPrompt == "3 terminals are running a process. Quit anyway?")
        multi.model.answerQuitPrompt(false)
        await stopLive(multi)
    }

    @Test func quitAsksAboutAnUntitledTabInABackgroundRepoNamingIt() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        let window = try multi.window()
        await multi.model.show(b)
        b.workspace.setMode(.code)
        let key = b.workspace.newUntitled()
        _ = try #require(b.workspace.document(key)).buffer.replace(0..<0, with: "typed")
        await multi.model.show(a)
        var replies: [Bool] = []
        _ = multi.model.shutdownRequested { replies.append($0) }
        await settle { multi.model.untitledPromptOwner != nil }
        #expect(multi.model.untitledPromptOwner === b)
        #expect(multi.model.current === a)
        await pump(window, 3)
        let expected = UntitledPrompt.question(for: "Untitled", repo: b.workspace.displayName)
        #expect(expected == "Save changes to \u{201C}Untitled\u{201D} in \(b.workspace.displayName)?")
        #expect(window.platformWindow.presentedAlerts.last?.title == expected)
        b.workspace.untitledPrompt?.answer(.cancel)
        await settle { !replies.isEmpty }
        #expect(replies == [false])
        #expect(multi.model.current === a)
        #expect(!b.workspace.isShuttingDown && !a.workspace.isShuttingDown)
        #expect(b.workspace.document(key)?.buffer.snapshot().text == "typed")
        await stopLive(multi)
    }

    @Test func untitledQuestionWithoutARepoIsToday() {
        #expect(UntitledPrompt.question(for: "Untitled") == "Save changes to \u{201C}Untitled\u{201D}?")
    }

    @Test func quitLeavesADormantRepoUntouched() async throws {
        let multi = MultiRepo(3)
        let (a, c) = (multi.repos[0], multi.repos[2])
        await multi.model.show(a)
        let ui = c.workspace.localStoreDirectory.appendingPathComponent("ui-state.json")
        let sessions = c.workspace.storeDirectory.appendingPathComponent("sessions.json")
        for url in [ui, sessions] { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        try Data("{\"version\":1}\n".utf8).write(to: ui)
        try Data("[]\n".utf8).write(to: sessions)
        let (uiBefore, sessionsBefore) = (try Data(contentsOf: ui), try Data(contentsOf: sessions))
        var replies: [Bool] = []
        _ = multi.model.shutdownRequested { replies.append($0) }
        await settle { !replies.isEmpty }
        #expect(replies == [true])
        #expect(a.workspace.isShuttingDown)
        #expect(!c.isLive)
        #expect(!c.workspace.isShuttingDown)
        #expect(try Data(contentsOf: ui) == uiBefore)
        #expect(try Data(contentsOf: sessions) == sessionsBefore)
        #expect(multi.terminals.spawner(for: c.workspace) == nil)
    }

    @Test func quitShutsDownEveryLiveRepoBeforeReplying() async throws {
        let multi = MultiRepo(3)
        await multi.model.show(multi.repos[0])
        await multi.model.show(multi.repos[1])
        var completed = 0
        multi.model.onShutdownComplete = { completed += 1 }
        var replies: [Bool] = []
        _ = multi.model.shutdownRequested { replies.append($0) }
        await settle { !replies.isEmpty }
        #expect(replies == [true])
        #expect(completed == 1)
        #expect(multi.repos[0].workspace.isShuttingDown && multi.repos[1].workspace.isShuttingDown)
        #expect(!multi.repos[2].workspace.isShuttingDown)
    }

    @Test func closeRepoWithABusyTerminalAsksFirst() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        try await makeBusy(multi, b)
        await multi.model.show(a)
        multi.model.requestClose(b)
        await settle { multi.model.closeRepoPrompt != nil }
        let name = b.workspace.displayName
        #expect(multi.model.closeRepoPrompt?.title == "Close \u{201C}\(name)\u{201D}?")
        #expect(multi.model.closeRepoPrompt?.message == "1 terminal is running a process. Close anyway?")
        multi.model.answerCloseRepoPrompt(false)
        #expect(multi.model.closeRepoPrompt == nil)
        #expect(multi.model.repos.map(\.id) == [a.id, b.id])
        #expect(!b.workspace.isShuttingDown)

        multi.model.requestClose(b)
        await settle { multi.model.closeRepoPrompt != nil }
        multi.model.answerCloseRepoPrompt(true)
        await settle { multi.model.repos.count == 1 }
        #expect(multi.model.repos.map(\.id) == [a.id])
        #expect(b.workspace.isShuttingDown)
        #expect(multi.model.current === a)
        await stopLive(multi)
    }

    @Test func closeRepoAlertShowsInTheWindow() async throws {
        let multi = MultiRepo(2)
        let window = try multi.window()
        try await makeBusy(multi, multi.repos[1])
        await multi.model.show(multi.repos[0])
        multi.model.requestClose(multi.repos[1])
        await settle { multi.model.closeRepoPrompt != nil }
        await pump(window, 3)
        let alert = try #require(window.platformWindow.presentedAlerts.last)
        #expect(alert.message == "1 terminal is running a process. Close anyway?")
        #expect(alert.buttons.map(\.title) == ["Close", "Cancel"])
        multi.model.answerCloseRepoPrompt(false)
        await stopLive(multi)
    }

    @Test func closingTheCurrentRepoShowsTheOneAbove() async throws {
        let multi = MultiRepo(3)
        let (a, b, c) = (multi.repos[0], multi.repos[1], multi.repos[2])
        await multi.model.show(b)
        var changes = 0
        multi.model.onRepoSetChanged = { changes += 1 }
        multi.model.requestClose(b)
        await settle { multi.model.repos.count == 2 && multi.model.current === a && changes >= 1 }
        #expect(multi.model.repos.map(\.id) == [a.id, c.id])
        #expect(multi.model.current === a)
        #expect(a.isLive)
        #expect(!c.isLive)
        #expect(b.workspace.isShuttingDown)
        #expect(changes >= 1)
        await stopLive(multi)
    }

    @Test func closingTheFirstRepoShowsTheOneBelowAndMakesItLive() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        await multi.model.show(a)
        #expect(!b.isLive)
        multi.model.requestClose(a)
        await settle { multi.model.repos.count == 1 && b.isLive }
        #expect(multi.model.current === b)
        #expect(b.isLive)
        #expect(multi.started.contains(b.workspace.projectRoot.path))
        await stopLive(multi)
    }

    @Test func closingADormantRepoJustRemovesIt() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        await multi.model.show(a)
        multi.model.requestClose(b)
        await settle { multi.model.repos.count == 1 }
        #expect(multi.model.repos.map(\.id) == [a.id])
        #expect(!b.workspace.isShuttingDown)
        #expect(multi.model.current === a)
        await stopLive(multi)
    }

    @Test func closingAnUntitledTabCancelKeepsTheRepo() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        await multi.model.show(b)
        b.workspace.setMode(.code)
        _ = try #require(b.workspace.document(b.workspace.newUntitled())).buffer.replace(0..<0, with: "typed")
        await multi.model.show(a)
        multi.model.requestClose(b)
        await settle { multi.model.untitledPromptOwner != nil }
        b.workspace.untitledPrompt?.answer(.cancel)
        for _ in 0..<2_000 { await Task.yield() }
        #expect(multi.model.repos.count == 2)
        #expect(!b.workspace.isShuttingDown)
        await stopLive(multi)
    }

    @Test func closingTheLastRepoShowsTheWelcomeView() async throws {
        let multi = MultiRepo(1)
        let window = try multi.window()
        await multi.model.show(multi.repos[0])
        await pump(window, 3)
        multi.model.requestClose(multi.repos[0])
        await settle { multi.model.current == nil }
        await pump(window, 3)
        #expect(multi.model.current == nil)
        #expect(multi.model.repos.isEmpty)
        #expect(multi.model.workspace == nil)
        _ = try window.element(identifier: "choose-folder")
    }

    @Test func busySessionCountSumsLiveRepos() async throws {
        let multi = MultiRepo(3)
        let (a, b, c) = (multi.repos[0], multi.repos[1], multi.repos[2])
        await multi.model.show(a)
        await multi.model.show(b)
        let s1 = await a.workspace.newSession(name: "One", purpose: .coding)
        let s2 = await b.workspace.newSession(name: "Two", purpose: .coding)
        let s3 = await b.workspace.newSession(name: "Three", purpose: .coding, select: false)
        s1.status = .working
        s2.status = .awaitingPermission
        s3.status = .dormant
        let s4 = await c.workspace.newSession(name: "Four", purpose: .coding)
        s4.status = .working
        #expect(!c.isLive)
        #expect(multi.model.busySessionCount == 2)
        await stopLive(multi)
        await c.workspace.stopAll()
    }

    // MARK: Close Repo and quit together

    @Test func quitRightAfterCloseRepoStopsTheClosingRepoAndStartsNothingNew() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        await multi.model.show(b)
        _ = await b.workspace.newSession(name: "S", purpose: .coding)
        let transport = multi.rigs[1].transports[0]
        multi.model.requestClose(b)
        var replies: [Bool] = []
        var terminatedAtReply: [Bool] = []
        _ = multi.model.shutdownRequested { replies.append($0) }
        await settle { !replies.isEmpty }
        terminatedAtReply.append(await transport.terminated)
        for _ in 0..<5_000 { await Task.yield() }
        #expect(replies == [true])
        #expect(terminatedAtReply == [true])
        #expect(!a.isLive)
        #expect(multi.started == [b.workspace.projectRoot.path])
        #expect(b.workspace.isShuttingDown)
    }

    @Test func quitDuringAnOpenCloseRepoAlertReplacesIt() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        try await makeBusy(multi, b)
        await multi.model.show(a)
        multi.model.requestClose(b)
        await settle { multi.model.closeRepoPrompt != nil }
        _ = multi.model.shutdownRequested { _ in }
        await settle { multi.model.quitPrompt != nil }
        #expect(multi.model.closeRepoPrompt == nil)
        #expect(multi.model.quitPrompt != nil)
        // A late Close answer changes nothing.
        multi.model.answerCloseRepoPrompt(true)
        for _ in 0..<5_000 { await Task.yield() }
        #expect(multi.model.repos.count == 2)
        multi.model.answerQuitPrompt(false)
        await stopLive(multi)
    }

    @Test func closeRepoIsRefusedWhileAQuitAsks() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        try await makeBusy(multi, b)
        await multi.model.show(a)
        _ = multi.model.shutdownRequested { _ in }
        await settle { multi.model.quitPrompt != nil }
        multi.model.requestClose(a)
        for _ in 0..<5_000 { await Task.yield() }
        #expect(multi.model.closeRepoPrompt == nil)
        #expect(multi.model.repos.count == 2)
        multi.model.answerQuitPrompt(false)
        await stopLive(multi)
    }

    @Test func closingTheLastRepoUnbindsTheCommands() async throws {
        let multi = MultiRepo(1)
        let center = testCenter(for: multi.model)
        await multi.model.show(multi.repos[0])
        #expect(center.workspace === multi.repos[0].workspace)
        multi.model.requestClose(multi.repos[0])
        await settle { multi.model.current == nil }
        for _ in 0..<2_000 { await Task.yield() }
        #expect(center.workspace == nil)
        #expect(center.registry.run(id: "file.new") == false)
        #expect(center.registry.run(id: "app.settings") == false)
    }

    // MARK: Final review fixes

    @Test func showIgnoresARepoThatIsNotInTheWindow() async {
        let multi = MultiRepo(1)
        let foreign = OpenRepo(workspace: Rig().workspace, isLive: false)
        await multi.model.show(multi.repos[0])
        await multi.model.show(foreign)
        #expect(multi.model.current === multi.repos[0])
        #expect(!foreign.isLive)
        await stopLive(multi)
    }

    @Test func aClosingRepoCannotBeShown() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        try await makeBusy(multi, b)
        await multi.model.show(a)
        multi.model.requestClose(b)
        await settle { multi.model.closeRepoPrompt != nil }
        await multi.model.show(b)
        #expect(multi.model.current === a, "the repo being closed is not switched to")
        multi.model.answerCloseRepoPrompt(false)
        await multi.model.show(b)
        #expect(multi.model.current === b, "after Cancel it is an ordinary repo again")
        await stopLive(multi)
    }

    @Test func aSecondCloseRepoWaitsForTheFirstAndThenRuns() async throws {
        let multi = MultiRepo(3)
        let (a, b, c) = (multi.repos[0], multi.repos[1], multi.repos[2])
        try await makeBusy(multi, a)
        await multi.model.show(c)
        multi.model.requestClose(a)
        await settle { multi.model.closeRepoPrompt != nil }
        multi.model.requestClose(b)
        multi.model.requestClose(b)
        #expect(multi.model.repos.count == 3, "nothing closes before the alert is answered")
        multi.model.answerCloseRepoPrompt(true)
        await settle { multi.model.repos.count == 1 }
        #expect(multi.model.repos.map(\.id) == [c.id], "A closed, then the queued B (asked twice, queued once)")
        #expect(multi.model.closeRepoPrompt == nil)
        await stopLive(multi)
    }

    @Test func aQueuedCloseIsDroppedWhenAQuitTakesOver() async throws {
        let multi = MultiRepo(3)
        let (a, b) = (multi.repos[0], multi.repos[1])
        try await makeBusy(multi, a)
        await multi.model.show(multi.repos[2])
        multi.model.requestClose(a)
        await settle { multi.model.closeRepoPrompt != nil }
        multi.model.requestClose(b)
        var replies: [Bool] = []
        _ = multi.model.shutdownRequested { replies.append($0) }
        await settle { multi.model.quitPrompt != nil }
        multi.model.answerQuitPrompt(false)
        for _ in 0..<2_000 { await Task.yield() }
        #expect(multi.model.repos.count == 3, "neither the closing repo nor the queued one went")
        await stopLive(multi)
    }

    @Test func fileOpenInTheWelcomeViewIsTheFolderChooser() async throws {
        let multi = MultiRepo(1)
        let center = testCenter(for: multi.model)
        var asked = 0
        multi.model.chooseFolder = { asked += 1 }
        await multi.model.show(multi.repos[0])
        multi.model.requestClose(multi.repos[0])
        await settle { multi.model.current == nil }
        for _ in 0..<2_000 { await Task.yield() }
        #expect(center.workspace == nil)
        #expect(center.registry.command(id: "file.open")?.isEnabled() == true)
        #expect(center.registry.run(id: "file.open"))
        #expect(asked == 1)
    }

    @Test func aUsedUntitledFolderThatIsNotShownKeepsItsLockAtQuit() async throws {
        let support = TempFiles.url("alloy-scratch-lock", resolveSymlinks: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let root = ScratchFolder.directory(appSupport: support).appendingPathComponent("Untitled-2026-12-05-9", isDirectory: true)
        let scratch = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(), host: LocalHost(),
                                locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in TransportBag().make() })
        scratch.enterScratchMode()
        let model = LauncherModel(workspace: scratch)
        #expect(!model.holdsCreatedScratchFolder)
        scratch.scratchFolderCreated = true
        let rig = Rig()
        let other = model.add(rig.workspace)
        await model.show(other)
        #expect(model.workspace?.scratchFolderCreated != true, "the shown repo is not the Untitled one")
        #expect(model.holdsCreatedScratchFolder)
        for repo in model.repos where repo.isLive { await repo.workspace.stopAll() }
    }
}
