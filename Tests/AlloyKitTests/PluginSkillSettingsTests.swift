@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Every test injects a temporary home; none may touch the real `~/.claude`.
@MainActor
@Suite struct PluginSkillSettingsTests {
    private struct Setup {
        let p: PluginRig
        let window: TestWindow
        let source: URL
        let claude: ThemeSkillInstaller
        let shared: ThemeSkillInstaller
    }

    /// A source folder with a SKILL.md and an executable template script.
    private func makeSource(_ p: PluginRig) throws -> URL {
        let source = p.rig.root.appendingPathComponent("skill-source")
        let bin = source.appendingPathComponent("templates/x/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try "---\nname: alloy-plugin\n---\n".write(to: source.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let script = bin.appendingPathComponent("agent")
        try "#!/bin/sh\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return source
    }

    private func setup(installers: Bool = true,
                       prepare: (ThemeSkillInstaller, ThemeSkillInstaller, URL) throws -> Void = { _, _, _ in }) async throws -> Setup {
        let p = PluginRig()
        let home = p.rig.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let claude = ThemeSkillInstaller(home: home, skillName: "alloy-plugin")
        let shared = ThemeSkillInstaller(home: home, target: .sharedAgents, skillName: "alloy-plugin")
        let source = try makeSource(p)
        if installers {
            p.coordinator.skillInstallers = [.claudeCode: claude, .sharedAgents: shared]
            p.coordinator.skillSource = source
        }
        try prepare(claude, shared, source)
        testCenter(for: p.rig.workspace).plugins = p.coordinator
        let main = try alloyWindow(p.rig.workspace)
        let settings = try main.openSettingsFromMenu()
        try await settings.runUntil { (try? settings.element(identifier: "settings.plugins")) != nil }
        return Setup(p: p, window: settings, source: source, claude: claude, shared: shared)
    }

    private func label(_ t: Setup) async throws -> String {
        try await t.window.runUntil { (try? t.window.element(identifier: "settings.plugins.install-skill")) != nil }
        return try t.window.element(identifier: "settings.plugins.install-skill").label ?? ""
    }

    private func wait(_ t: Setup, label expected: String) async throws {
        try await t.window.runUntil { (try? t.window.element(identifier: "settings.plugins.install-skill"))?.label == expected }
    }

    @Test func withoutInstallersThereIsNoButton() async throws {
        let t = try await setup(installers: false)
        for _ in 0..<10 { t.window.tick() }
        #expect((try? t.window.element(identifier: "settings.plugins.install-skill")) == nil)
    }

    @Test func notInstalledInstallsBothTargetsWithExecutableTemplates() async throws {
        let t = try await setup()
        #expect(try await label(t) == "Install plugin skill")
        let hint = try t.window.element(identifier: "settings.plugins.skill-hint")
        #expect((hint.value ?? hint.label) == "Lets your agents build Alloy plugins with you.")
        #expect(t.claude.status(sourceFolder: t.source) == .notInstalled)
        try t.window.click(t.window.element(identifier: "settings.plugins.install-skill"))
        try await wait(t, label: "Plugin skill installed")
        #expect(t.claude.status(sourceFolder: t.source) == .current)
        #expect(t.shared.status(sourceFolder: t.source) == .current)
        #expect(t.claude.directory.path.hasPrefix(t.p.rig.root.path))
        for installer in [t.claude, t.shared] {
            let script = installer.directory.appendingPathComponent("templates/x/bin/agent")
            #expect(FileManager.default.isExecutableFile(atPath: script.path))
        }
    }

    @Test func currentShowsDisabledInstalled() async throws {
        let t = try await setup(prepare: { claude, shared, source in
            try claude.install(sourceFolder: source)
            try shared.install(sourceFolder: source)
        })
        #expect(try await label(t) == "Plugin skill installed")
        #expect(try !t.window.element(identifier: "settings.plugins.install-skill").isEnabled)
    }

    @Test func differentAsksBeforeReplacing() async throws {
        var skill: URL?
        let t = try await setup(prepare: { claude, shared, source in
            try claude.install(sourceFolder: source)
            try shared.install(sourceFolder: source)
            let file = claude.directory.appendingPathComponent("SKILL.md")
            skill = file
            try "my edits".write(to: file, atomically: true, encoding: .utf8)
        })
        #expect(try await label(t) == "Update plugin skill\u{2026}")
        try t.window.click(t.window.element(identifier: "settings.plugins.install-skill"))
        try await t.window.runUntil { (try? t.window.element(identifier: "settings.plugins.skill-confirm")) != nil }
        let confirm = try t.window.element(identifier: "settings.plugins.skill-confirm")
        #expect((confirm.value ?? confirm.label) == "Replace the copy in your skills folder? Changes made to it will be lost.")
        try t.window.click(t.window.element(identifier: "settings.plugins.skill-cancel"))
        try await t.window.runUntil { (try? t.window.element(identifier: "settings.plugins.skill-confirm")) == nil }
        #expect(try String(contentsOf: try #require(skill), encoding: .utf8) == "my edits")

        try t.window.click(t.window.element(identifier: "settings.plugins.install-skill"))
        try await t.window.runUntil { (try? t.window.element(identifier: "settings.plugins.skill-replace")) != nil }
        try t.window.click(t.window.element(identifier: "settings.plugins.skill-replace"))
        try await wait(t, label: "Plugin skill installed")
        #expect(t.claude.status(sourceFolder: t.source) == .current)
    }

    @Test func failureShowsInlineError() async throws {
        let t = try await setup()
        _ = try await label(t)
        // A file where the directory should go makes the install fail.
        let blocker = t.claude.directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: blocker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "x".write(to: blocker, atomically: true, encoding: .utf8)
        try t.window.click(t.window.element(identifier: "settings.plugins.install-skill"))
        try await t.window.runUntil { (try? t.window.element(identifier: "settings.plugins.skill-error")) != nil }
        let error = try t.window.element(identifier: "settings.plugins.skill-error")
        #expect((error.value ?? error.label ?? "").hasPrefix("Could not install the plugin skill: "))
    }
}
