@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The title bar's repo menu and the commands that move between repos.
@MainActor
@Suite struct RepoMenuTests {
    private func settle(_ window: TestWindow, _ n: Int = 12) async {
        for _ in 0..<n { try? await Task.sleep(nanoseconds: 10_000_000); window.tick() }
    }

    private func until(_ window: TestWindow, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { await settle(window, 1) }
    }

    private func has(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    private func stop(_ multi: MultiRepo) async { for r in multi.repos where r.isLive { await r.workspace.stopAll() } }

    /// `count` repos in a window, the first shown.
    private func open(_ count: Int) async throws -> (MultiRepo, TestWindow) {
        let multi = MultiRepo(count)
        let window = try multi.window()
        await multi.model.show(multi.repos[0])
        await settle(window)
        return (multi, window)
    }

    private func openMenu(_ window: TestWindow) async throws -> PlatformMenu {
        try window.click(window.element(identifier: "title-repo-menu"))
        try await window.runUntil { window.presentedMenu != nil }
        return try #require(window.presentedMenu)
    }

    private func ask(_ multi: MultiRepo, _ id: String) -> (enabled: Bool, ran: Bool) {
        let registry = testCenter(for: multi.model).registry
        let enabled = registry.command(id: id)?.isEnabled() ?? false
        return (enabled, registry.run(id: id))
    }

    @Test func oneRepoShowsPlainTitle() async throws {
        let (multi, window) = try await open(1)
        #expect(has(window, "title-project"))
        #expect(!has(window, "title-repo-menu"))
        #expect(!has(window, "title-repo-attention"))
        await stop(multi)
    }

    @Test func menuListsReposWithCheckAndNeedsYou() async throws {
        let (multi, window) = try await open(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        #expect(!has(window, "title-project"))
        await multi.model.show(b)
        let sb = await b.workspace.newSession(name: "Beta")
        await multi.model.show(a)
        await multi.rigs[1].transports[0].emit(.controlRequest(ControlRequest(requestID: "r1", kind: .canUseTool(
            toolName: "Bash", input: .object(["command": .string("ls")]), description: "ls", toolUseID: "tu1", suggestions: []))))
        await until(window) { sb.status == .awaitingPermission }
        await settle(window)
        let menu = try await openMenu(window)
        let items = menu.items.filter { $0.kind == .action }
        let ids = items.compactMap(\.accessibilityIdentifier)
        #expect(ids == ["title-repo-item-0", "title-repo-item-1", "title-repo-open"], "\(ids)")
        let first = try #require(items.first { $0.accessibilityIdentifier == "title-repo-item-0" })
        let second = try #require(items.first { $0.accessibilityIdentifier == "title-repo-item-1" })
        #expect(first.isOn)
        #expect(!second.isOn)
        #expect(first.title == a.workspace.displayName)
        #expect(second.title == "\(b.workspace.displayName)  \u{25CF} needs you", Comment(rawValue: second.title))
        #expect(menu.items.contains { $0.kind == .separator })
        await stop(multi)
    }

    @Test func choosingAMenuItemSwitches() async throws {
        let (multi, window) = try await open(2)
        let b = multi.repos[1]
        _ = try await openMenu(window)
        try window.chooseMenuItem(accessibilityIdentifier: "title-repo-item-1")
        await until(window) { multi.model.current === b && b.isLive }
        #expect(multi.model.current === b)
        await stop(multi)
    }

    @Test func menuWorksInCodeMode() async throws {
        let (multi, window) = try await open(2)
        let b = multi.repos[1]
        multi.repos[0].workspace.setMode(.code)
        await settle(window)
        #expect(has(window, "title-repo-menu"))
        _ = try await openMenu(window)
        try window.chooseMenuItem(accessibilityIdentifier: "title-repo-item-1")
        await until(window) { multi.model.current === b && b.isLive }
        #expect(multi.model.current === b)
        await stop(multi)
    }

    @Test func attentionDotShowsForABackgroundRepoOnly() async throws {
        let (multi, window) = try await open(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        await multi.model.show(b)
        let sb = await b.workspace.newSession(name: "Beta")
        await multi.model.show(a)
        await settle(window)
        #expect(!has(window, "title-repo-attention"))
        await multi.rigs[1].transports[0].emit(.controlRequest(ControlRequest(requestID: "r1", kind: .canUseTool(
            toolName: "Bash", input: .object(["command": .string("ls")]), description: "ls", toolUseID: "tu1", suggestions: []))))
        await until(window) { sb.status == .awaitingPermission }
        await settle(window)
        #expect(has(window, "title-repo-attention"))
        // Shown, the repo is the current one: no dot for it.
        await multi.model.show(b)
        await settle(window)
        #expect(!has(window, "title-repo-attention"))
        await stop(multi)
    }

    @Test func nextAndPreviousWrap() async throws {
        let (multi, window) = try await open(3)
        let r = multi.repos
        func go(_ id: String, expecting: OpenRepo) async {
            #expect(ask(multi, id).ran)
            await until(window) { multi.model.current === expecting }
            #expect(multi.model.current === expecting, "\(id)")
        }
        await go("window.nextRepo", expecting: r[1])
        await go("window.nextRepo", expecting: r[2])
        await go("window.nextRepo", expecting: r[0])
        await go("window.previousRepo", expecting: r[2])
        await go("window.previousRepo", expecting: r[1])
        await stop(multi)
    }

    @Test func nextAndPreviousDoNothingWithOneRepo() async throws {
        let (multi, _) = try await open(1)
        let registry = testCenter(for: multi.model).registry
        for id in ["window.nextRepo", "window.previousRepo", "window.switchRepo"] {
            #expect(registry.command(id: id)?.isEnabled() == false, "\(id)")
            #expect(!registry.run(id: id))
        }
        #expect(multi.model.current === multi.repos[0])
        #expect(!multi.model.repoMenuOpen)
        await stop(multi)
    }

    @Test func newShortcutsRegisterWithoutClash() async throws {
        let (multi, _) = try await open(2)
        let registry = testCenter(for: multi.model).registry
        let next = try #require(registry.command(id: "window.nextRepo")).descriptor
        let prev = try #require(registry.command(id: "window.previousRepo")).descriptor
        #expect(next.shortcut == KeyChord(modifiers: [.alt, .cmd], key: .named(.down)))
        #expect(prev.shortcut == KeyChord(modifiers: [.alt, .cmd], key: .named(.up)))
        #expect(next.title == "Next Repo" && prev.title == "Previous Repo" && next.menu == .window && prev.menu == .window)
        #expect(!registry.rejections.contains { $0.id.hasPrefix("window.") }, "\(registry.rejections)")
        let chords = registry.commands(in: .window).compactMap(\.descriptor.shortcut)
        #expect(Set(chords).count == chords.count)
        let sw = try #require(registry.command(id: "window.switchRepo")).descriptor
        #expect(sw.shortcut == nil && sw.title == "Switch to Repo\u{2026}")
        await stop(multi)
    }

    @Test func terminalLetsRepoShortcutsThrough() {
        let mac = TerminalKeys.exceptions(platform: .macOS)
        #expect(mac.contains(KeyboardShortcut(.downArrow, modifiers: [.option, .command])))
        #expect(mac.contains(KeyboardShortcut(.upArrow, modifiers: [.option, .command])))
    }

    @Test func switchToRepoOpensTheMenu() async throws {
        let (multi, window) = try await open(2)
        #expect(ask(multi, "window.switchRepo").ran)
        await until(window) { window.presentedMenu != nil }
        #expect(multi.model.repoMenuOpen)
        #expect(window.presentedMenu != nil)
        await stop(multi)
    }
}
