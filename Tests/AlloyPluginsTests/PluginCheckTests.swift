import Foundation
import Testing
@testable import AlloyPlugins

@Suite struct PluginCheckTests {
    private let tmp = PluginTestFolder()

    private func manifest(_ extra: String = "", permissions: String = "[]") -> String {
        """
        {"id":"dev.example.check","name":"Check","version":"1.0.0","permissions":\(permissions)\(extra.isEmpty ? "" : ",")\(extra)}
        """
    }

    @Test func okFolderPrintsOk() {
        let dir = tmp.plugin("dev.example.check", manifest: manifest())
        let report = PluginCheck.run(folder: dir, pathDirs: [])
        #expect(report.ok && report.warnings.isEmpty)
        #expect(PluginCheck.render(report, json: false) == "ok: dev.example.check 1.0.0")
    }

    @Test func badManifestPrintsOneErrorAndFailed() {
        let dir = tmp.plugin("dev.example.check", manifest: #"{"id":"dev.example.check","bogus":1}"#)
        let report = PluginCheck.run(folder: dir, pathDirs: [])
        #expect(!report.ok && report.errors == ["Unknown key \"bogus\""])
        #expect(PluginCheck.render(report, json: false)
                == "error: Unknown key \"bogus\"\nFix it and run plugin check again.\nfailed")
    }

    @Test func workCopyNamedDifferentlyIsOk() {
        let dir = tmp.plugin("my-work-copy", manifest: manifest())
        #expect(PluginCheck.run(folder: dir, pathDirs: []).ok)
    }

    @Test func missingAgentFileWarns() {
        let extra = #""contributes":{"agents":[{"id":"a","name":"A","command":"bin/agent"}]}"#
        let dir = tmp.plugin("dev.example.check", manifest: manifest(extra, permissions: #"["process.spawn"]"#))
        #expect(PluginCheck.run(folder: dir, pathDirs: []).warnings == ["bin/agent does not exist"])
        tmp.file("bin/agent", in: dir, executable: false)
        #expect(PluginCheck.run(folder: dir, pathDirs: []).warnings == ["bin/agent is not executable"])
        tmp.file("bin/agent", in: dir, executable: true)
        #expect(PluginCheck.run(folder: dir, pathDirs: []).warnings.isEmpty)
    }

    @Test func pathCommandWarnsWithHint() {
        let extra = #""contributes":{"agents":[{"id":"a","name":"A","command":"nonexistent-tool","installHint":"brew install it"}]}"#
        let dir = tmp.plugin("dev.example.check", manifest: manifest(extra, permissions: #"["process.spawn"]"#))
        #expect(PluginCheck.run(folder: dir, pathDirs: []).warnings
                == ["\"nonexistent-tool\" was not found on PATH Install it with: brew install it"])
        #expect(PluginCheck.run(folder: dir, pathDirs: ["/bin"]).warnings.count == 1)
        let present = #""contributes":{"agents":[{"id":"a","name":"A","command":"sh"}]}"#
        let other = tmp.plugin("dev.example.check2", manifest: manifest(present, permissions: #"["process.spawn"]"#)
            .replacing("check\"", with: "check2\""))
        #expect(PluginCheck.run(folder: other, pathDirs: ["/bin"]).warnings.isEmpty)
    }

    @Test func secretLookingEnvWarns() {
        let extra = """
        "contributes":{"agents":[{"id":"a","name":"A","command":"bin/a","env":{"API_KEY":"x","MAX_LEN":"1"}}],
        "settings":[{"key":"t","title":"T","type":"string","env":"MY_TOKEN"}]}
        """
        let dir = tmp.plugin("dev.example.check", manifest: manifest(extra, permissions: #"["process.spawn"]"#))
        tmp.file("bin/a", in: dir, executable: true)
        let warnings = PluginCheck.run(folder: dir, pathDirs: []).warnings
        #expect(warnings == ["API_KEY looks like a secret; use a secret setting",
                             "MY_TOKEN looks like a secret; use a secret setting"])
    }

    @Test func unusedPermissionWarns() {
        let dir = tmp.plugin("dev.example.check",
                             manifest: manifest(permissions: #"["network","process.spawn","mcp.tools"]"#))
        #expect(PluginCheck.run(folder: dir, pathDirs: []).warnings
                == ["Permission mcp.tools is not used", "Permission network is not used", "Permission process.spawn is not used"])
    }

    @Test func jsonShape() throws {
        let dir = tmp.plugin("dev.example.check", manifest: manifest())
        let text = PluginCheck.render(PluginCheck.run(folder: dir, pathDirs: []), json: true)
        let decoded = try JSONDecoder().decode(PluginCheckReport.self, from: Data(text.utf8))
        #expect(decoded == PluginCheckReport(ok: true, id: "dev.example.check", version: "1.0.0"))
    }

    @Test func mainIgnoresOtherArguments() {
        #expect(PluginCheck.main(arguments: ["/some/project"], pathDirs: { [] }, output: { _ in }) == nil)
        #expect(PluginCheck.main(arguments: [], pathDirs: { [] }, output: { _ in }) == nil)
    }

    @Test func usageExitsTwo() {
        var printed: [String] = []
        #expect(PluginCheck.main(arguments: ["plugin", "check"], pathDirs: { [] }, output: { printed.append($0) }) == 2)
        #expect(PluginCheck.main(arguments: ["plugin", "check", "a", "b"], pathDirs: { [] }, output: { printed.append($0) }) == 2)
        #expect(printed.count == 2 && printed[0].hasPrefix("Usage:"))
    }

    @Test func mainExitCodes() {
        let good = tmp.plugin("dev.example.check", manifest: manifest())
        let bad = tmp.plugin("dev.example.bad", manifest: "{}")
        #expect(PluginCheck.main(arguments: ["plugin", "check", good.path], pathDirs: { [] }, output: { _ in }) == 0)
        #expect(PluginCheck.main(arguments: ["plugin", "check", bad.path], pathDirs: { [] }, output: { _ in }) == 1)
    }

    @Test func taskAndServerCommandsCheckBareNamesOnPathOnly() {
        let extra = """
        "contributes":{"taskCommands":[{"id":"a","title":"A","command":"./scripts/x"},{"id":"b","title":"B","command":"scripts/x"},
        {"id":"c","title":"C","command":"no-such-task-tool"}],
        "languageServers":{"srv":{"command":"no-such-server","extensions":["zz"]}}}
        """
        let dir = tmp.plugin("dev.example.check", manifest: manifest(extra, permissions: #"["process.spawn"]"#))
        #expect(PluginCheck.run(folder: dir, pathDirs: []).warnings
                == ["\"no-such-server\" was not found on PATH", "\"no-such-task-tool\" was not found on PATH"])
    }

    @Test func unparseableThemeWarns() {
        let extra = #""contributes":{"themes":[{"path":"themes/t.json"},{"path":"themes/missing.json"}]}"#
        let dir = tmp.plugin("dev.example.check", manifest: manifest(extra))
        tmp.file("themes/t.json", in: dir, contents: "{not json")
        let report = PluginCheck.run(folder: dir, pathDirs: [])
        #expect(report.ok && report.warnings.count == 2)
        #expect(report.warnings.first?.hasPrefix("themes/t.json: ") == true)
        #expect(report.warnings.last == "themes/missing.json does not exist")
    }

    @Test func validJSONThatIsNotATheme() {
        let extra = #""contributes":{"themes":[{"path":"themes/t.json"}]}"#
        let dir = tmp.plugin("dev.example.check", manifest: manifest(extra))
        tmp.file("themes/t.json", in: dir, contents: #"{"name":"x","appearance":"purple"}"#)
        let warnings = PluginCheck.run(folder: dir, pathDirs: []).warnings
        #expect(warnings.count == 1 && warnings[0].hasPrefix("themes/t.json: "))
    }

    @Test func escapingSymlinkIsAnError() throws {
        let dir = tmp.plugin("dev.example.check", manifest: manifest())
        try FileManager.default.createSymbolicLink(atPath: dir.appending(path: "lib").path, withDestinationPath: "..")
        let report = PluginCheck.run(folder: dir, pathDirs: [])
        #expect(!report.ok)
        #expect(report.errors == ["\"lib\" resolves outside the plugin folder"])
    }
}
