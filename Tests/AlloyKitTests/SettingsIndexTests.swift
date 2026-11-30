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
