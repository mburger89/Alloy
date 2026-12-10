import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Deleting a session from the sidebar: the right-click menu (the same items as the ⋯ button) and Delete on the focused list.
@MainActor
@Suite struct SessionDeleteKeyTests {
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

    private func settle(_ window: TestWindow) async { for _ in 0..<10 { window.tick(); await Task.yield() } }

    @Test func rightClickOffersTheMenuAndDeleteAsksAboutThatRow() async throws {
        let rig = Rig()
        let a = try await idleSession(rig, "A", transport: 0)
        let b = try await idleSession(rig, "B", transport: 1)
        rig.workspace.selectedSessionID = b.id
        let window = try alloyWindow(rig.workspace)
        try window.rightClick(window.element(identifier: "session-row-\(a.id.uuidString)"))
        let menu = try #require(window.presentedMenu)
        #expect(menu.items.map(\.title).filter { !$0.isEmpty } == ["Fork", "Rename", "Close Session", "Delete Session\u{2026}"])
        try window.chooseMenuItem(accessibilityIdentifier: "session-delete-\(a.id.uuidString)")
        await settle(window)
        #expect(rig.workspace.sessionPrompt?.question == "Delete \u{201C}A\u{201D}?")
        #expect(rig.workspace.sessions.count == 2)
        rig.workspace.sessionPrompt?.answer(false)
    }

    @Test func contextMenuForkIsDisabledExactlyWhenTheButtonMenusIs() async throws {
        let rig = Rig()
        let fresh = await rig.workspace.newSession(name: "Fresh")   // nothing to fork yet
        let used = try await idleSession(rig, "Used", transport: 1)
        let window = try alloyWindow(rig.workspace)
        for s in [fresh, used] {
            try window.click(window.element(identifier: "session-menu-\(s.id.uuidString)"))
            window.tick()
            let buttonMenu = try #require(window.presentedMenu)
            let viaButton = try #require(buttonMenu.item(accessibilityIdentifier: "fork-\(s.id.uuidString)"))
            let buttonEnabled = viaButton.isEnabled
            try window.dismissMenu()
            window.tick()
            try window.rightClick(window.element(identifier: "session-row-\(s.id.uuidString)"))
            let contextMenu = try #require(window.presentedMenu)
            let viaContext = try #require(contextMenu.item(accessibilityIdentifier: "fork-\(s.id.uuidString)"))
            #expect(viaContext.isEnabled == buttonEnabled)
            #expect(viaContext.isEnabled == s.hasConversation)
            try window.dismissMenu()
            window.tick()
        }
    }

    @Test func deleteKeyOnTheFocusedListAsksThenConfirmsOrCancels() async throws {
        let rig = Rig()
        let a = try await idleSession(rig, "A", transport: 0)
        let b = try await idleSession(rig, "B", transport: 1)
        let window = try alloyWindow(rig.workspace)
        try window.click(window.element(identifier: "session-row-\(b.id.uuidString)"))
        await settle(window)
        #expect(rig.workspace.selectedSessionID == b.id)
        window.typeKey(.delete)
        await settle(window)
        #expect(rig.workspace.sessionPrompt?.question == "Delete \u{201C}B\u{201D}?")
        rig.workspace.sessionPrompt?.answer(false)
        await settle(window)
        #expect(rig.workspace.sessions.count == 2 && rig.workspace.sessionPrompt == nil)

        window.typeKey(.deleteForward)
        await settle(window)
        #expect(rig.workspace.sessionPrompt?.question == "Delete \u{201C}B\u{201D}?")
        rig.workspace.sessionPrompt?.answer(true)
        try await settled { rig.workspace.sessions.map(\.id) == [a.id] }
    }

    @Test func deleteWhileRenamingEditsTheTextAndAsksNothing() async throws {
        let rig = Rig()
        let a = try await idleSession(rig, "Alpha", transport: 0)
        let window = try alloyWindow(rig.workspace)
        try window.click(window.element(identifier: "session-row-\(a.id.uuidString)"))
        await settle(window)
        try window.click(window.element(identifier: "session-menu-\(a.id.uuidString)"))
        window.tick()
        try window.chooseMenuItem(accessibilityIdentifier: "session-rename-\(a.id.uuidString)")
        await settle(window)
        let field = try window.element(identifier: "rename-\(a.id.uuidString)")
        #expect(try window.focusedElement?.identifier == "rename-\(a.id.uuidString)")
        window.typeKey(.delete)   // removes the selected whole name
        window.typeKey(.deleteForward)
        await settle(window)
        #expect(rig.workspace.sessionPrompt == nil)
        #expect(try window.element(identifier: "rename-\(a.id.uuidString)").value != field.value)
        #expect(rig.workspace.sessions.count == 1)
    }

    @Test func deleteWhileTypingInTheComposerAsksNothing() async throws {
        let rig = Rig()
        let a = try await idleSession(rig, "A", transport: 0)
        let window = try alloyWindow(rig.workspace)
        try window.click(window.element(identifier: "session-row-\(a.id.uuidString)"))
        await settle(window)
        let composer = try window.element(identifier: "composer")
        try window.typeText("hello", into: composer)
        await settle(window)
        window.typeKey(.delete)
        window.typeKey(.deleteForward)
        await settle(window)
        #expect(try window.focusedElement?.identifier == "composer")
        #expect(try window.element(identifier: "composer").value == "hell")
        #expect(rig.workspace.sessionPrompt == nil && rig.workspace.sessions.count == 1)
    }

    @Test func deleteWithNothingSelectedAsksNothing() async throws {
        let rig = Rig()
        _ = try await idleSession(rig, "A", transport: 0)
        rig.workspace.selectedSessionID = nil
        let window = try alloyWindow(rig.workspace)
        window.typeKey(.delete)
        await settle(window)
        #expect(rig.workspace.sessionPrompt == nil)
    }
}
