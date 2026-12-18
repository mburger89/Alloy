import AlloyCore
import AlloyTerminal
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

@MainActor
@Suite struct MultiRepoSwitchTests {
    private func pump(_ window: TestWindow, _ n: Int = 10) async {
        for _ in 0..<n { try? await Task.sleep(nanoseconds: 10_000_000); window.tick() }
    }

    /// Waits for `condition`, bounded: a regression fails the `#expect` after it instead of hanging the suite.
    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200_000 where !condition() { await Task.yield() }
    }

    @Test func switchingKeepsTerminalsEditorTabsAndScroll() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        let text = (0..<400).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try text.write(to: multi.rigs[0].root.appendingPathComponent("big.swift"), atomically: true, encoding: .utf8)
        let window = try multi.window()
        await multi.model.show(a)
        await pump(window, 3)
        a.workspace.setMode(.code)
        let group = a.workspace.codeLayout.focusedGroupID
        await a.workspace.open("big.swift", in: .group(group))
        await pump(window)

        // A terminal in A, with output.
        a.workspace.toggleTerminal()
        let spawner = try #require(multi.terminals.spawner(for: a.workspace))
        for _ in 0..<40 where spawner.spawned.isEmpty { await pump(window, 1) }
        #expect(spawner.spawned.count == 1)
        spawner.spawned[0].feed(Array("hello-a\r\n".utf8))
        await pump(window)

        // The editor scrolled to line 120.
        let doc = try #require(a.workspace.document("big.swift"))
        try await window.runUntil { (try? window.element(identifier: "code-view-\(group.uuidString)")) != nil }
        let view = try #require(a.panel.view(for: doc, in: .group(group)))
        view.scroll.position = CodeScrollPosition(row: 120, x: 0)
        await pump(window)
        let tabs = a.workspace.tabs
        let pane = try #require(a.workspace.terminalLayout.active?.focusedPane)

        await multi.model.show(b)
        await pump(window)
        #expect(multi.model.current === b)
        #expect(multi.model.workspace === b.workspace)
        await multi.model.show(a)
        await pump(window)

        #expect(multi.terminals.spawnCount(for: a.workspace) == 1)
        let source = try #require(a.terminal.snapshotSource(of: pane))
        let screen = TerminalScreen(source: source, viewportRows: { 24 })
        await screen.selectAll()
        let transcript = await screen.selectedText()
        #expect(transcript?.contains("hello-a") == true, "\(String(describing: transcript))")
        #expect(a.workspace.tabs == tabs)
        #expect(a.panel.view(for: doc, in: .group(group)) === view)
        #expect(view.scroll.position.row == 120, "the editor's first visible line stayed at 120, saw \(view.scroll.position.row)")
        #expect(a.workspace.mode == .code)
        #expect(b.workspace.mode == .chat)
        #expect(multi.terminals.spawnCount(for: b.workspace) == 0)
    }

    @Test func dormantRepoStartsNothingUntilShown() async throws {
        let seed = Rig()
        _ = await seed.workspace.newSession(name: "One")
        _ = await seed.workspace.newSession(name: "Two")
        await seed.workspace.stopAll()
        let multi = MultiRepo(1)
        let dormant = seed.freshWorkspace()
        let b = multi.model.add(dormant)
        let a = multi.repos[0]
        await multi.model.show(a)
        await settle { dormant.isSessionListLoaded }
        #expect(dormant.isSessionListLoaded)

        #expect(multi.started == [a.workspace.projectRoot.path])
        #expect(dormant.serverURL == nil)
        #expect(!b.isLive)
        #expect(multi.terminals.spawner(for: dormant) == nil)
        #expect(multi.terminals.spawnCount(for: dormant) == 0)
        #expect(dormant.sessions.map(\.name).sorted() == ["One", "Two"])
        #expect(dormant.sessions.allSatisfy { $0.status == .dormant })

        await multi.model.show(b)
        #expect(multi.started == [a.workspace.projectRoot.path, dormant.projectRoot.path])
        #expect(b.isLive)
        #expect(dormant.serverURL != nil)
        await dormant.stopAll()
    }

    @Test func addingTheSameFolderTwiceReturnsTheOpenRepo() throws {
        let rig = Rig()
        let model = LauncherModel()
        let first = model.add(rig.workspace)
        let slash = model.add(rig.freshWorkspace(root: URL(fileURLWithPath: rig.root.path + "/")))
        let link = TempFiles.url("alloy-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: rig.root)
        defer { try? FileManager.default.removeItem(at: link) }
        let viaLink = model.add(rig.freshWorkspace(root: link))
        #expect(slash === first)
        #expect(viaLink === first)
        #expect(model.repos.count == 1)
        #expect(model.repo(forRoot: link) === first)
    }

    @Test func repoContainingAFileIsTheDeepestFolder() {
        let outer = Rig(), inner = Rig()
        let model = LauncherModel()
        let o = model.add(outer.workspace), i = model.add(inner.workspace)
        #expect(model.repo(containing: outer.root.appendingPathComponent("x/y.swift")) === o)
        #expect(model.repo(containing: inner.root.appendingPathComponent("z.swift")) === i)
        #expect(model.repo(containing: URL(fileURLWithPath: "/home/me/elsewhere/q.swift")) == nil)
    }

    @Test func observersSeeEveryCurrentChange() async {
        let multi = MultiRepo(2)
        var seen: [UUID] = []
        multi.model.addCurrentObserver { seen.append($0!.id) }
        var secondSaw: [UUID] = []
        multi.model.addCurrentObserver { secondSaw.append($0!.id) }
        let (a, b) = (multi.repos[0], multi.repos[1])
        await multi.model.show(a)
        await multi.model.show(b)
        await multi.model.show(a)
        #expect(seen == [a.id, b.id, a.id])
        #expect(secondSaw == seen)
    }

    @Test func showSetsCurrentBeforeItStartsAnything() async {
        let multi = MultiRepo(1)
        var currentWhenStarted: OpenRepo?
        var changes = 0
        let model = multi.model
        let inner = model.startServices
        model.startServices = { inner?($0); currentWhenStarted = model.current }
        model.onRepoSetChanged = { changes += 1 }
        await model.show(multi.repos[0])
        #expect(currentWhenStarted === multi.repos[0])
        #expect(changes == 1)
        await model.show(multi.repos[0])
        #expect(multi.started.count == 1)
        #expect(changes == 2)
    }

    @Test func adoptReplacesTheRepoSetWithOneLiveRepo() {
        let rig = Rig(), other = Rig()
        let model = LauncherModel(workspace: rig.workspace)
        var seen = 0
        model.addCurrentObserver { _ in seen += 1 }
        model.adopt(other.workspace)
        #expect(model.repos.count == 1)
        #expect(model.current?.workspace === other.workspace)
        #expect(model.current?.isLive == true)
        #expect(seen == 1)
    }

    @Test func aRepoListedDormantThenShownRestoresLikeAPlainRestore() async throws {
        let seed = Rig()
        let a = await seed.workspace.newSession(name: "Alpha")
        let b = await seed.workspace.newSession(name: "Beta")
        for i in 0..<2 {
            await seed.transports[i].emit(.result(TurnResult(subtype: "success", isError: false, costUSD: 0, inputTokens: 0,
                                                             outputTokens: 0, sessionID: "s\(i)", terminalReason: nil)))
        }
        await settle { a.hasConversation && b.hasConversation }
        #expect(a.hasConversation && b.hasConversation)
        seed.workspace.selectedSessionID = a.id
        await seed.workspace.stopAll()

        let plain = seed.freshWorkspace()
        await plain.restore()
        let plainSelected = plain.selectedSessionID
        if let id = plainSelected { await plain.loadHistory(id) }
        let plainBlocks = plain.sessions.first { $0.id == plainSelected }?.transcript.blocks.count
        await plain.stopAll()

        let model = LauncherModel()
        let listed = seed.freshWorkspace()
        let repo = model.add(listed)
        await settle { listed.isSessionListLoaded }
        #expect(listed.isSessionListLoaded)
        await model.show(repo)
        let listedSelected = listed.selectedSessionID
        if let id = listedSelected { await listed.loadHistory(id) }
        let listedBlocks = listed.sessions.first { $0.id == listedSelected }?.transcript.blocks.count
        await listed.stopAll()

        #expect(plainSelected != nil)
        #expect(listedSelected == plainSelected)
        #expect(listedBlocks == plainBlocks)
        #expect(listed.sessions.map(\.id) == plain.sessions.map(\.id))
    }

    // MARK: Background rows (final review I1, I3)

    /// A rig whose store holds `names` as recorded sessions; the second one, when named, has a conversation.
    private func seededRig(_ names: [String], talked: Int? = nil) async -> Rig {
        let seed = Rig()
        var made: [Session] = []
        for name in names { made.append(await seed.workspace.newSession(name: name)) }
        if let talked {
            await seed.transports[talked].emit(.result(TurnResult(subtype: "success", isError: false, costUSD: 0, inputTokens: 0,
                                                                  outputTokens: 0, sessionID: "s\(talked)", terminalReason: nil)))
            await settle { made[talked].hasConversation }
            #expect(made[talked].hasConversation)
        }
        await seed.workspace.stopAll()
        return seed
    }

    @Test func deleteOnABackgroundRowShowsTheRepoAndItsPrompt() async throws {
        let seed = await seededRig(["One"])
        let multi = MultiRepo(1)
        let b = multi.model.add(seed.freshWorkspace())
        await multi.model.show(multi.repos[0])
        await settle { b.workspace.isSessionListLoaded }
        let id = try #require(b.workspace.sessions.first?.id)
        #expect(multi.model.current !== b && !b.isLive)

        await multi.model.perform(.delete, onSession: id, in: b)

        #expect(multi.model.current === b)
        #expect(b.isLive)
        #expect(multi.model.workspace?.sessionPrompt?.kind == .delete, "the alert in the window reads the shown repo's prompt")
        b.workspace.sessionPrompt?.answer(false)
        for repo in multi.model.repos where repo.isLive { await repo.workspace.stopAll() }
    }

    @Test func closeOnABackgroundRowAsksInTheShownRepo() async throws {
        let seed = await seededRig(["One"])
        let multi = MultiRepo(1)
        let b = multi.model.add(seed.freshWorkspace())
        await multi.model.show(multi.repos[0])
        await settle { b.workspace.isSessionListLoaded }
        let id = try #require(b.workspace.sessions.first?.id)
        await multi.model.perform(.close, onSession: id, in: b)
        #expect(multi.model.current === b)
        // A dormant session is not busy: it closed at once, in the repo that is now shown.
        await settle { b.workspace.sessions.isEmpty }
        #expect(b.workspace.sessions.isEmpty)
        for repo in multi.model.repos where repo.isLive { await repo.workspace.stopAll() }
    }

    @Test func forkOnADormantRepoRowBringsTheRepoUpBeforeTheForkLaunches() async throws {
        let seed = await seededRig(["Talked"], talked: 0)
        let multi = MultiRepo(1)
        let b = multi.model.add(seed.freshWorkspace())
        await multi.model.show(multi.repos[0])
        await settle { b.workspace.isSessionListLoaded }
        let id = try #require(b.workspace.sessions.first?.id)
        var liveAtStart: Bool?
        var sessionsAtStart = -1
        let inner = multi.model.startServices
        multi.model.startServices = { inner?($0); if $0 === b.workspace { liveAtStart = b.isLive; sessionsAtStart = $0.sessions.count } }
        #expect(!b.isLive)

        await multi.model.perform(.fork, onSession: id, in: b)

        #expect(liveAtStart == true && sessionsAtStart == 1, "services started first, with no fork yet")
        #expect(b.isLive && multi.model.current === b)
        #expect(b.workspace.sessions.count == 2, "the fork was made in the shown, live repo")
        for repo in multi.model.repos where repo.isLive { await repo.workspace.stopAll() }
    }

    @Test func clickingASessionInANeverShownRepoShowsItAndLoadsThatHistory() async throws {
        let seed = await seededRig(["First", "Second"], talked: 1)
        let multi = MultiRepo(1)
        let b = multi.model.add(seed.freshWorkspace())
        await multi.model.show(multi.repos[0])
        await settle { b.workspace.isSessionListLoaded }
        let second = try #require(b.workspace.sessions.first { $0.name == "Second" }?.id)
        #expect(b.workspace.isHistoryPending(second), "a dormant repo has read no transcript")
        #expect(b.workspace.selectedSessionID == nil)

        await multi.model.select(session: second, in: b)

        #expect(multi.model.current === b && b.isLive)
        #expect(b.workspace.selectedSessionID == second)
        await b.workspace.loadHistory(second)
        #expect(!b.workspace.isHistoryPending(second), "its history was loaded")
        for repo in multi.model.repos where repo.isLive { await repo.workspace.stopAll() }
    }
}
