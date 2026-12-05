@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// Documents (open, save, save-as, rename, edit-apply, revert) through a host whose paths never exist locally.
@MainActor @Suite struct HostDocumentsTests {
    @MainActor final class Rig {
        let ws: Workspace
        let v: URL, r: URL
        let transports = ScriptedTransports()
        let support = TempDir("alloy-hostdocs")
        init() {
            let (host, v, r) = TranslatingHost.make()
            self.v = v; self.r = r
            let bag = transports
            ws = Workspace(projectRoot: v, appSupport: support.url, settings: AlloySettings(), host: host,
                           locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                           makeTransport: { _ in bag.make() })
        }
        func real(_ name: String) -> String { (try? String(contentsOf: r.appendingPathComponent(name), encoding: .utf8)) ?? "<missing>" }
        func text(_ path: String) -> String? { ws.document(path)?.buffer.snapshot().text }
    }

    @Test func openReadsThroughHost() async throws {
        let rig = Rig()
        try writeFile(rig.r, "a.swift", "let a = 1\n")
        await rig.ws.open("a.swift")
        #expect(rig.text("a.swift") == "let a = 1\n")
    }

    @Test func saveWritesThroughHost() async throws {
        let rig = Rig()
        try writeFile(rig.r, "a.swift", "let a = 1\n")
        await rig.ws.open("a.swift")
        let doc = try #require(rig.ws.document("a.swift"))
        _ = doc.buffer.replace(0..<0, with: "// hi\n")
        try await rig.ws.save("a.swift")
        #expect(rig.real("a.swift") == "// hi\nlet a = 1\n")
        #expect(!doc.isDirty)
    }

    @Test func saveRaceStillDetected() async throws {
        let rig = Rig()
        let old = "one\ntwo\nthree\nfour\nfive\n"
        try writeFile(rig.r, "a.swift", old)
        await rig.ws.open("a.swift")
        let doc = try #require(rig.ws.document("a.swift"))
        _ = doc.buffer.replace(0..<0, with: "typed\n")
        let gate = TestGate()
        rig.ws.closeGate = { _ in await gate.hold() }
        let saver = Task { try await rig.ws.save("a.swift") }
        await gate.waitUntilEntered()
        // Another program rewrites the file after the save took its snapshot and before it writes.
        try writeFile(rig.r, "a.swift", "one\ntwo\nthree\nfour\nFIVE changed\n")
        await gate.release()
        try await saver.value
        await rig.ws.settle()
        // The existing .changed outcome merged the outside change into the buffer; nothing was lost.
        #expect(rig.real("a.swift") == "typed\none\ntwo\nthree\nfour\nFIVE changed\n")
        #expect(rig.text("a.swift") == "typed\none\ntwo\nthree\nfour\nFIVE changed\n")
    }

    @Test func saveAsAndRenameThroughHost() async throws {
        let rig = Rig()
        try writeFile(rig.r, "a.swift", "let a = 1\n")
        await rig.ws.open("a.swift")
        let doc = try #require(rig.ws.document("a.swift"))
        _ = doc.buffer.replace(0..<0, with: "// x\n")
        try await rig.ws.saveAs("a.swift", to: rig.v.appendingPathComponent("b.swift"))
        #expect(rig.real("a.swift") == "// x\nlet a = 1\n")
        #expect(rig.real("b.swift") == "// x\nlet a = 1\n")
        #expect(rig.text("b.swift") == "// x\nlet a = 1\n")
        #expect(rig.ws.document("a.swift") == nil)
    }

    @Test func saveUntitledThroughHost() async throws {
        let rig = Rig()
        let pane = rig.ws.defaultPane
        let key = rig.ws.newUntitled(in: pane)
        let doc = try #require(rig.ws.document(key))
        _ = doc.buffer.replace(0..<0, with: "fresh\n")
        let outside = try await rig.ws.saveUntitled(key, to: rig.v.appendingPathComponent("n.txt"), in: pane)
        #expect(outside == nil)
        #expect(rig.real("n.txt") == "fresh\n")
    }

    @Test func applyToClosedFileThroughHost() async throws {
        let rig = Rig()
        try writeFile(rig.r, "a.swift", "hello world\n")
        let stamp = try #require(await rig.ws.host.fs.stamp(rig.v.appendingPathComponent("a.swift")))
        try await rig.ws.applyToClosedFile("a.swift", edits: [(range: 0..<5, text: "HELLO")], expectedStamp: stamp, group: nil)
        #expect(rig.real("a.swift") == "HELLO world\n")
    }

    @Test func revertThroughHost() async throws {
        let rig = Rig()
        let old = "one\ntwo\nthree\n", new = "one\nTWO\nthree\n"
        try writeFile(rig.r, "a.txt", old)
        await rig.ws.open("a.txt")
        _ = await rig.ws.newSession(name: "Ann")
        try writeFile(rig.r, "a.txt", new)
        let t = try #require(rig.transports.all.first)
        let hunks = Patch.diff(old: TextLines(old).lines, new: TextLines(new).lines, context: 0)
        await t.emit(.assistantBlock(messageID: "m1", block: .toolUse(id: "t1", name: "Edit", input: .object([:]))))
        await t.emit(.toolResult(ToolResultMessage(toolUseID: "t1", isError: false, text: "ok",
                                                   result: .edit(filePath: rig.v.appendingPathComponent("a.txt").path,
                                                                 originalFile: old, hunks: hunks))))
        await waitUntil("session record") { rig.ws.ledger.files["a.txt"]?.edits.isEmpty == false }
        await rig.ws.settle()
        let id = try #require(rig.ws.ledger.files["a.txt"]?.edits.first?.id)
        let outcome = await rig.ws.revert(edit: id, path: "a.txt")
        guard case .reverted = outcome else { Issue.record("not reverted: \(outcome)"); return }
        #expect(rig.real("a.txt") == old)
    }

    /// Forwards to a real host; `read` runs `afterRead` once the bytes are read, so a test can act mid-apply.
    struct HookedFS: HostFileSystem {
        let base: any HostFileSystem
        let afterRead: @Sendable () -> Void
        var isLocal: Bool { base.isLocal }
        func readForEditing(_ url: URL, limit: Int) async -> EditorFileRead { await base.readForEditing(url, limit: limit) }
        func read(_ url: URL, limit: Int?) async throws -> Data { let d = try await base.read(url, limit: limit); afterRead(); return d }
        func readBytes(_ url: URL, limit: Int) async throws -> [UInt8]? { try await base.readBytes(url, limit: limit) }
        func existingFiles(_ relative: [String], under root: URL) async -> [String] { await base.existingFiles(relative, under: root) }
        func walkFiles(under root: URL, skipping: Set<String>, maxPaths: Int) async -> (paths: [String], truncated: Bool) {
            await base.walkFiles(under: root, skipping: skipping, maxPaths: maxPaths)
        }
        func stamp(_ url: URL) async -> FileStamp? { await base.stamp(url) }
        func lstamp(_ url: URL) async -> FileStamp? { await base.lstamp(url) }
        func replaceAtomically(_ data: Data, at url: URL, unlessMovedFrom expected: FileStamp?) async throws -> ReplaceOutcome {
            try await base.replaceAtomically(data, at: url, unlessMovedFrom: expected)
        }
        func write(_ data: Data, to url: URL, mode: Int?) async throws { try await base.write(data, to: url, mode: mode) }
        func append(_ data: Data, to url: URL, mode: Int) async throws { try await base.append(data, to: url, mode: mode) }
        func list(_ dir: URL) async throws -> [HostDirEntry] { try await base.list(dir) }
        func kind(_ url: URL) async -> HostPathKind { await base.kind(url) }
        func isExecutable(_ url: URL) async -> Bool { await base.isExecutable(url) }
        func remove(_ url: URL) async throws { try await base.remove(url) }
        func move(_ from: URL, to: URL) async throws { try await base.move(from, to: to) }
        func createDirectory(_ url: URL) async throws { try await base.createDirectory(url) }
        func realpath(_ url: URL) async -> URL { await base.realpath(url) }
    }
    struct HookedHost: ProjectHost {
        let base: any ProjectHost
        let afterRead: @Sendable () -> Void
        var id: HostID { base.id }
        var fs: any HostFileSystem { HookedFS(base: base.fs, afterRead: afterRead) }
        var processes: any HostProcesses { base.processes }
        func changes(root: URL) -> any FileChangeSource { base.changes(root: root) }
        func projectStore(root: URL, appSupport: URL) -> URL { base.projectStore(root: root, appSupport: appSupport) }
        func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                    maxResults: Int) -> AsyncStream<SearchBatch> {
            base.search(root: root, query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated, maxResults: maxResults)
        }
    }

    @Test func fileDeletedMidApplyIsNotRecreated() async throws {
        let (inner, v, r) = TranslatingHost.make()
        let target = r.appendingPathComponent("a.swift")
        let host = HookedHost(base: inner, afterRead: { try? FileManager.default.removeItem(at: target) })
        let support = TempDir("alloy-hostdocs")
        let ws = Workspace(projectRoot: v, appSupport: support.url, settings: AlloySettings(), host: host)
        try writeFile(r, "a.swift", "hello world\n")
        let stamp = try #require(await inner.fs.stamp(v.appendingPathComponent("a.swift")))
        await #expect(throws: EditApplyError.self) {
            try await ws.applyToClosedFile("a.swift", edits: [(range: 0..<5, text: "HELLO")], expectedStamp: stamp, group: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }
}
