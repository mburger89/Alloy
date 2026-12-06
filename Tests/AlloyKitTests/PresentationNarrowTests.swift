@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The diff presentation picker: narrow panes fall back to Inline, unchanged files offer no diff presentations.
@MainActor
@Suite struct PresentationNarrowTests {
    private func opened(_ rig: Rig, _ path: String = "login.swift", height: Double = 800,
                        filePanelWidth: Float? = nil) async throws -> TestWindow {
        rig.workspace.openFilePath = path
        let window = try alloyWindow(rig.workspace, height: height, filePanelWidth: filePanelWidth)
        try await window.runUntil { (try? window.element(identifier: "code-view")) != nil }
        return window
    }

    private func labels(_ window: TestWindow, _ id: String = "diff-mode-toggle") throws -> [String] {
        let picker = try window.element(identifier: id)
        return descendants(of: picker, in: window).compactMap(\.label)
    }

    /// In Chat, a file with no changes against its baseline has no Inline / Side by side picker.
    @Test func unchangedFileHasNoPickerInChat() async throws {
        let rig = Rig()
        try "let a = 1\n".write(to: rig.root.appendingPathComponent("plain.swift"), atomically: true, encoding: .utf8)
        let window = try await opened(rig, "plain.swift")
        #expect((try? window.element(identifier: "diff-mode-toggle")) == nil)
        #expect((try? window.element(identifier: "find-button")) != nil)
    }

    @Test func changedFileKeepsThePickerInChat() async throws {
        let (rig, _) = try await editedRig()
        let window = try await opened(rig, filePanelWidth: 450)   // not compact (a compact header shows one menu)
        let labels = try labels(window)
        #expect(labels.contains("Inline") && labels.contains("Side by side"))
    }

    /// The file panel alone at `width`, with the edited file open.
    private func panelWindow(_ rig: Rig, width: Float) async throws -> TestWindow {
        rig.workspace.openFilePath = "login.swift"
        let workspace = rig.workspace
        let panel = CodePanelStore(), sessions = SessionUIStore(), quickOpen = QuickOpenModel()
        let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(600))) {
            VStack(spacing: 0) { FilePanelView(workspace: workspace, store: sessions, panel: panel, quickOpen: quickOpen, themes: nil) }
        }
        try await window.runUntil { (try? window.element(identifier: "code-view")) != nil }
        for _ in 0..<4 { window.tick(); await Task.yield() }
        return window
    }

    /// A pane too narrow for two columns shows Side by side as Inline; widening it brings the user's choice back.
    @Test func narrowPaneShowsInlineAndRemembersSideBySide() async throws {
        let (rig, _) = try await editedRig()
        let window = try await panelWindow(rig, width: 450)
        rig.workspace.setPresentation(.sideBySide, of: "login.swift", in: .chat)
        for _ in 0..<4 { window.tick(); await Task.yield() }
        #expect(rig.workspace.narrowPanes.contains(.chat))
        #expect(rig.workspace.presentation(of: "login.swift", in: .chat) == .inline)
        let side = try segment("Side by side", in: window)
        // MetalUI gap: a `Picker` has no per-segment disabled state, so the segment itself stays clickable; clicking
        // it while narrow still shows Inline (the choice is kept for when the pane widens).
        try window.click(side)
        #expect(rig.workspace.presentation(of: "login.swift", in: .chat) == .inline)
        // The stored choice survived (the fallback is not a write).
        window.resize(to: Size(width: Pixels(700), height: Pixels(600)))
        for _ in 0..<6 { window.tick(); await Task.yield() }
        #expect(!rig.workspace.narrowPanes.contains(.chat))
        #expect(rig.workspace.presentation(of: "login.swift", in: .chat) == .sideBySide)
    }

    private static let wideHelp = "Widen the pane to compare side by side"

    /// A pane narrow for two columns but not compact (450 pt): the Side by side segment carries the tooltip.
    @Test func narrowSideBySideSegmentCarriesTheWidenHelp() async throws {
        let (rig, _) = try await editedRig()
        let window = try await panelWindow(rig, width: 450)
        #expect(rig.workspace.narrowPanes.contains(.chat) && !rig.workspace.compactPanes.contains(.chat))
        #expect(try segment("Side by side", in: window).hint == Self.wideHelp)
        #expect(try segment("Inline", in: window).hint == nil)
        window.resize(to: Size(width: Pixels(700), height: Pixels(600)))
        for _ in 0..<6 { window.tick(); await Task.yield() }
        #expect(try segment("Side by side", in: window).hint == nil, "help kept in a wide pane")
    }

    /// Collapsed to a menu (360 pt), the Side by side entry carries the same text.
    @Test func compactMenuEntryCarriesTheWidenHelp() async throws {
        let (rig, _) = try await editedRig()
        let window = try await panelWindow(rig, width: 360)
        #expect(rig.workspace.compactPanes.contains(.chat))
        try window.click(window.element(identifier: "diff-mode-toggle"))
        let menu = try #require(window.presentedMenu)
        #expect(menu.items.map(\.title) == ["Inline", "Side by side"], "entries: \(menu.items.map(\.title))")
        let entry = try #require(menu.items.first { $0.title == "Side by side" })
        #expect(entry.help == Self.wideHelp)
        #expect(menu.items.first { $0.title == "Inline" }?.help == nil)
    }

    /// Chat's 360 pt pane is compact (a menu picker) and narrow: Side by side, chosen there, shows Inline until widened.
    @Test func compactNarrowPaneChoosingSideBySideShowsInline() async throws {
        let (rig, _) = try await editedRig()
        let window = try await panelWindow(rig, width: 360)
        #expect(rig.workspace.compactPanes.contains(.chat) && rig.workspace.narrowPanes.contains(.chat))
        rig.workspace.setPresentation(.sideBySide, of: "login.swift", in: .chat)
        for _ in 0..<4 { window.tick(); await Task.yield() }
        #expect(rig.workspace.presentation(of: "login.swift", in: .chat) == .inline)
        window.resize(to: Size(width: Pixels(700), height: Pixels(600)))
        for _ in 0..<6 { window.tick(); await Task.yield() }
        #expect(rig.workspace.presentation(of: "login.swift", in: .chat) == .sideBySide)
    }

    /// A git compare of a file with no live edits (Kept, or changed outside Alloy) still shows the group's picker, so
    /// Plain is reachable.
    @Test func compareOnAnUnchangedFileKeepsPlainReachable() async throws {
        let rig = Rig()
        try "let a = 1\n".write(to: rig.root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        await rig.workspace.restoreUIState()
        rig.workspace.setMode(.code)
        let g0 = rig.workspace.codeLayout.focusedGroupID
        await rig.workspace.open("a.swift", in: .group(g0))
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "code-view-\(g0.uuidString)")) != nil }
        for _ in 0..<4 { window.tick(); await Task.yield() }
        let id = "code-group-presentation-\(g0)"
        #expect((try? window.element(identifier: id)) == nil)
        rig.workspace.setPresentation(.compareHead, of: "a.swift", in: .group(g0))
        for _ in 0..<6 { window.tick(); await Task.yield() }
        #expect(try labels(window, id).contains("Plain"))
        let picker = try window.element(identifier: id)
        try window.click(#require(descendants(of: picker, in: window).first { $0.label == "Plain" }))
        for _ in 0..<4 { window.tick(); await Task.yield() }
        #expect(rig.workspace.presentation(of: "a.swift", in: .group(g0)) == .plain)
    }

    /// Keeping the last live edit while in Side by side returns the file to the pane's default: no two identical columns.
    @Test func keepingTheLastEditLeavesSideBySide() async throws {
        let (rig, _) = try await editedRig()
        let group = PaneID.group(rig.workspace.codeLayout.focusedGroupID)
        rig.workspace.setPresentation(.sideBySide, of: "login.swift", in: .chat)
        rig.workspace.setPresentation(.sideBySide, of: "login.swift", in: group)
        #expect(rig.workspace.presentation(of: "login.swift", in: .chat) == .sideBySide)
        for r in rig.workspace.ledger.files["login.swift"]?.edits ?? [] { rig.workspace.keep(edit: r.id, path: "login.swift") }
        #expect(!rig.workspace.hasChanges("login.swift"))
        #expect(rig.workspace.presentation(of: "login.swift", in: .chat) == .inline)
        #expect(rig.workspace.presentation(of: "login.swift", in: group) == .plain)
    }
}
