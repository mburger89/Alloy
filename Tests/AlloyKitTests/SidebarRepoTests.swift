@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The Chat sidebar with several repos: a header per repo with its sessions under it.
@MainActor
@Suite struct SidebarRepoTests {
    private func settle(_ window: TestWindow, _ n: Int = 12) async {
        for _ in 0..<n { try? await Task.sleep(nanoseconds: 10_000_000); window.tick() }
    }

    private func until(_ window: TestWindow, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { await settle(window, 1) }
    }

    private func has(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    /// Two repos, a session in each; `a` is shown.
    private func twoRepos() async throws -> (MultiRepo, TestWindow, Session, Session) {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        let window = try multi.window()
        await multi.model.show(b)
        let sb = await b.workspace.newSession(name: "Beta work")
        await multi.model.show(a)
        let sa = await a.workspace.newSession(name: "Alpha work")
        await settle(window)
        return (multi, window, sa, sb)
    }

    private func stop(_ multi: MultiRepo) async { for r in multi.repos where r.isLive { await r.workspace.stopAll() } }

    @Test func oneRepoLooksAsToday() async throws {
        let multi = MultiRepo(1)
        let a = multi.repos[0]
        let window = try multi.window()
        await multi.model.show(a)
        let s = await a.workspace.newSession(name: "Only")
        await settle(window)
        #expect(has(window, "session-row-\(s.id.uuidString)"))
        #expect(!has(window, "repo-header-\(a.id)"))
        #expect(!has(window, "repo-disclosure-\(a.id)"))
        await stop(multi)
    }

    @Test func twoReposShowHeadersWithTheirSessions() async throws {
        let (multi, window, sa, sb) = try await twoRepos()
        let (a, b) = (multi.repos[0], multi.repos[1])
        #expect(has(window, "repo-header-\(a.id)"))
        #expect(has(window, "repo-header-\(b.id)"))
        #expect(has(window, "session-row-\(sa.id.uuidString)"))
        #expect(has(window, "session-row-\(sb.id.uuidString)"))
        // The disclosure folds a repo's sessions.
        try window.click(window.element(identifier: "repo-disclosure-\(b.id)"))
        await settle(window)
        #expect(b.isCollapsed)
        #expect(!has(window, "session-row-\(sb.id.uuidString)"))
        #expect(has(window, "session-row-\(sa.id.uuidString)"))
        #expect(multi.model.current === a)
        try window.click(window.element(identifier: "repo-disclosure-\(b.id)"))
        await settle(window)
        #expect(has(window, "session-row-\(sb.id.uuidString)"))
        await stop(multi)
    }

    @Test func clickingASessionInAnotherRepoSwitchesAndSelectsIt() async throws {
        let (multi, window, sa, sb) = try await twoRepos()
        let b = multi.repos[1]
        #expect(sa.id != sb.id)
        try window.click(window.element(identifier: "session-row-\(sb.id.uuidString)"))
        await until(window) { multi.model.current === b && b.workspace.selectedSessionID == sb.id }
        #expect(multi.model.current === b)
        #expect(b.workspace.selectedSessionID == sb.id)
        await stop(multi)
    }

    @Test func clickingAHeaderSwitchesAndKeepsItsSelection() async throws {
        let (multi, window, _, sb) = try await twoRepos()
        let b = multi.repos[1]
        b.workspace.selectedSessionID = sb.id
        try window.click(window.element(identifier: "repo-header-\(b.id)"))
        await until(window) { multi.model.current === b }
        #expect(multi.model.current === b)
        #expect(b.workspace.selectedSessionID == sb.id)
        await stop(multi)
    }

    @Test func aCollapsedRepoWithAPermissionRequestShowsNeedsYou() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        let window = try multi.window()
        await multi.model.show(b)
        let sb = await b.workspace.newSession(name: "Beta")
        await multi.model.show(a)
        await settle(window)
        #expect(!has(window, "repo-attention-\(b.id)"))
        await multi.rigs[1].transports[0].emit(.controlRequest(ControlRequest(requestID: "r1", kind: .canUseTool(
            toolName: "Bash", input: .object(["command": .string("ls")]), description: "ls", toolUseID: "tu1", suggestions: []))))
        await until(window) { sb.status == .awaitingPermission }
        #expect(sb.status == .awaitingPermission)
        b.isCollapsed = true
        await settle(window)
        let note = try window.element(identifier: "repo-attention-\(b.id)")
        #expect(note.value == "\u{25CF} 1 needs you", "\(String(describing: note.value))")
        // Expanded, the summary gives way to the rows.
        b.isCollapsed = false
        await settle(window)
        #expect(!has(window, "repo-attention-\(b.id)"))
        await stop(multi)
    }

    @Test func headerMenuOffersCloseRevealCopy() async throws {
        let (multi, window, _, sb) = try await twoRepos()
        let b = multi.repos[1]
        var revealed: [URL] = []
        let saved = FileTreeHooks.revealInFinder
        FileTreeHooks.revealInFinder = { revealed.append($0) }
        defer { FileTreeHooks.revealInFinder = saved }

        try window.rightClick(window.element(identifier: "repo-header-\(b.id)"))
        let menu = try #require(window.presentedMenu)
        #expect(menu.items.map(\.title).filter { !$0.isEmpty } == ["Close Repo", "Reveal in Finder", "Copy Path"])
        try window.chooseMenuItem(accessibilityIdentifier: "repo-reveal-\(b.id)")
        await settle(window)
        #expect(revealed.map(\.path) == [b.workspace.projectRoot.path])

        try window.rightClick(window.element(identifier: "repo-header-\(b.id)"))
        try window.chooseMenuItem(accessibilityIdentifier: "repo-copy-path-\(b.id)")
        await settle(window)
        #expect(window.window.clipboard.read(String.self) == b.workspace.projectRoot.path)

        try window.rightClick(window.element(identifier: "repo-header-\(b.id)"))
        try window.chooseMenuItem(accessibilityIdentifier: "repo-close-\(b.id)")
        await until(window) { !multi.model.repos.contains { $0 === b } || multi.model.closeRepoPrompt != nil }
        let closed = !multi.model.repos.contains { $0 === b }
        #expect(closed || multi.model.closeRepoPrompt != nil)
        _ = sb
        await stop(multi)
    }
}
