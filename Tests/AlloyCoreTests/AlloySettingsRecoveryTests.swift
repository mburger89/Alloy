@testable import AlloyCore
import Foundation
import AlloyTestSupport
import Testing

@Suite struct AlloySettingsRecoveryTests {
    private func tempDir() throws -> URL {
        let url = TempFiles.url("alloy-set")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func plant(_ bytes: Data, in appSupport: URL) throws -> URL {
        let file = AlloySettings.url(appSupport: appSupport)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file)
        return file
    }

    private func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int ?? 0) & 0o777
    }

    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func corruptSettingsAreMovedAsideBeforeDefaultsAreSaved() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let garbage = Data("{ not json".utf8)
        let file = try plant(garbage, in: dir)
        let r = AlloySettings.loadReportingCorruption(appSupport: dir, now: { fixedNow })
        #expect(r.settings == AlloySettings())
        let moved = try #require(r.movedAside)
        #expect(moved.lastPathComponent == "settings.json.corrupt-1800000000")
        #expect(try Data(contentsOf: moved) == garbage)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(AlloySettings.corruptNotice(movedTo: moved).contains("settings.json.corrupt-1800000000"))
    }

    @Test func wrongShapeJSONCountsAsCorrupt() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try plant(Data("[]".utf8), in: dir)
        let r = AlloySettings.loadReportingCorruption(appSupport: dir, now: { fixedNow })
        #expect(r.movedAside != nil)
        #expect(r.settings == AlloySettings())
    }

    @Test func existingCorruptNameIsNotOverwritten() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try plant(Data("second".utf8), in: dir)
        let first = file.deletingLastPathComponent().appendingPathComponent("settings.json.corrupt-1800000000")
        try Data("first".utf8).write(to: first)
        let r = AlloySettings.loadReportingCorruption(appSupport: dir, now: { fixedNow })
        let moved = try #require(r.movedAside)
        #expect(moved != first)
        #expect(try Data(contentsOf: first) == Data("first".utf8))
        #expect(try Data(contentsOf: moved) == Data("second".utf8))
    }

    @Test func missingFileIsNotCorrupt() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = AlloySettings.loadReportingCorruption(appSupport: dir)
        #expect(r.movedAside == nil)
        #expect(r.settings == AlloySettings())
    }

    @Test func validFileLoadsWithoutMoving() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var s = AlloySettings(); s.theme = "nord"
        try s.save(appSupport: dir)
        let r = AlloySettings.loadReportingCorruption(appSupport: dir)
        #expect(r.movedAside == nil)
        #expect(r.settings.theme == "nord")
    }

    @Test func supportDirectoryIs0700() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try AlloySettings().save(appSupport: dir)
        #expect(try mode(dir.appendingPathComponent("Alloy")) == 0o700)
    }

    @Test func existingLooseDirectoryIsTightened() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let alloy = dir.appendingPathComponent("Alloy")
        try FileManager.default.createDirectory(at: alloy, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        try AlloySettings.ensureSupportDirectory(appSupport: dir)
        #expect(try mode(alloy) == 0o700)
    }

    @Test func symlinkedSupportDirectoryIsNotFollowed() throws {
        let dir = try tempDir()
        let elsewhere = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: elsewhere) }
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("Alloy"), withDestinationURL: elsewhere)
        #expect(throws: (any Error).self) { try AlloySettings.ensureSupportDirectory(appSupport: dir) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }
}

/// Each window is its own process with its own copy of the settings; a save writes only what that copy changed.
@MainActor
@Suite struct SettingsAcrossProcessesTests {
    private func store(_ support: URL) -> Workspace {
        Workspace(projectRoot: support, appSupport: support, settings: AlloySettings.load(appSupport: support))
    }

    private func project(_ path: String, _ at: TimeInterval) -> RecentProject {
        RecentProject(local: path, opened: Date(timeIntervalSinceReferenceDate: at))
    }

    @Test func aSaveKeepsWhatAnotherProcessChanged() throws {
        let dir = TempDir("settings-merge")
        try AlloySettings(recentProjects: [project("/old", 1)]).save(appSupport: dir.url)
        let a = store(dir.url), b = store(dir.url)
        var s = a.settings
        s.lingerDeclinedHosts = ["alloy-linux"]
        s.keybindings = ["file.save": "cmd-s"]
        s.terminal.scrollbackLines = 1234
        try a.updateSettings(s)
        // B loaded before A's write.
        var t = b.settings
        t.recordRecent(project("/new", 2))
        t.keybindings = ["file.open": "cmd-o"]
        t.terminal.confirmMultilinePaste = false
        try b.updateSettings(t)
        let disk = AlloySettings.load(appSupport: dir.url)
        #expect(disk.lingerDeclinedHosts == ["alloy-linux"])
        #expect(disk.recentProjects.map(\.local) == ["/new", "/old"])
        #expect(disk.keybindings == ["file.save": "cmd-s", "file.open": "cmd-o"])
        #expect(disk.terminal.scrollbackLines == 1234 && !disk.terminal.confirmMultilinePaste)
        #expect(b.settings == disk, "the saving process takes on what it merged")
    }

    @Test func listsBothProcessesChangedKeepBothAndRemovalsStay() throws {
        let dir = TempDir("settings-merge-lists")
        try AlloySettings(recentProjects: [project("/old", 1)], lingerDeclinedHosts: ["x"]).save(appSupport: dir.url)
        let a = store(dir.url), b = store(dir.url)
        var s = a.settings
        s.recordRecent(project("/a", 2))
        s.lingerDeclinedHosts = ["x", "one"]
        try a.updateSettings(s)
        var t = b.settings
        t.recentProjects = [project("/b", 3)]   // records /b and drops /old
        t.lingerDeclinedHosts = ["two"]         // adds "two" and drops "x"
        try b.updateSettings(t)
        let disk = AlloySettings.load(appSupport: dir.url)
        #expect(disk.recentProjects.map(\.local) == ["/b", "/a"])
        #expect(disk.lingerDeclinedHosts == ["one", "two"])
    }

    /// A live drag (`persist: false`) then its end writes the dragged value and nothing else of the old copy.
    @Test func persistSettingsMergesToo() throws {
        let dir = TempDir("settings-merge-drag")
        try AlloySettings().save(appSupport: dir.url)
        let a = store(dir.url), b = store(dir.url)
        var t = b.settings
        t.lingerDeclinedHosts = ["h"]
        try b.updateSettings(t)
        var s = a.settings
        s.glass = false
        try a.updateSettings(s, persist: false)
        try a.persistSettings()
        let disk = AlloySettings.load(appSupport: dir.url)
        #expect(!disk.glass && disk.lingerDeclinedHosts == ["h"])
    }

    /// A file that is there but cannot be read is never merged as defaults: the save fails and the file stays.
    @Test func anUnreadableFileFailsTheSaveAndIsKept() throws {
        let dir = TempDir("settings-merge-unreadable")
        try AlloySettings(lingerDeclinedHosts: ["h"]).save(appSupport: dir.url)
        let a = store(dir.url)
        let file = dir.url.appendingPathComponent("Alloy/settings.json")
        let before = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        var s = a.settings
        s.glass = false
        #expect(throws: (any Error).self) { try a.updateSettings(s) }
        #expect(a.settings.glass, "nothing took effect")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == before)
    }
}
