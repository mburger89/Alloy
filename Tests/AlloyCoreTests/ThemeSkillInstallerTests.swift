import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// Every test uses a temporary home; nothing here may touch the real `~/.claude`.
@Suite struct ThemeSkillInstallerTests {
    private func tempHome() throws -> URL {
        let home = TempFiles.url("alloy-skill")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private let files = ["SKILL.md": "# skill\n", "reference/slots.md": "slots\n", "reference/dracula.json": "{}\n"]

    private func allFiles(under root: URL) -> [String] {
        let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        return (e?.compactMap { $0 as? URL } ?? []).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map { String($0.resolvingSymlinksInPath().path.dropFirst(root.resolvingSymlinksInPath().path.count + 1)) }.sorted()
    }

    @Test func directoryIsUnderTheInjectedHome() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(ThemeSkillInstaller(home: home).directory.path == home.path + "/.claude/skills/alloy-theme")
    }

    @Test func sharedAgentsDirectory() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(ThemeSkillInstaller(home: home, target: .sharedAgents).directory.path.hasSuffix("/.agents/skills/alloy-theme"))
    }

    @Test func targetsAreIndependent() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let shared = ThemeSkillInstaller(home: home, target: .sharedAgents)
        try shared.install(files: files)
        #expect(shared.status(files: files) == .current)
        #expect(ThemeSkillInstaller(home: home, target: .claudeCode).status(files: files) == .notInstalled)
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude").path))
    }

    @Test func notInstalledThenCurrentAfterInstall() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let installer = ThemeSkillInstaller(home: home)
        #expect(installer.status(files: files) == .notInstalled)
        try installer.install(files: files)
        #expect(installer.status(files: files) == .current)
        for (path, text) in files {
            #expect(try String(contentsOf: installer.directory.appendingPathComponent(path), encoding: .utf8) == text)
        }
    }

    @Test func editedOrMissingFileIsDifferentAndInstallRestores() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let installer = ThemeSkillInstaller(home: home)
        try installer.install(files: files)
        try "edited".write(to: installer.directory.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        #expect(installer.status(files: files) == .different)
        try installer.install(files: files)
        #expect(installer.status(files: files) == .current)
        try FileManager.default.removeItem(at: installer.directory.appendingPathComponent("reference/slots.md"))
        #expect(installer.status(files: files) == .different)
        var newer = files
        newer["SKILL.md"] = "# newer\n"
        try installer.install(files: files)
        #expect(installer.status(files: newer) == .different)
    }

    @Test func extraUserFilesAreKept() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let installer = ThemeSkillInstaller(home: home)
        try installer.install(files: files)
        let extra = installer.directory.appendingPathComponent("notes.txt")
        try "mine".write(to: extra, atomically: true, encoding: .utf8)
        try installer.install(files: files)
        #expect(try String(contentsOf: extra, encoding: .utf8) == "mine")
        #expect(installer.status(files: files) == .current)
    }

    @Test func unsafePathsAreRefusedAndNothingIsWritten() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let installer = ThemeSkillInstaller(home: home)
        for bad in ["../escape.md", "a/../../escape.md", "/abs.md", "", "a//b.md", "./x.md", ".."] {
            #expect(throws: ThemeSkillInstallError.unsafePath(bad)) {
                try installer.install(files: ["SKILL.md": "ok", bad: "bad"])
            }
        }
        #expect(allFiles(under: home).isEmpty, "a refused install writes nothing, not even the valid files")
        #expect(installer.status(files: ["../x": "y"]) == .different)
    }

    @Test func writesOnlyInsideTheSkillDirectory() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try "keep".write(to: home.appendingPathComponent("sentinel.txt"), atomically: true, encoding: .utf8)
        try ThemeSkillInstaller(home: home).install(files: files)
        let written = allFiles(under: home)
        let inside = written.filter { $0.hasPrefix(".claude/skills/alloy-theme/") }
        #expect(inside.count == files.count, "\(written)")
        #expect(Set(written).subtracting(inside) == ["sentinel.txt"], "\(written)")
        #expect(try String(contentsOf: home.appendingPathComponent("sentinel.txt"), encoding: .utf8) == "keep")
    }

    @Test func installExpectingNotInstalledRefusesWhenFilesAppearedMeanwhile() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let installer = ThemeSkillInstaller(home: home)
        // Someone copied a different SKILL.md in after the status was read.
        try FileManager.default.createDirectory(at: installer.directory, withIntermediateDirectories: true)
        let theirs = installer.directory.appendingPathComponent("SKILL.md")
        try "theirs".write(to: theirs, atomically: true, encoding: .utf8)
        #expect(try installer.install(files: files, expecting: .notInstalled) == .different)
        #expect(try String(contentsOf: theirs, encoding: .utf8) == "theirs", "nothing was written")
        #expect(!FileManager.default.fileExists(atPath: installer.directory.appendingPathComponent("reference/slots.md").path))
        // Confirmed replace goes through.
        #expect(try installer.install(files: files, expecting: .different) == .current)
        #expect(installer.status(files: files) == .current)
        // A fresh folder installs; an already current one stays current.
        let other = try tempHome()
        defer { try? FileManager.default.removeItem(at: other) }
        #expect(try ThemeSkillInstaller(home: other).install(files: files, expecting: .notInstalled) == .current)
        #expect(try installer.install(files: files, expecting: .notInstalled) == .current)
    }

    /// A source folder with SKILL.md and an executable script.
    private func makeSource() throws -> URL {
        let source = TempFiles.url("alloy-skill-src").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: source.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try "# skill\n".write(to: source.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let script = source.appendingPathComponent("scripts/run.sh")
        try "#!/bin/sh\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try "junk".write(to: source.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)
        return source
    }

    private func permissions(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
    }

    @Test func namedSkillDirectory() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let installer = ThemeSkillInstaller(home: home, skillName: "alloy-plugin")
        #expect(installer.directory.path == home.path + "/.claude/skills/alloy-plugin")
    }

    @Test func folderInstallKeepsExecBit() throws {
        let home = try tempHome()
        let source = try makeSource()
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: source)
        }
        let installer = ThemeSkillInstaller(home: home, skillName: "alloy-plugin")
        #expect(installer.status(sourceFolder: source) == .notInstalled)
        #expect(try installer.install(sourceFolder: source, expecting: .notInstalled) == .current)
        #expect(try permissions(installer.directory.appendingPathComponent("scripts/run.sh")) & 0o100 != 0)
        #expect(allFiles(under: installer.directory) == ["SKILL.md", "scripts/run.sh"])
        #expect(installer.status(sourceFolder: source) == .current)
    }

    @Test func statusDifferentWhenExecBitDiffers() throws {
        let home = try tempHome()
        let source = try makeSource()
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: source)
        }
        let installer = ThemeSkillInstaller(home: home, skillName: "alloy-plugin")
        _ = try installer.install(sourceFolder: source, expecting: .notInstalled)
        let script = installer.directory.appendingPathComponent("scripts/run.sh")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: script.path)
        #expect(installer.status(sourceFolder: source) == .different)
        #expect(try installer.install(sourceFolder: source, expecting: .different) == .current)
        #expect(try permissions(script) & 0o100 != 0)
    }

    @Test func expectingNotInstalledDoesNotOverwriteDifferentCopy() throws {
        let home = try tempHome()
        let source = try makeSource()
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: source)
        }
        let installer = ThemeSkillInstaller(home: home, skillName: "alloy-plugin")
        try FileManager.default.createDirectory(at: installer.directory, withIntermediateDirectories: true)
        let theirs = installer.directory.appendingPathComponent("SKILL.md")
        try "theirs".write(to: theirs, atomically: true, encoding: .utf8)
        #expect(try installer.install(sourceFolder: source, expecting: .notInstalled) == .different)
        #expect(try String(contentsOf: theirs, encoding: .utf8) == "theirs")
        #expect(!FileManager.default.fileExists(atPath: installer.directory.appendingPathComponent("scripts/run.sh").path))
    }

    @Test func unsafeSkillNamesAreRefused() throws {
        let home = try tempHome()
        let source = try makeSource()
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: source)
        }
        for name in ["../x", "a/b", "/abs", ".", "..", "", "Upper"] {
            let installer = ThemeSkillInstaller(home: home, skillName: name)
            #expect(throws: ThemeSkillInstallError.self) { try installer.install(sourceFolder: source) }
            #expect(throws: ThemeSkillInstallError.self) { try installer.install(files: files) }
            #expect(installer.status(sourceFolder: source) == .different)
        }
        #expect(allFiles(under: home).isEmpty)
    }

    @Test func symlinkedSkillFolderIsRefused() throws {
        let home = try tempHome()
        let source = try makeSource()
        let elsewhere = try tempHome()
        defer { for url in [home, source, elsewhere] { try? FileManager.default.removeItem(at: url) } }
        let installer = ThemeSkillInstaller(home: home, skillName: "alloy-plugin")
        try FileManager.default.createDirectory(at: installer.directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: installer.directory, withDestinationURL: elsewhere)
        #expect(throws: ThemeSkillInstallError.self) { try installer.install(sourceFolder: source) }
        #expect(allFiles(under: elsewhere).isEmpty)
    }

    @Test func symlinkedSubfolderIsRefused() throws {
        let home = try tempHome()
        let source = try makeSource()
        let elsewhere = try tempHome()
        defer { for url in [home, source, elsewhere] { try? FileManager.default.removeItem(at: url) } }
        let installer = ThemeSkillInstaller(home: home, skillName: "alloy-plugin")
        try FileManager.default.createDirectory(at: installer.directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: installer.directory.appendingPathComponent("scripts"), withDestinationURL: elsewhere)
        #expect(throws: ThemeSkillInstallError.self) { try installer.install(sourceFolder: source) }
        #expect(allFiles(under: elsewhere).isEmpty)
    }

    @Test func symlinkedSkillsParentStillInstalls() throws {
        let home = try tempHome()
        let source = try makeSource()
        let dotfiles = try tempHome()
        defer { for url in [home, source, dotfiles] { try? FileManager.default.removeItem(at: url) } }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".claude/skills"), withDestinationURL: dotfiles)
        let installer = ThemeSkillInstaller(home: home, skillName: "alloy-plugin")
        #expect(try installer.install(sourceFolder: source, expecting: .notInstalled) == .current)
        #expect(allFiles(under: dotfiles) == ["alloy-plugin/SKILL.md", "alloy-plugin/scripts/run.sh"])
    }

    @Test func unsafeModeBitsAreNotCopied() throws {
        let home = try tempHome()
        let source = try makeSource()
        defer { for url in [home, source] { try? FileManager.default.removeItem(at: url) } }
        try FileManager.default.setAttributes([.posixPermissions: 0o4777], ofItemAtPath: source.appendingPathComponent("scripts/run.sh").path)
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: source.appendingPathComponent("SKILL.md").path)
        let installer = ThemeSkillInstaller(home: home, skillName: "alloy-plugin")
        try installer.install(sourceFolder: source)
        #expect(try permissions(installer.directory.appendingPathComponent("scripts/run.sh")) == 0o755)
        #expect(try permissions(installer.directory.appendingPathComponent("SKILL.md")) == 0o644)
    }

    @Test func symlinkedSourceEntriesAreSkipped() throws {
        let home = try tempHome()
        let source = try makeSource()
        let outside = try tempHome()
        defer { for url in [home, source, outside] { try? FileManager.default.removeItem(at: url) } }
        try "secret".write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("link.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("linkdir"), withDestinationURL: outside)
        let installer = ThemeSkillInstaller(home: home, skillName: "alloy-plugin")
        try installer.install(sourceFolder: source)
        #expect(allFiles(under: installer.directory) == ["SKILL.md", "scripts/run.sh"])
    }

    @Test func errorsReadAsSentences() {
        let message = ThemeSkillInstallError.unsafePath("../x").localizedDescription
        #expect(message == "\"../x\" is not a path inside the skill folder.")
    }
}
