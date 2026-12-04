import Foundation
import Testing
import AlloyPlugins
@testable import AlloyKit

@Suite struct PluginSkillTests {
    private static let templates = ["theme", "language-server", "task-commands", "scripted-node", "scripted-python",
                                    "agent-wrapper", "agent-own"]

    private struct Entry: Equatable {
        var data: Data
        var executable: Bool
    }

    private static func tree(at root: URL) throws -> [String: Entry] {
        var out: [String: Entry] = [:]
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)))
        for case let url as URL in enumerator
            where url.lastPathComponent != ".DS_Store" && (try? url.resourceValues(forKeys: keys).isRegularFile) == true {
            let path = String(url.path.dropFirst(root.path.count + 1))
            out[path] = Entry(data: try Data(contentsOf: url), executable: FileManager.default.isExecutableFile(atPath: url.path))
        }
        return out
    }

    @Test func sourceFolderIsFound() throws {
        let folder = try #require(PluginSkill.sourceFolder)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "SKILL.md").path))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "reference/manifest.md").path))
    }

    @Test func everyTemplatePassesCheck() throws {
        let folder = try #require(PluginSkill.sourceFolder)
        for name in Self.templates {
            let template = folder.appending(path: "templates/\(name)", directoryHint: .isDirectory)
            let report = PluginCheck.run(folder: template, pathDirs: ["/usr/bin", "/bin"])
            #expect(report.errors.isEmpty, "\(name): \(report.errors)")
            #expect(report.ok && report.id == "dev.example.\(name)", "\(name): \(String(describing: report.id))")
        }
    }

    @Test func templateScriptsAreExecutable() throws {
        let folder = try #require(PluginSkill.sourceFolder)
        for script in ["scripted-node/main.mjs", "scripted-python/main.py", "agent-wrapper/bin/agent", "agent-own/bin/agent"] {
            #expect(FileManager.default.isExecutableFile(atPath: folder.appending(path: "templates/\(script)").path), "\(script)")
        }
    }

    @Test func skillTextNamesNoClaudeOnlyTools() throws {
        let folder = try #require(PluginSkill.sourceFolder)
        let files = try Self.tree(at: folder)
        let skill = try #require(files["SKILL.md"].flatMap { String(data: $0.data, encoding: .utf8) })
        #expect(skill.hasPrefix("---\nname: alloy-plugin\ndescription: \"Build an Alloy plugin"))
        for (path, entry) in files {
            guard let text = String(data: entry.data, encoding: .utf8) else { continue }
            for banned in ["mcp__", "Bash(", "TodoWrite"] { #expect(!text.contains(banned), "\(path) names \(banned)") }
        }
    }

    /// The tracked hand-install copy equals the resource folder, bytes and exec bits. To regenerate it after changing
    /// the skill: `ALLOY_WRITE_SKILL_DOCS=1 swift test --filter docsCopyMatchesResource`
    @Test func docsCopyMatchesResource() throws {
        let source = try #require(PluginSkill.sourceFolder)
        let docs = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "docs/skills/alloy-plugin", directoryHint: .isDirectory)
        let fileManager = FileManager.default
        let expected = try Self.tree(at: source)
        if ProcessInfo.processInfo.environment["ALLOY_WRITE_SKILL_DOCS"] == "1" {
            try? fileManager.removeItem(at: docs)
            for (path, entry) in expected {
                let url = docs.appending(path: path)
                try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try entry.data.write(to: url)
                try fileManager.setAttributes([.posixPermissions: entry.executable ? 0o755 : 0o644], ofItemAtPath: url.path)
            }
        }
        let tracked = try Self.tree(at: docs)
        #expect(Set(tracked.keys) == Set(expected.keys), "file set differs; regenerate (see the comment above)")
        for (path, entry) in expected { #expect(tracked[path] == entry, "\(path) differs; regenerate (see the comment above)") }
    }
}
