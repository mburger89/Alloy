@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// X7: both tab strips (Code mode's editor groups, Chat's file pane) mark clipped tabs with MetalUI's overflow
/// indicator: a "More tabs" menu listing every tab, shown only when the tabs do not fit.
@MainActor
@Suite struct TabOverflowTests {
    private static let names = (0..<24).map { "file\($0).swift" }

    private func makeFiles(_ rig: Rig, _ names: [String]) throws {
        for name in names { try "let x = 1\n".write(to: rig.root.appendingPathComponent(name), atomically: true, encoding: .utf8) }
    }

    private func settle(_ window: TestWindow, _ n: Int = 8) async {
        for _ in 0..<n { window.tick(); await Task.yield() }
    }

    private func moreTabs(_ window: TestWindow) -> TestElement? { try? window.element(label: "More tabs") }

    /// Code mode with `names` open in the one group.
    private func codeWindow(_ names: [String]) async throws -> (rig: Rig, window: TestWindow, g0: UUID) {
        let rig = Rig()
        try makeFiles(rig, names)
        await rig.workspace.restoreUIState()
        rig.workspace.setMode(.code)
        let g0 = rig.workspace.codeLayout.focusedGroupID
        for name in names { await rig.workspace.open(name, in: .group(g0)) }
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "code-view-\(g0.uuidString)")) != nil }
        await settle(window)
        return (rig, window, g0)
    }

    @Test func groupStripWithManyTabsHasAMoreTabsMenuListingEveryTab() async throws {
        let (rig, window, g0) = try await codeWindow(Self.names)
        let button = try #require(moreTabs(window), "no More tabs button")
        try window.click(button)
        let menu = try #require(window.presentedMenu)
        #expect(menu.items.map(\.title) == Self.names)
        try window.chooseMenuItem("file17.swift")
        await settle(window)
        #expect(rig.workspace.activeTab(in: .group(g0)) == "file17.swift")
    }

    @Test func groupStripWithFewTabsHasNoIndicator() async throws {
        let (_, window, _) = try await codeWindow(["file0.swift", "file1.swift"])
        #expect(moreTabs(window) == nil)
    }

    @Test func chatPaneStripWithManyTabsHasAMoreTabsMenuListingEveryTab() async throws {
        let rig = Rig()
        let names = Array(Self.names.prefix(12))
        try makeFiles(rig, names)
        for name in names { await rig.workspace.open(name) }
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "file-tabs")) != nil }
        await settle(window)
        let button = try #require(moreTabs(window), "no More tabs button")
        try window.click(button)
        let menu = try #require(window.presentedMenu)
        #expect(menu.items.map(\.title) == names)
        try window.chooseMenuItem("file9.swift")
        await settle(window)
        #expect(rig.workspace.activeTab == "file9.swift")
    }

    @Test func chatPaneStripWithFewTabsHasNoIndicator() async throws {
        let rig = Rig()
        try makeFiles(rig, ["file0.swift"])
        await rig.workspace.open("file0.swift")
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "file-tabs")) != nil }
        await settle(window)
        #expect(moreTabs(window) == nil)
    }
}
