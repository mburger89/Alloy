import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// UX package W1: the composer and the session list.
@MainActor
@Suite struct ComposerSessionListUXTests {
    @Test func startingASessionFocusesItsComposer() async throws {
        let rig = Rig()
        let window = try alloyWindow(rig.workspace)
        try window.click(window.element(identifier: "new-session"))
        try await window.runUntil { rig.workspace.sessions.count == 1 }
        try await window.runUntil { (try? window.focusedElement?.identifier) == "composer" }
        #expect(try window.focusedElement?.identifier == "composer")
    }

    /// A window 900 wide, the minimum, with one Claude session selected.
    private func narrowWindow(_ rig: Rig, code: Bool) async throws -> (TestWindow, Session) {
        let session = await rig.workspace.newSession(name: "A")
        await rig.transports[0].emit(.systemInit(SystemInit(model: "claude-opus-5-5", permissionMode: "default", sessionID: "s",
                                                            tools: [], slashCommands: [])))
        try await acpUntil { session.model == "claude-opus-5-5" }
        if code { await rig.workspace.restoreUIState(); rig.workspace.setMode(.code) }
        let window = try TestWindow(size: Size(width: Pixels(900), height: Pixels(700))) {
            rootView(workspace: rig.workspace, themes: nil, center: testCenter(for: rig.workspace))
        }
        window.tick(); window.tick()
        window.tick()
        return (window, session)
    }

    @Test(arguments: [false, true]) func composerControlsStayOnOneLineAtTheMinimumWidth(code: Bool) async throws {
        let rig = Rig()
        let (window, _) = try await narrowWindow(rig, code: code)
        let box = try window.element(identifier: code ? "island-code-chat" : "composer-box").frame
        var heights: [Double] = []
        for id in ["mode-picker", "model-menu", "effort-menu"] {
            for e in try window.elements(where: { $0.identifier == id }) {
                let f = e.frame
                heights.append(Double(f.size.height.value))
                #expect(f.origin.x.value + f.size.width.value <= box.origin.x.value + box.size.width.value + 1, "\(id) stays inside the composer")
            }
        }
        #expect(heights.max()! < 34, "no control wraps onto two lines: \(heights)")
    }

    @Test func modelAndEffortButtonsShowTheirCurrentValues() async throws {
        let rig = Rig()
        let (window, _) = try await narrowWindow(rig, code: false)
        #expect(try window.element(identifier: "model-menu").label == "Opus", "the friendly name the session row uses")
        #expect(try window.element(identifier: "effort-menu").label == "Effort")
    }

    /// MetalUI's `Menu` appends " \u{2304}" to its label unless `.menuIndicator(.hidden)` (MetalUI #483, MN-AV). The session row's menu is
    /// the "\u{22EF}" glyph alone (one glyph drawn in its frame), and the New Session menu is its chevron image alone (one image, no glyph).
    /// Either is a narrow button.
    @Test func menuLabelsDoNotAddASecondChevron() async throws {
        let rig = Rig(agents: [uiFake])
        await rig.workspace.detectAgents()
        let s = await rig.workspace.newSession(name: "A")
        let window = try alloyWindow(rig.workspace)
        for id in ["new-session-menu", "session-menu-\(s.id.uuidString)"] {
            let width = try window.element(identifier: id).frame.size.width.value
            // The session row's "\u{22EF}" label is 45 wide; a doubled chevron would be about 59, so 46 still catches it.
            let limit: Float = id == "new-session-menu" ? 44 : 46
            #expect(width <= limit, "\(id) is \(width) wide: a label glyph plus the Menu's own chevron")
        }
        func inside(_ id: String) throws -> (glyphs: Int, images: Int) {
            let f = try window.element(identifier: id).frame
            let x0 = Double(f.origin.x.value), y0 = Double(f.origin.y.value)
            let x1 = x0 + Double(f.size.width.value), y1 = y0 + Double(f.size.height.value)
            func within(_ b: MUIBounds) -> Bool {
                Double(b.origin.x) >= x0 && Double(b.origin.x) < x1 && Double(b.origin.y) >= y0 && Double(b.origin.y) < y1
            }
            return (window.allGlyphs.filter { within($0.bounds) }.count, window.allImages.filter { within($0.bounds) }.count)
        }
        let row = try inside("session-menu-\(s.id.uuidString)")
        #expect(row.glyphs == 1 && row.images == 0, "the session menu is the \u{22EF} alone, no \u{2304}: \(row)")
        let new = try inside("new-session-menu")
        #expect(new.glyphs == 0 && new.images == 1, "the New Session menu is one chevron image, no appended \u{2304}: \(new)")
    }

    /// The "..." button of a row that is not selected is not filled like a pressed button.
    @Test func unselectedRowMenuButtonIsNotFilled() async throws {
        let rig = Rig()
        _ = await rig.workspace.newSession(name: "A")
        let b = await rig.workspace.newSession(name: "B")
        let window = try alloyWindow(rig.workspace)
        let menu = try window.element(identifier: "session-menu-\(b.id.uuidString)").frame
        let fills = window.allRects.filter { r in
            let w = Double(menu.size.width.value), h = Double(menu.size.height.value)
            return r.background.a > 0.02 && abs(Double(r.bounds.origin.x) - Double(menu.origin.x.value)) <= 2
                && abs(Double(r.bounds.origin.y) - Double(menu.origin.y.value)) <= 2 && abs(Double(r.bounds.size.width) - w) <= 2 && abs(Double(r.bounds.size.height) - h) <= 2
        }
        #expect(fills.isEmpty, "\(fills.count) filled rects the size of the menu button")
    }

    /// Rename selects the existing name, so typing replaces it rather than landing in front of it.
    @Test(arguments: ["double-click", "menu"]) func renameSelectsTheExistingName(via: String) async throws {
        let rig = Rig()
        let a = await rig.workspace.newSession(name: "Old name")
        let window = try alloyWindow(rig.workspace)
        let id = a.id.uuidString
        if via == "menu" {
            try window.click(window.element(identifier: "session-menu-\(id)"))
            window.tick()
            try window.chooseMenuItem(accessibilityIdentifier: "session-rename-\(id)")
        } else {
            try window.doubleClick(window.element(identifier: "session-name-\(id)"))
        }
        try await window.runUntil { (try? window.element(identifier: "rename-\(id)")) != nil }
        window.tick()
        window.typeText("New")
        window.typeKey(.return)
        try await window.runUntil { a.name == "New" }
    }

    /// A status word never cuts to "Needs appr..." while the row has room for it: the usage figures give way first.
    @Test func statusWordIsNotTruncatedByTheUsageFigures() async throws {
        let rig = Rig()
        let a = await rig.workspace.newSession(name: "A")
        let t = rig.transports[0]
        await t.emit(.result(TurnResult(subtype: "success", isError: false, costUSD: 0.30, inputTokens: 82_000, outputTokens: 800,
                                        sessionID: "s", terminalReason: nil)))
        try await acpUntil { a.status == .idle }
        await t.emit(.controlRequest(ControlRequest(requestID: "r1", kind: .canUseTool(
            toolName: "Write", input: .object([:]), description: nil, toolUseID: "t1", suggestions: []))))
        try await acpUntil { a.status == .awaitingPermission }
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "session-row-\(a.id.uuidString)")) != nil }
        let row = try window.element(identifier: "session-row-\(a.id.uuidString)")
        let status = try #require(descendants(of: row, in: window).first { ($0.value ?? $0.label) == "Needs approval" })
        let reference = try TestWindow(size: Size(width: Pixels(300), height: Pixels(100))) {
            Text("Needs approval").font(size: 11).lineLimit(1).accessibilityIdentifier("ref")
        }
        reference.tick()
        let natural = try reference.element(identifier: "ref").frame.size.width.value
        #expect(status.frame.size.width.value >= natural - 0.5, "status is \(status.frame.size.width.value) wide, \(natural) needed")
    }
}
