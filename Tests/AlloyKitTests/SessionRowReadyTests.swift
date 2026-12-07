import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// A session that was never prompted reads "Ready" with no zero figures; a paused one with history reads "Paused".
@MainActor
@Suite struct SessionRowReadyTests {
    private func texts(_ window: TestWindow, row id: UUID) throws -> [String] {
        let row = try window.element(identifier: "session-row-\(id.uuidString)")
        return descendants(of: row, in: window).compactMap { $0.value ?? $0.label }
    }

    @Test func aNewDormantSessionIsReadyWithNoZeroFigures() async throws {
        let rig = Rig()
        await rig.workspace.restore()
        let s = try #require(rig.workspace.sessions.first)
        #expect(s.status == .dormant)
        #expect(statusWord(s) == "Ready")
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "session-row-\(s.id.uuidString)")) != nil }
        let shown = try texts(window, row: s.id)
        #expect(shown.contains("Ready"))
        #expect(!shown.contains("Paused"))
        #expect(!shown.contains("$0.00"))
        #expect(!shown.contains("0 tok"))

        // Usage arrives: both figures show.
        await rig.workspace.send("hi", to: s.id)
        try await acpUntil { rig.transports.count == 1 }
        await rig.transports[0].emit(.result(TurnResult(subtype: "success", isError: false, costUSD: 0.30, inputTokens: 1_000,
                                                        outputTokens: 100, sessionID: "s", terminalReason: nil)))
        try await acpUntil { s.totalTokens > 0 && s.costUSD > 0 }
        try await window.runUntil { ((try? self.texts(window, row: s.id)) ?? []).contains("$0.30") }
        let after = try texts(window, row: s.id)
        #expect(after.contains("$0.30"))
        #expect(after.contains("1.1k tok"))
        await rig.workspace.settle()
        await rig.workspace.stopAll()

        // Reopened with its conversation, it is paused, not ready.
        let again = Workspace(projectRoot: rig.root, appSupport: rig.appSupport, settings: AlloySettings(),
                              locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in ScriptedTransport() })
        await again.restore()
        let back = try #require(again.sessions.first { $0.id == s.id })
        #expect(back.status == .dormant && back.hasTurn)
        #expect(statusWord(back) == "Paused")
        await again.stopAll()
    }
}
