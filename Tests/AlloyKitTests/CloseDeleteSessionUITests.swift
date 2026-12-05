import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// W6: Close Session and Delete Session in the row menu, the Closed Sessions list, the confirmations and the palette commands.
@MainActor
@Suite struct CloseDeleteSessionUITests {
    private func settled(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<20_000 { if condition() { return }; await Task.yield() }
        Issue.record("timed out"); throw CancellationError()
    }

    private func idleSession(_ rig: Rig, _ name: String, transport: Int) async throws -> Session {
        let s = await rig.workspace.newSession(name: name)
        await rig.transports[transport].emit(.result(TurnResult(subtype: "success", isError: false, costUSD: 0, inputTokens: 0,
                                                               outputTokens: 0, sessionID: "s\(transport)", terminalReason: nil)))
        try await settled { s.status == .idle && s.hasConversation }
        return s
    }

    private func launcher(_ rig: Rig) throws -> TestWindow {
        let model = LauncherModel(workspace: rig.workspace)
        let window = try TestWindow(size: Size(width: Pixels(1200), height: Pixels(800))) { launcherRoot(model: model, center: testCenter(for: model)) }
        window.tick()
        return window
    }

    @Test func menuCloseRemovesTheRowAndTheNewSessionMenuListsItToReopen() async throws {
        let rig = Rig()
        let a = try await idleSession(rig, "A", transport: 0)
        let b = try await idleSession(rig, "B", transport: 1)
        let window = try alloyWindow(rig.workspace)
        try window.click(window.element(identifier: "session-menu-\(a.id.uuidString)"))
        window.tick()
        try window.chooseMenuItem(accessibilityIdentifier: "session-close-\(a.id.uuidString)")
        try await window.runUntil { rig.workspace.sessions.map(\.id) == [b.id] }
        #expect(rig.workspace.selectedSessionID == b.id)
        #expect(rig.workspace.closedSessions.map(\.name) == ["A"])

        try window.click(window.element(identifier: "new-session-menu"))
        window.tick()
        let menu = try #require(window.presentedMenu)
        #expect(menu.items.map(\.title).contains("Closed Sessions"))
        try window.chooseMenuItem(accessibilityIdentifier: "closed-session-\(a.id.uuidString)")
        try await window.runUntil { rig.workspace.sessions.map(\.id) == [b.id, a.id] }
        #expect(rig.workspace.selectedSessionID == a.id)
        #expect(rig.workspace.closedSessions.isEmpty)
    }

    @Test func noClosedSessionsMeansNoClosedSessionsItem() async throws {
        let rig = Rig()
        let window = try alloyWindow(rig.workspace)
        try window.click(window.element(identifier: "new-session-menu"))
        window.tick()
        let menu = try #require(window.presentedMenu)
        #expect(!menu.items.map(\.title).contains("Closed Sessions"))
    }

    @Test func menuDeleteAsksThenDeletes() async throws {
        let rig = Rig()
        let a = try await idleSession(rig, "A", transport: 0)
        let window = try launcher(rig)
        try window.click(window.element(identifier: "session-menu-\(a.id.uuidString)"))
        window.tick()
        let menu = try #require(window.presentedMenu)
        let item = try #require(menu.item(accessibilityIdentifier: "session-delete-\(a.id.uuidString)"))
        #expect(item.title == "Delete Session\u{2026}")
        try window.chooseMenuItem(accessibilityIdentifier: "session-delete-\(a.id.uuidString)")
        for _ in 0..<10 { window.tick(); await Task.yield() }
        let alert = try #require(window.platformWindow.presentedAlerts.last, "no alert is showing")
        #expect(alert.title == "Delete \u{201C}A\u{201D}?")
        #expect(alert.message == "This can\u{2019}t be undone. Files it changed stay as they are.")
        #expect(alert.buttons.map(\.title) == ["Delete", "Cancel"])
        #expect(rig.workspace.sessions.count == 1)
        try window.respondToAlert(button: "Delete")
        try await settled { rig.workspace.sessions.isEmpty }
        #expect(rig.workspace.sessionPrompt == nil)
        #expect(rig.workspace.closedSessions.isEmpty && rig.workspace.selectedSessionID == nil)
    }

    @Test func paletteCommandsActOnTheSelectedSession() async throws {
        let rig = Rig()
        let a = try await idleSession(rig, "A", transport: 0)
        let b = try await idleSession(rig, "B", transport: 1)
        rig.workspace.selectedSessionID = b.id
        let center = testCenter(for: rig.workspace)
        center.palette.show(registry: center.registry, workspace: rig.workspace)
        center.palette.setQuery("Session: ")
        let titles = center.palette.rows.map(\.displayTitle)
        #expect(titles.contains("Session: Close Session") && titles.contains("Session: Delete Session\u{2026}"), "\(titles)")
        center.palette.hide()
        #expect(center.registry.run(id: "session.close"))
        try await settled { rig.workspace.sessions.map(\.id) == [a.id] }
        #expect(rig.workspace.selectedSessionID == a.id)
        #expect(center.registry.run(id: "session.delete"))
        #expect(rig.workspace.sessionPrompt?.question == "Delete \u{201C}A\u{201D}?")
        rig.workspace.sessionPrompt?.answer(true)
        try await settled { rig.workspace.sessions.isEmpty }
        // With nothing selected both commands are disabled.
        #expect(center.registry.command(id: "session.close")?.isEnabled() == false)
    }

    @Test func closingAWorkingSessionAsksAndCancelKeepsIt() async throws {
        let rig = Rig()
        let a = await rig.workspace.newSession(name: "A")
        await rig.transports[0].emit(.assistantBlock(messageID: "m1", block: .text("working")))
        try await settled { a.status == .working }
        let window = try launcher(rig)
        try window.click(window.element(identifier: "session-menu-\(a.id.uuidString)"))
        window.tick()
        try window.chooseMenuItem(accessibilityIdentifier: "session-close-\(a.id.uuidString)")
        for _ in 0..<10 { window.tick(); await Task.yield() }
        let alert = try #require(window.platformWindow.presentedAlerts.last, "no alert is showing")
        #expect(alert.title == "Close \u{201C}A\u{201D}?")
        #expect(alert.buttons.map(\.title) == ["Close", "Cancel"])
        try window.respondToAlert(button: "Cancel")
        for _ in 0..<10 { window.tick(); await Task.yield() }
        #expect(rig.workspace.sessionPrompt == nil && rig.workspace.sessions.count == 1)

        try window.click(window.element(identifier: "session-menu-\(a.id.uuidString)"))
        window.tick()
        try window.chooseMenuItem(accessibilityIdentifier: "session-close-\(a.id.uuidString)")
        for _ in 0..<10 { window.tick(); await Task.yield() }
        try window.respondToAlert(button: "Close")
        try await settled { rig.workspace.sessions.isEmpty }
        #expect(rig.workspace.closedSessions.map(\.name) == ["A"])
    }

    @Test @MainActor func theUIStoreThatServesColumnsForgetsAClosedSessionEvenAfterScreenRebuilds() async throws {
        let rig = Rig()
        let a = try await idleSession(rig, "A", transport: 0)
        let live = SessionUIStore()
        let kept = live.entry(for: a, workspace: rig.workspace)
        // Rebuilds of the screen make stores that MetalUI throws away; they must not take over the callback.
        let center = testCenter(for: rig.workspace)
        for _ in 0..<3 { _ = AlloyScreen(workspace: rig.workspace, center: center) }
        #expect(live.entries[a.id] === kept)
        await rig.workspace.closeSession(a.id)
        #expect(live.entries[a.id] == nil)
    }
}
