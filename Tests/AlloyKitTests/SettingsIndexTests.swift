@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The Settings page's sections and the index on its right.
@MainActor
@Suite struct SettingsIndexTests {
    private func page(width: Float = 720, height: Float = 820, themes: ThemeController? = nil, center: CommandCenter? = nil,
                      _ rig: Rig) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(height))) {
            settingsWindowElement(SettingsWindowRoot(workspace: rig.workspace, themes: themes, center: center, close: {}, gone: {}))
        }
        window.tick(); window.tick()
        return window
    }

    /// The index entries, top to bottom.
    private func entries(_ window: TestWindow) throws -> [String] {
        try window.elements(where: { $0.identifier?.hasPrefix("settings-index-") == true })
            .sorted { $0.frame.minY < $1.frame.minY }
            .compactMap { $0.label ?? $0.value }
    }

    private func headingTops(_ window: TestWindow) throws -> [String: Pixels] {
        var tops: [String: Pixels] = [:]
        for section in SettingsSection.allCases {
            if let e = try? window.element(identifier: SettingsSectionHeader.identifier(section)) { tops[section.title] = e.frame.minY }
        }
        return tops
    }

    @Test func indexListsExactlyThePresentSectionsInOrder() throws {
        let rig = Rig()
        let window = try page(rig)
        let expected = SettingsSection.present(themes: false, updates: false, languageServers: false, plugins: false, keyboard: false)
        #expect(expected.map(\.title) == ["Claude", "Editor", "Shared knowledge", "Search", "Agents", "Terminal", "Git"])
        #expect(try entries(window) == expected.map(\.title))
        // Every entry has its header on the page, in the same order.
        let tops = try headingTops(window)
        #expect(tops.keys.sorted() == expected.map(\.title).sorted())
        #expect(expected.compactMap { tops[$0.title] } == expected.compactMap { tops[$0.title] }.sorted())
    }

    @Test func conditionalSectionsAppearWhenTheirModelIsPresent() throws {
        let rig = Rig()
        let window = try page(center: CommandCenter(launcher: LauncherModel(workspace: rig.workspace)), rig)
        let titles = try entries(window)
        #expect(titles.last == "Keyboard")
        #expect(titles == SettingsSection.present(themes: false, updates: false, languageServers: false, plugins: false,
                                                  keyboard: true).map(\.title))
        #expect(SettingsSection.present(themes: true, updates: true, languageServers: true, plugins: true, keyboard: true)
            == SettingsSection.allCases)
    }

    @Test func clickingAnEntryScrollsItsSectionToTheTop() async throws {
        let rig = Rig()
        let window = try page(height: 500, rig)
        let before = try #require(try headingTops(window)["Agents"])
        let viewTop = try window.element(identifier: "settings-view").frame.minY
        #expect(before > viewTop + 400, "Agents starts below the fold")
        try window.click(window.element(identifier: "settings-index-agents"))
        for _ in 0..<6 { window.tick() }
        let after = try #require(try headingTops(window)["Agents"])
        #expect(after < before)
        #expect(after - viewTop <= 4, "the header itself sits at the top of the page")
        // The index followed the scroll.
        let agents = try window.element(identifier: "settings-index-agents")
        #expect(agents.isSelected)
    }

    @Test func scrollingHighlightsTheSectionAtTheTop() async throws {
        let rig = Rig()
        let window = try page(height: 500, rig)
        #expect(try highlighted(window) == "claude")
        let viewTop = try window.element(identifier: "settings-view").frame.minY
        try window.scroll(window.element(identifier: "settings-view"), byDeltaX: 0, deltaY: -700)
        for _ in 0..<4 { window.tick() }
        // MetalUI's rule with a `.top` anchor: the section whose header top is nearest the page's top edge
        // (distance |top - viewTop|; the first, i.e. the earlier section, on a tie).
        let tops = try headingTops(window)
        let present = SettingsSection.present(themes: false, updates: false, languageServers: false, plugins: false, keyboard: false)
        var expected: SettingsSection?
        var best = Float.infinity
        for section in present {
            guard let top = tops[section.title] else { continue }
            let distance = abs(top.value - viewTop.value)
            if distance < best { expected = section; best = distance }
        }
        let name = try #require(expected)
        #expect(name != .claude, "the wheel moved the page")
        #expect(try highlighted(window) == name.slug)
    }

    /// The last sections cannot reach the top; the clicked entry stays lit anyway.
    @Test func clickingTheLastEntriesKeepsThemHighlighted() async throws {
        let rig = Rig()
        let window = try page(center: CommandCenter(launcher: LauncherModel(workspace: rig.workspace)), rig)
        for slug in ["keyboard", "git", "terminal"] {
            try window.click(window.element(identifier: "settings-index-\(slug)"))
            for _ in 0..<6 { window.tick() }
            #expect(try highlighted(window) == slug, "\(slug)")
        }
    }

    /// The section whose header top is nearest the page's top edge (MetalUI's rule with a `.top` anchor).
    private func sectionAtTop(_ window: TestWindow) throws -> SettingsSection {
        let viewTop = try window.element(identifier: "settings-view").frame.minY
        let tops = try headingTops(window)
        let present = SettingsSection.present(themes: false, updates: false, languageServers: false, plugins: false, keyboard: false)
        var expected: SettingsSection?
        var best = Float.infinity
        for section in present {
            guard let top = tops[section.title] else { continue }
            let distance = abs(top.value - viewTop.value)
            if distance < best { expected = section; best = distance }
        }
        return try #require(expected)
    }

    /// The scroller's geometry: how far it scrolls at most, from a page sent to the end.
    private func maxOffset(height: Float) throws -> Float {
        let rig = Rig()
        let window = try page(height: height, rig)
        let before = try #require(try headingTops(window)["Claude"])
        try window.scroll(window.element(identifier: "settings-view"), byDeltaX: 0, deltaY: -100_000)
        for _ in 0..<4 { window.tick() }
        let after = try #require(try headingTops(window)["Claude"])
        return (before - after).value
    }

    /// A click pins the entry; dragging the scrollbar thumb afterwards hands the highlight back to the section at the top.
    @Test func draggingTheThumbAfterAClickReleasesTheClickedEntry() async throws {
        let height: Float = 500
        let maxScroll = try maxOffset(height: height)
        let rig = Rig()
        let window = try page(height: height, rig)
        let view = try window.element(identifier: "settings-view").frame
        let top = Float(view.minY.value)
        let before = try #require(try headingTops(window)["Agents"])
        // A zero wheel is no notch but lights the scrollbar (a press only finds a shown thumb); do it before the click, which pins.
        try window.scroll(window.element(identifier: "settings-view"), byDeltaX: 0, deltaY: 0)
        try window.click(window.element(identifier: "settings-index-agents"))
        for _ in 0..<6 { window.tick() }
        #expect(try highlighted(window) == "agents")
        let offset = (before - (try #require(try headingTops(window)["Agents"]))).value
        // The thumb: its length is the viewport's share of the content, its top the offset's share of the track.
        let viewport = Float(view.maxY.value) - top
        let content = maxScroll + viewport
        let thumbTop = top + offset / content * viewport
        let thumbMid = thumbTop + viewport * viewport / content / 2
        let x = Float(view.maxX.value) - SettingsView.indexWidth - 3
        window.drag(from: Point(x: Pixels(x), y: Pixels(thumbMid)), to: Point(x: Pixels(x), y: Pixels(top + 2)))
        for _ in 0..<4 { window.tick() }
        let name = try sectionAtTop(window)
        #expect(name != .agents, "the drag moved the page")
        #expect(try highlighted(window) == name.slug)
    }

    /// A press on the scrollbar track pages the scroller: the highlight follows the section at the top, not the clicked entry.
    @Test func pressingTheTrackAfterAClickReleasesTheClickedEntry() async throws {
        let rig = Rig()
        let window = try page(height: 500, rig)
        let view = try window.element(identifier: "settings-view").frame
        // A zero wheel is no notch but lights the scrollbar (a press only finds a shown thumb); do it before the click, which pins.
        try window.scroll(window.element(identifier: "settings-view"), byDeltaX: 0, deltaY: 0)
        try window.click(window.element(identifier: "settings-index-agents"))
        for _ in 0..<6 { window.tick() }
        #expect(try highlighted(window) == "agents")
        let x = Float(view.maxX.value) - SettingsView.indexWidth - 3
        // The thumb sits mid-track; the very top of the track is above it.
        window.click(at: Point(x: Pixels(x), y: Pixels(Float(view.minY.value) + 2)))
        for _ in 0..<4 { window.tick() }
        let name = try sectionAtTop(window)
        #expect(name != .agents, "the press paged the scroller")
        #expect(try highlighted(window) == name.slug)
    }

    /// The wheel hands the highlight back too (a notch is a user phase).
    @Test func wheelAfterAClickReleasesTheClickedEntry() async throws {
        let rig = Rig()
        let window = try page(height: 500, rig)
        try window.click(window.element(identifier: "settings-index-agents"))
        for _ in 0..<6 { window.tick() }
        #expect(try highlighted(window) == "agents")
        try window.scroll(window.element(identifier: "settings-view"), byDeltaX: 0, deltaY: 300)
        for _ in 0..<4 { window.tick() }
        let name = try sectionAtTop(window)
        #expect(name != .agents, "the wheel moved the page")
        #expect(try highlighted(window) == name.slug)
    }

    @Test func pathToClaudeKeepsItsCaption() throws {
        let rig = Rig()
        let window = try page(rig)
        let labelled = try window.elements(where: { $0.label == "Path to claude" || $0.value == "Path to claude" })
        #expect(!labelled.isEmpty)
    }

    /// No section draws a title of its own beside the shared header: each title is on the page once (its header) plus
    /// its index entry.
    @Test func noSectionDrawsItsOwnTitle() throws {
        let rig = Rig()
        let window = try page(center: CommandCenter(launcher: LauncherModel(workspace: rig.workspace)), rig)
        for section in SettingsSection.allCases where (try? window.element(identifier: SettingsSectionHeader.identifier(section))) != nil {
            let all = try window.elements(where: { $0.label == section.title || $0.value == section.title })
            let ids = all.map { $0.identifier ?? "-" }
            #expect(all.filter { $0.role == .staticText }.count == 1, "\(section.title): \(ids)")
        }
    }

    @Test func narrowWindowNeverDrawsTheIndexEvenOnItsFirstFrame() throws {
        let rig = Rig()
        let window = try TestWindow(size: Size(width: Pixels(520), height: Pixels(820))) {
            settingsWindowElement(SettingsWindowRoot(workspace: rig.workspace, themes: nil, close: {}, gone: {}))
        }
        #expect((try? window.element(identifier: "settings-index")) == nil)
    }

    /// The entry the page marks as active (selected, and drawn in the accent colour).
    private func highlighted(_ window: TestWindow) throws -> String? {
        let entries = try window.elements(where: { $0.identifier?.hasPrefix("settings-index-") == true && $0.isSelected })
        return entries.first?.identifier.map { String($0.dropFirst("settings-index-".count)) }
    }

    @Test func indexHidesBelowTheWidthThreshold() throws {
        let rig = Rig()
        let narrow = try page(width: 520, rig)
        #expect((try? narrow.element(identifier: "settings-index")) == nil)
        _ = try narrow.element(identifier: "settings-claude-path")
        let minimum = try page(width: Float(SettingsWindowController.minimumSize.width.value), rig)
        #expect((try? minimum.element(identifier: "settings-index")) == nil)
        let wide = try page(width: 720, rig)
        let index = try wide.element(identifier: "settings-index").frame
        #expect(index.maxX - index.minX >= 100)
        narrow.resize(to: Size(width: Pixels(720), height: Pixels(820)))
        _ = try narrow.element(identifier: "settings-index")
        wide.resize(to: Size(width: Pixels(500), height: Pixels(820)))
        #expect((try? wide.element(identifier: "settings-index")) == nil)
    }

    @Test func defaultWindowIsWideEnoughForTheIndex() {
        #expect(SettingsWindowController.windowSize.width == Pixels(720))
        #expect(Double(SettingsWindowController.windowSize.width.value) >= SettingsView.indexMinimumWidth)
    }
}
