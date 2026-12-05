import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyTestSupport
import Foundation
import Testing

/// `EditSnapshots`: the snapshots a Claude session's edit-tool hooks leave in its launch directory, and the while-away entry made from them.
/// Everything lives in temp folders; no daemon, no CLI.
@Suite(.serialized) struct EditSnapshotsTests {
    private struct Rig {
        let base = TempDir("snap", resolveSymlinks: true)
        let root: URL
        let session = UUID()
        let launch: HostLaunchFiles
        let log: WhileAwayLog
        let snapshots: EditSnapshots

        init() throws {
            root = base.url.appendingPathComponent("project")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            launch = HostLaunchFiles(home: base.url.appendingPathComponent("home"), binary: "/nonexistent/alloy-host")
            _ = try launch.write(sessionID: session, mcp: false, hooks: false)  // the session's launch directory (and its token)
            log = WhileAwayLog(directory: base.url.appendingPathComponent("away"))
            let log = log
            snapshots = EditSnapshots(launchFiles: launch, log: { _ in log })
        }

        func url(_ name: String) -> URL { root.appendingPathComponent(name) }
        func write(_ name: String, _ text: String) throws {
            try FileManager.default.createDirectory(at: url(name).deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url(name), atomically: true, encoding: .utf8)
        }
        func body(_ event: String = "PreToolUse", tool: String = "Edit", id: String = "toolu_1", path: String, key: String = "file_path", cwd: String? = nil) -> JSONValue {
            var object: [String: JSONValue] = ["hook_event_name": .string(event), "tool_name": .string(tool), "tool_use_id": .string(id),
                                               "tool_input": .object([key: .string(path)])]
            if let cwd { object["cwd"] = .string(cwd) }
            return .object(object)
        }
        func target(_ body: JSONValue) -> EditSnapshots.Target? { EditSnapshots.target(of: body, root: root.path)?.target }
        var snapshotFiles: [URL] { snapshots.snapshotFiles(session) }
    }

    // MARK: Which file

    @Test func onlyAFileUnderTheRootIsTargeted() throws {
        let rig = try Rig()
        try rig.write("a.txt", "x")
        #expect(rig.target(rig.body(path: rig.url("a.txt").path))?.rel == "a.txt")
        // Edit, Write, MultiEdit and NotebookEdit; the notebook names `notebook_path`.
        for tool in ["Write", "MultiEdit"] { #expect(rig.target(rig.body(tool: tool, path: rig.url("a.txt").path))?.rel == "a.txt") }
        #expect(rig.target(rig.body(tool: "NotebookEdit", path: rig.url("n.ipynb").path, key: "notebook_path"))?.rel == "n.ipynb")
        #expect(rig.target(rig.body(tool: "Read", path: rig.url("a.txt").path)) == nil, "not an edit tool")
        // Outside the root: an absolute path, `..`, and a symlink that leaves it.
        #expect(rig.target(rig.body(path: "/etc/hosts")) == nil)
        #expect(rig.target(rig.body(path: rig.root.path + "/../outside.txt")) == nil)
        let outside = rig.base.url.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: rig.url("link"), withDestinationURL: outside)
        #expect(rig.target(rig.body(path: rig.url("link/secret.txt").path)) == nil, "a symlink out of the project was followed")
        // A relative path is the session's own: its working directory, as the hook reports it (else the root).
        try rig.write("sub/b.txt", "y")
        #expect(rig.target(rig.body(path: "b.txt", cwd: rig.url("sub").path))?.rel == "sub/b.txt")
        #expect(rig.target(rig.body(path: "a.txt"))?.rel == "a.txt")
        #expect(rig.target(rig.body(path: "../outside.txt", cwd: rig.url("sub").path))?.rel == "outside.txt")
        #expect(rig.target(rig.body(path: "../../outside.txt", cwd: rig.url("sub").path)) == nil)
    }

    // MARK: Attribution

    @Test func aDetachedEditBecomesAnEntryAndTheSnapshotGoes() throws {
        let rig = try Rig()
        try rig.write("a.txt", "one\n")
        let target = try #require(rig.target(rig.body(path: rig.url("a.txt").path)))
        rig.snapshots.before(session: rig.session, toolUseID: "toolu_1", target: target, owned: false)
        #expect(rig.snapshotFiles.count == 1)
        try rig.write("a.txt", "two\n")
        let entry = try #require(rig.snapshots.after(session: rig.session, toolUseID: "toolu_1", root: rig.root.path, owned: false))
        #expect(entry.sessionID == rig.session && entry.path == "a.txt" && entry.toolUseID == "toolu_1")
        #expect(entry.beforeSHA256 == WhileAwayEntry.hash("one\n") && entry.afterSHA256 == WhileAwayEntry.hash("two\n"))
        #expect(entry.before == "one\n" && entry.after == "two\n" && entry.afterForward == nil)
        #expect(rig.log.entries().map(\.toolUseID) == ["toolu_1"] && rig.log.entries().first?.afterSHA256 == entry.afterSHA256, "the log holds exactly this entry")
        #expect(rig.snapshotFiles.isEmpty, "the snapshot was left behind")
    }

    @Test func aSnapshotIsA0600FileInTheLaunchDirectoryNamedByTheToolUse() throws {
        let rig = try Rig()
        try rig.write("a.txt", "secret-ish content\n")
        let target = try #require(rig.target(rig.body(path: rig.url("a.txt").path)))
        rig.snapshots.before(session: rig.session, toolUseID: "toolu_x/../y", target: target, owned: true)
        let file = try #require(rig.snapshotFiles.first)
        #expect(file.deletingLastPathComponent().resolvingSymlinksInPath().path == rig.launch.directory(for: rig.session).resolvingSymlinksInPath().path)
        #expect(((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0) & 0o7777 == 0o600)
        #expect(((try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.posixPermissions] as? Int) ?? 0) & 0o7777 == 0o700)
        // The tool use's id is never a path component.
        #expect(file.lastPathComponent.hasPrefix("edit-") && !file.lastPathComponent.contains("toolu"))
    }

    @Test func aMacAtBothHooksMakesNoEntryButOneAtEitherOneDoes() throws {
        let rig = try Rig()
        try rig.write("a.txt", "v0\n")
        let target = try #require(rig.target(rig.body(path: rig.url("a.txt").path)))
        func edit(_ id: String, _ text: String, preOwned: Bool, postOwned: Bool) throws -> WhileAwayEntry? {
            rig.snapshots.before(session: rig.session, toolUseID: id, target: target, owned: preOwned)
            try rig.write("a.txt", text)
            return rig.snapshots.after(session: rig.session, toolUseID: id, root: rig.root.path, owned: postOwned)
        }
        #expect(try edit("both", "v1\n", preOwned: true, postOwned: true) == nil, "an attached edit is recorded by its live result, not here")
        #expect(try edit("left-after-pre", "v2\n", preOwned: true, postOwned: false) != nil)
        #expect(try edit("arrived-after-pre", "v3\n", preOwned: false, postOwned: true) != nil)
        #expect(try edit("away", "v4\n", preOwned: false, postOwned: false) != nil)
        #expect(rig.log.entries().count == 3)
        #expect(rig.snapshotFiles.isEmpty)
    }

    @Test func anUnchangedFileAMissingSnapshotAndAnAbsentFileMakeNoEntryOrACreate() throws {
        let rig = try Rig()
        try rig.write("a.txt", "same\n")
        let target = try #require(rig.target(rig.body(path: rig.url("a.txt").path)))
        rig.snapshots.before(session: rig.session, toolUseID: "same", target: target, owned: false)
        #expect(rig.snapshots.after(session: rig.session, toolUseID: "same", root: rig.root.path, owned: false) == nil, "nothing changed")
        #expect(rig.snapshots.after(session: rig.session, toolUseID: "never-seen", root: rig.root.path, owned: false) == nil, "no PreToolUse seen")
        // A file that did not exist: a create (no before hash).
        let fresh = try #require(rig.target(rig.body(tool: "Write", path: rig.url("new/n.txt").path)))
        rig.snapshots.before(session: rig.session, toolUseID: "create", target: fresh, owned: false)
        try rig.write("new/n.txt", "fresh\n")
        let entry = try #require(rig.snapshots.after(session: rig.session, toolUseID: "create", root: rig.root.path, owned: false))
        #expect(entry.path == "new/n.txt" && entry.beforeSHA256 == nil && entry.before == nil && entry.after == "fresh\n")
    }

    /// (e) A file past 16 MiB is recorded by its hashes alone.
    @Test func aFileOverTheContentLimitRecordsHashesOnly() throws {
        let rig = try Rig()
        let big = EditSnapshots.contentLimit + 1024
        let first = Data(repeating: 0x61, count: big), second = Data(repeating: 0x62, count: big)
        try first.write(to: rig.url("big.txt"))
        let target = try #require(rig.target(rig.body(path: rig.url("big.txt").path)))
        rig.snapshots.before(session: rig.session, toolUseID: "big", target: target, owned: false)
        #expect(rig.snapshotFiles.count == 1)
        let size = (try FileManager.default.attributesOfItem(atPath: rig.snapshotFiles[0].path)[.size] as? Int) ?? Int.max
        #expect(size < 4096, "the snapshot kept a copy of the content: \(size) bytes")
        try second.write(to: rig.url("big.txt"))
        let entry = try #require(rig.snapshots.after(session: rig.session, toolUseID: "big", root: rig.root.path, owned: false))
        #expect(entry.before == nil && entry.after == nil)
        #expect(entry.beforeSHA256 == WhileAwayEntry.hash(String(decoding: first, as: UTF8.self)))
        #expect(entry.afterSHA256 == WhileAwayEntry.hash(String(decoding: second, as: UTF8.self)))
    }

    /// A file just under the limit keeps its text (the log may still drop it past its own, smaller limit).
    @Test func aFileUnderTheContentLimitKeepsItsTexts() throws {
        let rig = try Rig()
        // Just under the limit: 13-byte lines up to 64 bytes short of it, then a filler line.
        var text = String(repeating: "line of text\n", count: (EditSnapshots.contentLimit - 4096) / 13)
        text += String(repeating: "x", count: EditSnapshots.contentLimit - 64 - text.utf8.count - 1) + "\n"
        #expect(text.utf8.count == EditSnapshots.contentLimit - 64)
        try rig.write("m.txt", text)
        let target = try #require(rig.target(rig.body(path: rig.url("m.txt").path)))
        rig.snapshots.before(session: rig.session, toolUseID: "mid", target: target, owned: false)
        try rig.write("m.txt", text + "more\n")
        let entry = try #require(rig.snapshots.after(session: rig.session, toolUseID: "mid", root: rig.root.path, owned: false))
        #expect(entry.before == text && entry.after == text + "more\n")
        // And just over it: hashes only, no snapshot copy of the content.
        try rig.write("o.txt", String(repeating: "y", count: EditSnapshots.contentLimit + 1))
        let over = try #require(rig.target(rig.body(path: rig.url("o.txt").path)))
        rig.snapshots.before(session: rig.session, toolUseID: "over", target: over, owned: false)
        let size = (try FileManager.default.attributesOfItem(atPath: rig.snapshotFiles[0].path)[.size] as? Int) ?? Int.max
        #expect(size < 4096, "a snapshot past the text limit kept its content: \(size) bytes")
    }

    // MARK: Bounds

    @Test func atMostSixtyFourSnapshotsAreKeptAndTheOldestGoes() throws {
        let rig = try Rig()
        try rig.write("a.txt", "x\n")
        let target = try #require(rig.target(rig.body(path: rig.url("a.txt").path)))
        var known = Set<URL>()
        for i in 0 ..< EditSnapshots.maxPerSession + 6 {
            rig.snapshots.before(session: rig.session, toolUseID: "id-\(i)", target: target, owned: false)
            // Distinct modification times (set, not slept for) make "oldest" well defined whatever the file system's granularity.
            let made = try #require(rig.snapshotFiles.first { !known.contains($0) })
            known.insert(made)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000 + Double(i))], ofItemAtPath: made.path)
        }
        #expect(rig.snapshotFiles.count == EditSnapshots.maxPerSession)
        try rig.write("a.txt", "y\n")
        #expect(rig.snapshots.after(session: rig.session, toolUseID: "id-0", root: rig.root.path, owned: false) == nil, "the oldest snapshot was kept")
        #expect(rig.snapshots.after(session: rig.session, toolUseID: "id-\(EditSnapshots.maxPerSession + 5)", root: rig.root.path, owned: false) != nil)
    }

    /// A PostToolUse whose path no longer resolves still deletes the snapshot (`discard`, by tool use id).
    @Test func aSnapshotCanBeDiscardedByToolUseAlone() throws {
        let rig = try Rig()
        try rig.write("a.txt", "x\n")
        let target = try #require(rig.target(rig.body(path: rig.url("a.txt").path)))
        rig.snapshots.before(session: rig.session, toolUseID: "gone", target: target, owned: false)
        #expect(rig.snapshotFiles.count == 1)
        rig.snapshots.discard(session: rig.session, toolUseID: "other")
        #expect(rig.snapshotFiles.count == 1)
        rig.snapshots.discard(session: rig.session, toolUseID: "gone")
        #expect(rig.snapshotFiles.isEmpty)
    }

    @Test func theSnapshotsGoWithTheSessionsLaunchFiles() throws {
        let rig = try Rig()
        try rig.write("a.txt", "x\n")
        let target = try #require(rig.target(rig.body(path: rig.url("a.txt").path)))
        rig.snapshots.before(session: rig.session, toolUseID: "left-over", target: target, owned: false)
        #expect(rig.snapshotFiles.count == 1)
        rig.launch.remove(sessionID: rig.session)  // the session ended
        #expect(rig.snapshotFiles.isEmpty && !FileManager.default.fileExists(atPath: rig.launch.directory(for: rig.session).path))
        // And a PreToolUse for a session whose launch files are gone leaves nothing behind (it recreates no directory).
        rig.snapshots.before(session: rig.session, toolUseID: "late", target: target, owned: false)
        #expect(!FileManager.default.fileExists(atPath: rig.launch.directory(for: rig.session).path))
        // Daemon start removes every session's files, snapshots included.
        _ = try rig.launch.write(sessionID: rig.session, mcp: false, hooks: false)
        rig.snapshots.before(session: rig.session, toolUseID: "stale", target: target, owned: false)
        rig.launch.sweepAll()
        #expect(rig.snapshotFiles.isEmpty)
    }
}
