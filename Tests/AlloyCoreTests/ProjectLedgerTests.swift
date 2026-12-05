import Foundation
import AlloyTestSupport
import Testing
@testable import AlloyCore

private func hunks(_ old: String, _ new: String) -> [PatchHunk] {
    Patch.diff(old: TextLines(old).lines, new: TextLines(new).lines)
}

@Suite struct ProjectLedgerTests {
    let a = UUID(), b = UUID()
    var A: Author { .session(a) }
    var B: Author { .session(b) }
    let root: URL

    init() throws {
        root = TempFiles.url("alloy-ledger")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    }

    private func edit(_ ledger: inout ProjectLedger, _ rel: String, _ old: String, _ new: String, _ author: Author) -> [EditRecord] {
        ledger.record(.edit(filePath: root.appendingPathComponent(rel).path, originalFile: old, hunks: hunks(old, new)),
                      author: author, toolUseID: "t", date: Date(timeIntervalSince1970: 5))
    }

    /// C4/C14: the ledger answers "which edits did tool use X make" from an index, kept right across records, other changes and copies.
    @Test func editsAreIndexedByToolUse() {
        var p = ProjectLedger(projectRoot: root)
        #expect(!p.hasEdit(ofToolUse: "t"))  // builds the (empty) index
        let first = edit(&p, "Sources/a.swift", "one\n", "two\n", A)
        #expect(p.hasEdit(ofToolUse: "t") && p.edits(ofToolUse: "t").map(\.id) == first.map(\.id), "a record after the index was built is in it")
        let copy = p
        let second = p.record(.write(filePath: root.appendingPathComponent("Sources/b.swift").path, isCreate: true, content: "x\n", originalFile: nil, hunks: []),
                              author: B, toolUseID: "t2", date: Date(timeIntervalSince1970: 6))
        #expect(p.edits(ofToolUse: "t2").map(\.id) == second.map(\.id) && p.edits(ofToolUse: "t").map(\.id) == first.map(\.id))
        #expect(!copy.hasEdit(ofToolUse: "t2"), "a copy keeps its own answers")
        // A change made around `record` is seen too.
        p.files["Sources/a.swift"] = nil
        #expect(!p.hasEdit(ofToolUse: "t") && p.hasEdit(ofToolUse: "t2"))
        #expect(p.edits(ofToolUse: "none").isEmpty)
    }

    @Test func recordIgnoresPathsOutsideRoot() {
        var p = ProjectLedger(projectRoot: root)
        let r = p.record(.edit(filePath: "/etc/hosts", originalFile: "a\n", hunks: hunks("a\n", "b\n")),
                         author: A, toolUseID: nil, date: Date())
        #expect(r.isEmpty)
        #expect(p.files.isEmpty)
        #expect(p.record(.message("x"), author: A, toolUseID: nil, date: Date()).isEmpty)
        #expect(p.record(.none, author: A, toolUseID: nil, date: Date()).isEmpty)
    }

    @Test func recordUsesRelativePaths() {
        var p = ProjectLedger(projectRoot: root)
        let r = edit(&p, "Sources/a.swift", "1\n2\n", "1\nX\n", A)
        #expect(r.count == 1)
        #expect(r[0].path == "Sources/a.swift")
        #expect(p.files["Sources/a.swift"]?.text.text == "1\nX\n")
    }

    @Test func writeCreateOwnsEverything() {
        var p = ProjectLedger(projectRoot: root)
        let path = root.appendingPathComponent("new.txt").path
        let r = p.record(.write(filePath: path, isCreate: true, content: "a\nb\n", originalFile: nil, hunks: []),
                         author: A, toolUseID: nil, date: Date())
        #expect(r.count == 1)
        #expect(p.files["new.txt"]?.lineOwners() == [r[0].id, r[0].id])
    }

    @Test func writeUpdateWithTrailingNewlineChangeLeavesOneRecord() {
        var p = ProjectLedger(projectRoot: root)
        let path = root.appendingPathComponent("w.txt").path
        let r = p.record(.write(filePath: path, isCreate: false, content: "a\nb\n", originalFile: "a\nb",
                                hunks: hunks("a\nb", "a\nb\n")),
                         author: A, toolUseID: "tool-1", date: Date())
        #expect(p.files["w.txt"]?.text.text == "a\nb\n")
        #expect(r.count == 1)
        #expect(r[0].toolUseID == "tool-1")
        #expect(p.files["w.txt"]?.edits.count == 1)
        #expect(p.files["w.txt"]?.edits.filter { $0.author == A && $0.toolUseID == "tool-1" }.count == 1)
    }

    @Test func changedFilesListsDistinctAuthorsInOrder() {
        var p = ProjectLedger(projectRoot: root)
        _ = edit(&p, "b.txt", "1\n", "2\n", A)
        _ = edit(&p, "a.txt", "1\n2\n3\n", "1\nX\n3\n", A)
        _ = edit(&p, "a.txt", "1\nX\n3\n", "1\nX\nY\n", B)
        _ = edit(&p, "a.txt", "1\nX\nY\n", "1\nX\nZ\n", A)
        #expect(p.changedFiles() == [ChangedFile(path: "a.txt", authors: [A, B]), ChangedFile(path: "b.txt", authors: [A])])
    }

    @Test func keepRemovesFileFromChangedFiles() {
        var p = ProjectLedger(projectRoot: root)
        let r = edit(&p, "a.txt", "1\n", "2\n", A)
        p.files["a.txt"]!.keep(r[0].id)
        #expect(p.changedFiles().isEmpty)
    }

    @Test func recordFallsBackToDiskOnBadHunks() throws {
        var p = ProjectLedger(projectRoot: root)
        let url = root.appendingPathComponent("Sources/c.swift")
        try "1\nREAL\n3\n".write(to: url, atomically: true, encoding: .utf8)
        let bad = [PatchHunk(oldStart: 1, oldLines: 1, newStart: 1, newLines: 1, lines: ["-nope", "+X"])]
        let r = p.record(.edit(filePath: url.path, originalFile: "1\n2\n3\n", hunks: bad), author: A, toolUseID: "t", date: Date())
        #expect(p.files["Sources/c.swift"]?.text.text == "1\nREAL\n3\n")
        #expect(r.last?.author == A)
        #expect(!r.isEmpty)
    }

    @Test func saveLoadRoundTrip() throws {
        var p = ProjectLedger(projectRoot: root)
        _ = edit(&p, "a.txt", "1\n2\n", "1\nX\n", A)
        #expect(try JSONDecoder().decode(ProjectLedger.self, from: JSONEncoder().encode(p)) == p)
        let support = URL(fileURLWithPath: "/tmp/support")
        let s1 = ProjectLedger.storeURL(projectRoot: root, appSupport: support)
        #expect(s1 == ProjectLedger.storeURL(projectRoot: root, appSupport: support))
        #expect(s1 != ProjectLedger.storeURL(projectRoot: root.appendingPathComponent("other"), appSupport: support))
        #expect(s1.lastPathComponent == "ledger.json")
        #expect(s1.deletingLastPathComponent().lastPathComponent.count == 16)
        #expect(s1.path.hasPrefix("/tmp/support/Alloy/Projects/"))
    }

    @Test func saveLoadPreservesIdentity() throws {
        var p = ProjectLedger(projectRoot: root)
        let e = edit(&p, "a.txt", "1\n2\n3\n", "1\nX\n3\n", A)[0].id
        _ = edit(&p, "a.txt", "1\nX\n3\n", "top\n1\nX\n3\n", B)
        let anchor = p.files["a.txt"]!.anchor(atOffset: 6, bias: .right)
        var loaded = try JSONDecoder().decode(ProjectLedger.self, from: JSONEncoder().encode(p))
        let direct = p.files["a.txt"]!.revertOutcomeForTest(e)
        let viaDisk = loaded.files["a.txt"]!.revertOutcomeForTest(e)
        #expect(direct == viaDisk)
        guard case .reverted(let text) = direct else { Issue.record("expected revert"); return }
        #expect(text == "top\n1\n2\n3\n")
        #expect(loaded.files["a.txt"]!.offset(of: anchor) == p.files["a.txt"]!.offset(of: anchor))
        _ = loaded.files["a.txt"]!.revert(e, date: Date())
        #expect(loaded.files["a.txt"]!.text.text == text)
    }
}

extension FileLedger {
    fileprivate func revertOutcomeForTest(_ id: UUID) -> RevertOutcome {
        var copy = self
        return copy.revert(id, date: Date(timeIntervalSince1970: 9))
    }
}

@Suite struct ProjectLedgerResolutionTests {
    /// A project on another host never consults this Mac's links: `resolvesOnDisk: false` is lexical only.
    @Test func relativePathResolvesLinksOnlyWhenAsked() throws {
        let scratch = TempDir("ledger-resolution", resolveSymlinks: true)
        let real = scratch.file("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = scratch.file("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try "x".write(to: real.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let viaLink = link.appendingPathComponent("a.txt").path
        #expect(ProjectLedger.relativePath(viaLink, root: real, resolvesOnDisk: true) == "a.txt")
        #expect(ProjectLedger.relativePath(viaLink, root: real, resolvesOnDisk: false) == nil)
    }

    /// A remote ledger knows the host's real root (`realRoots`): a path under it is the project's, a path elsewhere still is not.
    @Test func remoteLedgerMatchesTheHostsRealRoot() {
        let spelled = URL(fileURLWithPath: "/var/proj"), real = "/private/var/proj"
        #expect(ProjectLedger.relativePath(real + "/a/b.txt", root: spelled, resolvesOnDisk: false) == nil)
        #expect(ProjectLedger.relativePath(real + "/a/b.txt", root: spelled, resolvesOnDisk: false, realRoots: [real]) == "a/b.txt")
        #expect(ProjectLedger.relativePath("/var/proj/a/b.txt", root: spelled, resolvesOnDisk: false, realRoots: [real]) == "a/b.txt")
        #expect(ProjectLedger.relativePath("/private/var/other/a.txt", root: spelled, resolvesOnDisk: false, realRoots: [real]) == nil)
        var ledger = ProjectLedger(projectRoot: spelled, resolvesOnDisk: false)
        ledger.realRoots = [real]
        let recs = ledger.record(.write(filePath: real + "/n.txt", isCreate: true, content: "x\n", originalFile: nil, hunks: []),
                                 author: .session(UUID()), toolUseID: nil, date: Date())
        #expect(recs.count == 1 && ledger.files.keys.sorted() == ["n.txt"])
    }
}
