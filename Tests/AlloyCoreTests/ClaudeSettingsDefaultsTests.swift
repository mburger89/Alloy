@testable import AlloyCore
import Foundation
import Testing

@Suite struct ClaudeSettingsDefaultsTests {
    private let home = URL(fileURLWithPath: "/home/me", isDirectory: true)
    private let project = URL(fileURLWithPath: "/home/me/work/app", isDirectory: true)

    private func resolve(_ files: [String: String]) -> ClaudeSettingsDefaults {
        ClaudeSettingsDefaults.resolve(home: home, projectRoot: project) { files[$0.path].map { Data($0.utf8) } }
    }

    @Test func userSettingsGiveModelAndMode() {
        let d = resolve(["/home/me/.claude/settings.json": #"{"model":"opus","permissions":{"defaultMode":"auto"}}"#])
        #expect(d == ClaudeSettingsDefaults(model: "opus", permissionMode: "auto"))
    }

    @Test func projectFilesOverrideUserAndLocalOverridesProject() {
        let d = resolve([
            "/home/me/.claude/settings.json": #"{"model":"opus","permissions":{"defaultMode":"auto"}}"#,
            "/home/me/work/app/.claude/settings.json": #"{"model":"sonnet"}"#,
            "/home/me/work/app/.claude/settings.local.json": #"{"permissions":{"defaultMode":"plan"}}"#,
        ])
        #expect(d == ClaudeSettingsDefaults(model: "sonnet", permissionMode: "plan"))
    }

    @Test func missingBrokenOrUnknownGiveNothing() {
        #expect(resolve([:]) == .none)
        #expect(resolve(["/home/me/.claude/settings.json": "{nope"]) == .none)
        #expect(resolve(["/home/me/.claude/settings.json": #"{"permissions":{"defaultMode":"bypassPermissions"}}"#]) == .none)
    }
}
