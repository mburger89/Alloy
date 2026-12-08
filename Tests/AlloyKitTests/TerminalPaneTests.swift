@testable import AlloyCore
@testable import AlloyKit
@testable import AlloyTerminal
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITerminal
import MetalUITerminalUI
import MetalUITesting
import Testing

/// The pane builds MetalUI's `TerminalView` over its session's source, or the overlay when there is none.
@MainActor
@Suite struct TerminalPaneTests {
    private func shellWindow(spawner: ScriptedPtySpawner = ScriptedPtySpawner(), ticks: Int = 5)
        async throws -> (Rig, TestWindow, TerminalPanelStore, ScriptedPtySpawner)
    {
        let rig = Rig()
        await rig.workspace.restoreUIState()
        rig.workspace.setMode(.code)
        let store = TerminalPanelStore(workspace: rig.workspace, spawner: spawner, environment: ["SHELL": "/bin/sh"])
        rig.workspace.showTerminalWithoutFocus()
        let window = try alloyWindow(rig.workspace, terminal: store)
        for _ in 0..<ticks { window.tick() }
        return (rig, window, store, spawner)
    }

    private func pump(_ window: TestWindow, _ n: Int = 10) async {
        for _ in 0..<n { try? await Task.sleep(nanoseconds: 10_000_000); window.tick() }
    }

    private func exists(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }
    private func focusedPane(_ rig: Rig) throws -> UUID { try #require(rig.workspace.terminalLayout.active?.focusedPane) }

    @Test func runningPaneMountsATerminalView() async throws {
        let (rig, window, _, spawner) = try await shellWindow()
        let pane = try focusedPane(rig)
        await pump(window)
        #expect(exists(window, "terminal-pane-\(pane.uuidString)"))
        let size = try #require(spawner.spawned[0].resizes.last)
        #expect(size.cols != 80 || size.rows != 24)
        #expect(size.cols > 2 && size.rows >= 1)
        withExtendedLifetime(rig) {}
    }

    @Test func resizeReachesThePtyOnce() async throws {
        let (rig, window, _, spawner) = try await shellWindow()
        await pump(window)
        let count = spawner.spawned[0].resizes.count
        #expect(count >= 1)
        await pump(window)
        for _ in 0..<10 { window.tick() }
        #expect(spawner.spawned[0].resizes.count == count)
        withExtendedLifetime(rig) {}
    }

    @Test func exitedPaneShowsOverlayNotView() async throws {
        let (rig, window, store, spawner) = try await shellWindow()
        let pane = try focusedPane(rig)
        spawner.spawned[0].finish(.exited(2))
        await pump(window)
        let text = try window.element(identifier: "terminal-exited-text-\(pane.uuidString)")
        #expect(text.value?.contains("[process exited 2]") == true)
        try window.click(window.element(identifier: "terminal-exited-restart"))
        await pump(window)
        #expect(spawner.spawned.count == 2)
        #expect(!exists(window, "terminal-exited-text-\(pane.uuidString)"))
        #expect(store.paneState(pane) == .running)
        try window.click(window.element(identifier: "terminal-pane-\(pane.uuidString)"))
        withExtendedLifetime(rig) {}
    }

    @Test func exitedCloseClosesThePane() async throws {
        let (rig, window, _, spawner) = try await shellWindow()
        spawner.spawned[0].finish(.exited(0))
        await pump(window)
        try window.click(window.element(identifier: "terminal-exited-close"))
        await pump(window)
        #expect(!rig.workspace.terminalVisible)
        withExtendedLifetime(rig) {}
    }

    @Test func restartBindsTheNewSource() async throws {
        let (rig, window, store, spawner) = try await shellWindow()
        let pane = try focusedPane(rig)
        let before = try #require(store.snapshotSource(of: pane))
        spawner.spawned[0].finish(.exited(1))
        await pump(window)
        store.restart(pane)
        await pump(window)
        let after = try #require(store.snapshotSource(of: pane))
        #expect(before !== after)
        withExtendedLifetime(rig) {}
    }

    @Test func noSessionNoView() async throws {
        let spawner = ScriptedPtySpawner()
        spawner.failure = .openFailed(code: 2)
        let (rig, window, store, _) = try await shellWindow(spawner: spawner)
        let pane = try focusedPane(rig)
        await pump(window)
        #expect(store.snapshotSource(of: pane) == nil)
        let notice = try #require(store.notice(of: pane))
        let line = try window.element(identifier: "terminal-notice-\(pane.uuidString)")
        #expect(line.value == notice)
        withExtendedLifetime(rig) {}
    }

    @Test func noticeIsShownForCwdFallback() async throws {
        let (rig, window, store, spawner) = try await shellWindow()
        let pane = try focusedPane(rig)
        var layout = rig.workspace.terminalLayout
        layout.setCwd("/nonexistent-alloy-dir", for: pane)
        rig.workspace.terminalLayout = layout
        spawner.spawned[0].finish(.exited(0))
        await pump(window)
        store.restart(pane)
        await pump(window)
        let line = try window.element(identifier: "terminal-notice-\(pane.uuidString)")
        #expect(line.value?.contains("not found") == true)
        withExtendedLifetime(rig) {}
    }

    @Test func fontSizeSettingChangesGrid() async throws {
        let (rig, window, _, spawner) = try await shellWindow()
        await pump(window)
        let before = try #require(spawner.spawned[0].resizes.last)
        var settings = rig.workspace.settings
        settings.terminal.fontSize = 20
        try rig.workspace.updateSettings(settings, persist: false)
        await pump(window)
        let after = try #require(spawner.spawned[0].resizes.last)
        #expect(after.cols < before.cols)
        withExtendedLifetime(rig) {}
    }

    // MARK: focus

    /// What the pane wrapper's focus-within change reports. The focus tests below drive the store's
    /// response directly where the view-driven path is not the point.
    private func focusPane(_ store: TerminalPanelStore, _ id: UUID) { store.paneDidChangeFocus(id, focused: true) }

    private func splitWindow() async throws -> (Rig, TestWindow, TerminalPanelStore, UUID, UUID) {
        let (rig, window, store, _) = try await shellWindow()
        let a = try focusedPane(rig)
        store.splitActive(axis: .horizontal)
        await pump(window)
        let b = try focusedPane(rig)
        #expect(a != b)
        // A split hands the keyboard to the new pane. These tests start with it elsewhere (the editor) and `a` as the
        // layout's focused pane, so they drive the focus changes themselves.
        try await clickEditor(rig, window)
        store.focusPane(a)
        await pump(window)
        return (rig, window, store, a, b)
    }

    /// A primary press on a `TerminalView` focuses it (MetalUI #376), so the wrapper's `.focused` reads true from a click.
    @Test func clickingAPaneFocusesIt() async throws {
        let (rig, window, store, a, b) = try await splitWindow()
        try window.click(window.element(identifier: "terminal-pane-\(b.uuidString)"))
        await pump(window)
        #expect(store.hasFocus)
        #expect(try focusedPane(rig) == b)
        try window.click(window.element(identifier: "terminal-pane-\(a.uuidString)"))
        await pump(window)
        #expect(try focusedPane(rig) == a)
        #expect(store.hasFocus)
        withExtendedLifetime(rig) {}
    }

    /// Opens a file and clicks its code view, moving keyboard focus out of the terminal.
    private func clickEditor(_ rig: Rig, _ window: TestWindow) async throws {
        try "let x = 1\n".write(to: rig.root.appendingPathComponent("focus.swift"), atomically: true, encoding: .utf8)
        let g0 = rig.workspace.codeLayout.focusedGroupID
        await rig.workspace.open("focus.swift", in: .group(g0))
        await pump(window, 6)
        try window.click(window.element(identifier: "code-view-\(g0.uuidString)"))
        await pump(window)
    }

    /// A split remounts the focused pane's view. When no pane has keyboard focus afterwards, `hasFocus` is false.
    @Test func hasFocusFollowsAPaneViewThatDisappears() async throws {
        let (rig, window, store, _, b) = try await splitWindow()
        try window.click(window.element(identifier: "terminal-pane-\(b.uuidString)"))
        await pump(window)
        #expect(store.hasFocus)
        // The focused pane's view goes away without a blur (a remount): nothing is focused any more.
        store.paneViewDisappeared(b)
        #expect(!store.hasFocus)
        // Another pane's view going away leaves the focused pane's focus alone.
        focusPane(store, b)
        let other = try #require(rig.workspace.terminalLayout.active?.tree.paneIDs.first { $0 != b })
        store.paneViewDisappeared(other)
        #expect(store.hasFocus)
        withExtendedLifetime(rig) {}
    }

    /// A remounted view of the same pane takes the keyboard before the old view's disappear arrives: the old one going away
    /// must not clear the mark of the new one.
    @Test func oldViewDisappearingAfterTheNewOneFocusedKeepsFocus() async throws {
        let (rig, _, store, _, b) = try await splitWindow()
        let old = UUID(), new = UUID()
        store.paneDidChangeFocus(b, focused: true, view: old)
        store.paneDidChangeFocus(b, focused: true, view: new)
        store.paneViewDisappeared(b, view: old)
        #expect(store.hasFocus)
        store.paneViewDisappeared(b, view: new)
        #expect(!store.hasFocus)
        withExtendedLifetime(rig) {}
    }

    @Test func splittingTheFocusedPaneLeavesHasFocusMatchingTheKeyboard() async throws {
        let (rig, window, store, spawner) = try await shellWindow()
        let a = try focusedPane(rig)
        try window.click(window.element(identifier: "terminal-pane-\(a.uuidString)"))
        await pump(window)
        store.splitActive(axis: .vertical)
        await pump(window, 15)
        let before = spawner.spawned.reduce(0) { $0 + $1.written.count }
        window.typeText("k")
        await pump(window)
        // Whatever holds the keyboard, `hasFocus` agrees: true only while a terminal pane has it (the key reached a shell).
        let terminalHasKeys = spawner.spawned.reduce(0) { $0 + $1.written.count } > before
        #expect(store.hasFocus == terminalHasKeys, "hasFocus=\(store.hasFocus) keyReachedAShell=\(terminalHasKeys)")
        withExtendedLifetime(rig) {}
    }

    @Test func blurringTheNonFocusedPaneKeepsFocus() async throws {
        let (rig, window, store, a, b) = try await splitWindow()
        focusPane(store, b)
        await pump(window)
        #expect(store.hasFocus)
        store.paneDidChangeFocus(a, focused: false)
        #expect(store.hasFocus, "A is not the focused pane")
        store.paneDidChangeFocus(b, focused: false)
        #expect(!store.hasFocus)
        withExtendedLifetime(rig) {}
    }

    @Test func focusSetsNothingOnKeys() async throws {
        let (rig, window, store, _, _) = try await splitWindow()
        try await clickEditor(rig, window)
        #expect(!store.hasFocus)
        for _ in 0..<5 { window.typeText("a"); window.tick() }
        await pump(window)
        #expect(!store.hasFocus)
        withExtendedLifetime(rig) {}
    }

    @Test func hiddenPanelHasNoFocus() async throws {
        let (rig, window, store, _, b) = try await splitWindow()
        focusPane(store, b)
        await pump(window)
        #expect(store.hasFocus)
        rig.workspace.toggleTerminal()
        await pump(window)
        #expect(!store.hasFocus)
        withExtendedLifetime(rig) {}
    }

    @Test func focusChangeCostsOneRerunAndNoElementRequests() async throws {
        let (rig, window, store, a, b) = try await splitWindow()
        focusPane(store, a)
        await pump(window)
        let before = BodyProbe.count("TerminalPaneView")
        focusPane(store, b)
        await pump(window, 4)
        #expect(BodyProbe.count("TerminalPaneView") - before <= 2, "A and B each at most once")
        window.resetFrameWork()
        for _ in 0..<10 { window.tick() }
        #expect(window.frameWork.allSatisfy { $0.elementRequests == 0 }, "\(window.frameWork.map(\.elementRequests))")
        #expect(store.hasFocus)
        withExtendedLifetime(rig) {}
    }

    // MARK: UX pass X1 (2026-12-05)

    private func spawnedPtys(_ spawner: ScriptedPtySpawner, _ n: Int, _ window: TestWindow) async -> [ScriptedPty] {
        for _ in 0..<40 where spawner.spawned.count < n { await pump(window, 1) }
        return spawner.spawned
    }

    /// #3: a split gives the new pane the keyboard (hasFocus) and the next keystrokes reach its shell.
    @Test func splitPaneTakesKeyboardFocusAndReceivesKeys() async throws {
        let (rig, window, store, spawner) = try await shellWindow()
        let a = try focusedPane(rig)
        try window.click(window.element(identifier: "terminal-pane-\(a.uuidString)"))
        await pump(window)
        store.splitActive(axis: .horizontal)
        await pump(window, 15)
        let b = try focusedPane(rig)
        #expect(a != b)
        #expect(store.hasFocus, "the new pane holds the keyboard")
        let ptys = await spawnedPtys(spawner, 2, window)
        #expect(ptys.count == 2)
        window.typeText("q")
        await pump(window)
        #expect(ptys.last?.written.contains(UInt8(ascii: "q")) == true, "the new pane's shell got the key")
        #expect(ptys.first?.written.contains(UInt8(ascii: "q")) != true)
        withExtendedLifetime(rig) {}
    }

    /// #1: ⌘W in a split closes only the focused pane; the sibling's shell lives and takes focus.
    @Test func commandWInASplitClosesOnlyTheFocusedPane() async throws {
        let (rig, window, store, spawner) = try await shellWindow()
        let a = try focusedPane(rig)
        store.splitActive(axis: .horizontal)
        await pump(window, 15)
        let ptys = await spawnedPtys(spawner, 2, window)
        #expect(ptys.count == 2)
        store.hasFocus = true
        testCenter(for: rig.workspace).registry.run(id: "tab.close")
        await pump(window, 15)
        #expect(rig.workspace.terminalLayout.tabs.count == 1, "the tab stays")
        #expect(rig.workspace.terminalLayout.active?.tree.paneIDs == [a])
        #expect(try focusedPane(rig) == a)
        #expect(!ptys[1].signals.isEmpty || ptys[1].closed, "the closed pane's shell was ended")
        #expect(ptys[0].signals.isEmpty && !ptys[0].closed, "the sibling shell is alive")
        #expect(store.hasFocus, "focus moved to the sibling")
        // The last pane closes the tab.
        testCenter(for: rig.workspace).registry.run(id: "tab.close")
        await pump(window, 5)
        #expect(rig.workspace.terminalLayout.tabs.isEmpty)
        withExtendedLifetime(rig) {}
    }

    /// The terminal grid sits inside a small inner padding (6 pt horizontally, 4 pt vertically); the pty size follows it.
    @Test func terminalHasInnerPadding() async throws {
        let (rig, window, store, spawner) = try await shellWindow()
        await pump(window)
        let pane = try focusedPane(rig)
        let outer = try window.element(identifier: "terminal-pane-\(pane.uuidString)").frame
        let title = store.title(of: pane)
        let candidates = try window.elements { $0.label == title && $0.frame.minY >= outer.minY && $0.frame.maxY <= outer.maxY }
        let inner = try #require(candidates.max { ($0.frame.maxX - $0.frame.minX) < ($1.frame.maxX - $1.frame.minX) }).frame
        #expect((inner.minX - outer.minX).value >= 5.5 && (outer.maxX - inner.maxX).value >= 5.5, "horizontal padding")
        #expect((inner.minY - outer.minY).value >= 3.5 && (outer.maxY - inner.maxY).value >= 3.5, "vertical padding")
        // Columns and rows come from the padded area: at 13 pt mono a cell is well over 6 pt wide, so the grid is narrower
        // than the outer width allows by at least the padding.
        let size = try #require(spawner.spawned[0].resizes.last)
        #expect(Float(size.cols) * 4 <= (outer.maxX - outer.minX).value - 12, "cols fit the padded width")
        withExtendedLifetime(rig) {}
    }

    /// A theme change must not rebuild the terminal view: MetalUI clears the whole surface itself when the palette background
    /// changes (MetalUI #509), so the identity depends on the source only. A new source (a restart) is a new identity.
    /// MetalUI's `Statistics.clears` is internal to MetalUITerminalUI, so the clear itself cannot be asserted from here.
    @Test func terminalViewKeepsItsIdentityWhenTheThemeChanges() async throws {
        let (rig, window, store, _) = try await shellWindow()
        await pump(window)
        let pane = try focusedPane(rig)
        let source = try #require(store.snapshotSource(of: pane))
        let id = "terminal-pane-\(pane.uuidString)"
        #expect(exists(window, id))
        let before = TerminalPaneView.viewIdentity(source: source)
        let library = ThemeLibrary(builtIns: BuiltInThemes.all)
        for themeID in ["alloy-light", "dracula"] {
            let theme = try #require(library.resolve(themeID))
            _ = TerminalAppearance.make(colors: theme.colors, appearance: theme.appearance, settings: TerminalSettings())
            #expect(TerminalPaneView.viewIdentity(source: source) == before, "\(themeID) keeps the identity")
        }
        #expect(exists(window, id))
        withExtendedLifetime((rig, store)) {}
    }

    private final class ThemeHolder { var controller: ThemeController? }

    /// A theme change clears the terminal's whole surface (MetalUI #509), and a frame without one does not. The theme is changed
    /// the way Settings does it (`ThemeController.choose`), the terminal view keeps its identity, and MetalUI's render
    /// statistics count the clears. Differences only: the first frame of a test window runs with surface draws off.
    @Test func aThemeChangeClearsTheTerminalSurface() async throws {
        let rig = Rig()
        await rig.workspace.restoreUIState()
        rig.workspace.setMode(.code)
        let spawner = ScriptedPtySpawner()
        let store = TerminalPanelStore(workspace: rig.workspace, spawner: spawner, environment: ["SHELL": "/bin/sh"])
        rig.workspace.showTerminalWithoutFocus()
        let holder = ThemeHolder()
        let window = try TestWindow(size: Size(width: Pixels(1200), height: Pixels(800)),
                                    options: .init(accessibilityClientActive: true)) {
            rootView(workspace: rig.workspace, themes: holder.controller, center: testCenter(for: rig.workspace), terminal: store)
        }
        let themes = ThemeController(workspace: rig.workspace, host: window.testApp.app, watcher: nil)
        holder.controller = themes
        window.runsSurfaceDraws = true   // the statistics count real surface draws; the first frame (already spent) has them off
        defer { themes.stop() }
        try themes.choose(mode: .single, theme: "dracula")
        for _ in 0..<5 { window.tick() }
        let pty = try #require(await spawnedPtys(spawner, 1, window).first)
        pty.feed(Array("hello\r\nworld\r\n".utf8))
        await pump(window)
        let pane = try focusedPane(rig)
        let source = try #require(store.snapshotSource(of: pane))
        let identity = TerminalPaneView.viewIdentity(source: source)
        // The tab strip carries the same label; the terminal is the one inside the pane's frame.
        let paneFrame = try window.element(identifier: "terminal-pane-\(pane.uuidString)").frame
        let candidates = try window.elements { $0.label == store.title(of: pane) && paneFrame.contains($0.frame.origin) }
        let node = try #require(candidates.first, "the terminal's accessibility node").id
        #expect(candidates.count == 1, "one terminal node in the pane, saw \(candidates.map { "\($0.role)" })")

        func stats() -> TerminalRenderStatistics? { TerminalView.renderStatistics(of: node) }
        var drawn = false
        for _ in 0..<40 where !drawn {
            await pump(window, 1)
            drawn = (stats()?.draws ?? 0) > 0
        }
        #expect(drawn, "the terminal drew")
        func clears() throws -> Int { try #require(stats()).clears }

        // No theme change: another frame and more output clear nothing.
        let steady = try clears()
        pty.feed(Array("more\r\n".utf8))
        await pump(window, 5)
        #expect(try clears() == steady, "no theme change, no clear")

        for (themeID, name) in [("alloy-light", "Alloy Light"), ("dracula", "Dracula")] {
            let before = try clears()
            try themes.choose(mode: .single, theme: themeID)
            await pump(window, 5)
            #expect(try clears() - before == 1, "switching to \(name) clears the surface once")
            let now = try #require(store.snapshotSource(of: pane))
            #expect(TerminalPaneView.viewIdentity(source: now) == identity, "\(name) keeps the view identity")
            #expect(spawner.spawned.count == 1)
        }
        withExtendedLifetime((rig, store)) {}
    }

    /// Hiding the terminal pane and showing it again remounts the view over the same source. The earlier view had already
    /// consumed the emulator's dirty rows, so without MetalUI's `bind()` asking for a full frame (MetalUI #506) the new
    /// view's first draw had empty damagedRows and painted nothing until the shell printed again.
    @Test func aRemountedTerminalStillShowsItsOutputWithNoNewBytes() async throws {
        let (rig, window, store, spawner) = try await shellWindow()
        let pty = try #require(await spawnedPtys(spawner, 1, window).first)
        let pane = try focusedPane(rig)
        let id = "terminal-pane-\(pane.uuidString)"
        /// What the mounted view has drawn: its accessibility text area, re-read after each frame.
        func drawnText() -> String {
            window.window.setNeedsRedraw()
            window.tick(); window.advance(by: 0.05)
            return ((try? window.elements(role: .textArea)) ?? []).compactMap(\.value).joined(separator: "\n")
        }
        func toggleAndWait(mounted: Bool) async {
            rig.workspace.toggleTerminal()
            for _ in 0..<200 where exists(window, id) != mounted { await pump(window, 1) }
        }
        // Surface draws run only from here, so the view that draws first is the one mounted after this toggle.
        window.runsSurfaceDraws = true
        await toggleAndWait(mounted: false)
        await toggleAndWait(mounted: true)
        #expect(exists(window, id))

        pty.feed(Array("hello-alloy\r\n".utf8))
        for _ in 0..<200 where !drawnText().contains("hello-alloy") { await pump(window, 1) }
        #expect(drawnText().contains("hello-alloy"), "the first view draws the output: \(drawnText().debugDescription)")

        await toggleAndWait(mounted: false)
        #expect(!exists(window, id), "hiding unmounts the view")
        await toggleAndWait(mounted: true)
        #expect(exists(window, id), "showing mounts a new view over the same source")
        for _ in 0..<200 where !drawnText().contains("hello-alloy") { await pump(window, 1) }
        #expect(drawnText().contains("hello-alloy"), "the remounted view paints the old output with no new bytes: \(drawnText().debugDescription)")
        withExtendedLifetime((rig, store)) {}
    }
}
