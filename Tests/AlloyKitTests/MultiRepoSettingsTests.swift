import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import Testing

@MainActor
@Suite struct MultiRepoSettingsTests {
    @Test func aSettingsChangeInOneRepoReachesTheOthers() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        await multi.model.show(a)
        var s = b.workspace.settings
        s.followEdits.toggle()
        try b.workspace.updateSettings(s)
        #expect(a.workspace.settings == b.workspace.settings)
        #expect(a.workspace.settings.followEdits == s.followEdits)
        #expect(AlloySettings.load(appSupport: b.workspace.appSupport) == b.workspace.settings)
        for ws in multi.rigs.map(\.workspace) { await ws.stopAll() }
    }

    @Test func aSliderDragSavedWithPersistSettingsReachesTheOthers() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        await multi.model.show(a)
        var s = a.workspace.settings
        s.followEdits.toggle()
        try a.workspace.updateSettings(s, persist: false)
        #expect(b.workspace.settings != a.workspace.settings, "a drag step stays in its own repo")
        try a.workspace.persistSettings()
        #expect(b.workspace.settings == a.workspace.settings)
        #expect(AlloySettings.load(appSupport: a.workspace.appSupport) == a.workspace.settings)
        for ws in multi.rigs.map(\.workspace) { await ws.stopAll() }
    }

    @Test func fanOutTargetsDoNotWrite() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        await multi.model.show(a)
        let before = a.workspace.settingsSaveCount
        var s = b.workspace.settings
        s.followEdits.toggle()
        try b.workspace.updateSettings(s)
        #expect(a.workspace.settings == s)
        #expect(a.workspace.settingsSaveCount == before)
        for ws in multi.rigs.map(\.workspace) { await ws.stopAll() }
    }

    @Test func settingsWrittenThroughTheBoundWorkspaceKeepTheRepoList() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        await multi.model.show(a)
        var s = a.workspace.settings
        s.openProjects = ["/home/me/one", "/home/me/two"]
        try a.workspace.updateSettings(s)
        await multi.model.show(b)
        let themes = ThemeController(workspace: b.workspace, host: PluginRig.Host(), watcher: nil)
        themes.stop()
        try themes.choose(mode: .single, theme: "nord")
        let saved = AlloySettings.load(appSupport: b.workspace.appSupport)
        #expect(saved.openProjects == ["/home/me/one", "/home/me/two"])
        #expect(saved.theme == "nord")
        #expect(a.workspace.settings == b.workspace.settings)
        #expect(b.workspace.settings.openProjects == saved.openProjects)
        for ws in multi.rigs.map(\.workspace) { await ws.stopAll() }
    }

    @Test func commandsActOnTheCurrentRepoAfterASwitch() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        let center = testCenter(for: multi.model)
        await multi.model.show(a)
        center.bind(a.workspace)   // the entry point binds the first repo; a switch must move it
        await multi.model.show(b)
        let (beforeA, beforeB) = (a.workspace.sessions.count, b.workspace.sessions.count)
        #expect(center.registry.run(id: "session.new"))
        for _ in 0..<100 where b.workspace.sessions.count == beforeB { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(b.workspace.sessions.count == beforeB + 1)
        #expect(a.workspace.sessions.count == beforeA)
        for ws in multi.rigs.map(\.workspace) { await ws.stopAll() }
    }

    @Test func switchingTenTimesInstallsPluginHooksOnce() async throws {
        let multi = MultiRepo(2)
        let (a, b) = (multi.repos[0], multi.repos[1])
        let center = testCenter(for: multi.model)
        let plugins = PluginRig(rig: multi.rigs[0], center: center)
        await multi.model.show(a)
        await multi.model.show(b)
        let first = (a.workspace.stopHookCount, b.workspace.stopHookCount)
        for i in 0..<10 { await multi.model.show(i.isMultiple(of: 2) ? a : b) }
        await multi.model.show(b)
        #expect((a.workspace.stopHookCount, b.workspace.stopHookCount) == first)
        #expect(plugins.coordinator.workspace === b.workspace)

        let before = plugins.coordinator.sessionEventsReceived
        a.workspace.onSessionEvent?(.ended(sessionID: UUID(), agent: "x"))
        #expect(plugins.coordinator.sessionEventsReceived == before, "a background repo's event is ignored")
        b.workspace.onSessionEvent?(.ended(sessionID: UUID(), agent: "x"))
        #expect(plugins.coordinator.sessionEventsReceived == before + 1)
        for ws in multi.rigs.map(\.workspace) { await ws.stopAll() }
    }
}
