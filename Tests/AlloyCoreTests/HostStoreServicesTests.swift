@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// The shared project store and the knowledge and plugin services, on a host whose paths never exist locally. The AlloyKit
/// half (plugin project access, composer, rename) is in AlloyKitTests/HostStoreServicesKitTests.swift.
@MainActor @Suite struct HostStoreServicesTests {
    private let support = TempDir("alloy-hoststore")

    private func make(_ host: TranslatingHost, _ v: URL) -> Workspace {
        Workspace(projectRoot: v, appSupport: v.deletingLastPathComponent().appendingPathComponent("store"), settings: AlloySettings(),
                  host: host, locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in ScriptedTransport() })
    }

    private func realStore(_ r: URL) -> URL { r.deletingLastPathComponent().appendingPathComponent("store") }

    private func storeFile(_ r: URL, _ name: String) -> URL? {
        let base = realStore(r)
        guard let e = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in e where url.lastPathComponent == name { return url }
        return nil
    }

    @Test func sharedStoreWritesThroughHost() async throws {
        let (host, v, r) = TranslatingHost.make()
        try "one\n".write(to: r.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let ws = make(host, v)
        #expect(ws.storeDirectory.path.hasPrefix(v.deletingLastPathComponent().path + "/store"))
        await ws.prepareStore()
        _ = await ws.newSession(name: "Ann")
        await ws.appendToLedger("a.txt", saved: nil, edits: [(.outside, "two\n")])
        await ws.settle()
        let sessions = try #require(storeFile(r, "sessions.json"), "sessions.json is under the host's store")
        let ledger = try #require(storeFile(r, "ledger.json"), "ledger.json is under the host's store")
        #expect(try Data(contentsOf: sessions).count > 2)
        #expect(try Data(contentsOf: ledger).count > 2)
        #expect(!FileManager.default.fileExists(atPath: ws.storeDirectory.path), "nothing was written at the virtual path")

        // A second window on the same host reads it back through the host.
        let again = make(host, v)
        #expect(again.records.isEmpty)
        await again.prepareStore()
        #expect(again.records.count == 1)
        #expect(again.ledger.files["a.txt"] != nil)
    }

    @Test func corruptStoreFileIsMovedAsideThroughHost() async throws {
        let (host, v, r) = TranslatingHost.make()
        let ws = make(host, v)
        let dir = realStore(r).appendingPathComponent(ws.storeDirectory.path.replacingOccurrences(of: v.deletingLastPathComponent().path + "/store/", with: ""))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "not json".write(to: dir.appendingPathComponent("claims.json"), atomically: true, encoding: .utf8)
        await ws.prepareStore()
        await ws.settle()
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names.contains { $0.hasPrefix("claims.json.corrupt-") })
        #expect(!names.contains("claims.json"))
        #expect(ws.errors.contains { $0.contains("claims.json") })
    }

    @Test func uiStateStaysLocal() {
        let (host, v, _) = TranslatingHost.make()
        let ws = make(host, v)
        let local = ProjectLedger.localStoreDirectory(projectRoot: v, host: host.id, appSupport: ws.appSupport)
        #expect(ws.uiStateURL == local.appendingPathComponent("ui-state.json"))
        #expect(ws.localStoreDirectory == local)
        // Keyed by the host as well: never the folder of a local project at the same path.
        #expect(ws.localStoreDirectory != ProjectLedger.storeURL(projectRoot: v, appSupport: ws.appSupport).deletingLastPathComponent())
        // The host's store is where it says; the app-local file is not in it unless the two happen to coincide.
        #expect(ws.storeDirectory == host.projectStore(root: v, appSupport: ws.appSupport))
        let localWs = Workspace(projectRoot: v, appSupport: support.url, settings: AlloySettings(), host: LocalHost())
        #expect(localWs.storeDirectory == localWs.localStoreDirectory)
    }

    @Test func pluginWriteRefusalUsesHostRealpath() async throws {
        let (host, v, r) = TranslatingHost.make()
        let outside = TempDir("alloy-outside")
        try FileManager.default.createSymbolicLink(at: r.appendingPathComponent("link"), withDestinationURL: outside.url)
        try FileManager.default.createDirectory(at: r.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let ws = make(host, v)
        #expect(await ws.pluginWriteRefusalOnHost(for: "link/x.txt") == .outsideProject)
        #expect(await ws.pluginWriteRefusalOnHost(for: ".git/hooks/pre-commit") == .protectedPath)
        #expect(await ws.pluginWriteRefusalOnHost(for: "fresh/dir/new.txt") == nil)
        guard case .success(let ok) = await ws.pluginResolveOnHost("fresh/new.txt") else { Issue.record("refused"); return }
        #expect(ok.url == v.appendingPathComponent("fresh/new.txt"))
    }

    @Test func noteStampsThroughHost() async throws {
        let (host, v, r) = TranslatingHost.make()
        try "hello\n".write(to: r.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let scope = KnowledgeScope(ownRoot: v.path)
        let expected = await host.fs.stamp(v.appendingPathComponent("a.txt"))
        #expect(expected != nil)
        let found = await Workspace.noteStamps(of: ["a.txt", "other.txt"], scope: scope, noted: ["a.txt"], host: host)
        #expect(found["a.txt"] == .some(expected))
        #expect(found["other.txt"] == nil)

        let resolved = try #require(await NotePath.resolve("a.txt", root: v, scope: scope, host: host))
        #expect(resolved.relative == "a.txt")
        let (stamp, outside) = await NotesTools.stamp(of: resolved, host: host)
        #expect(stamp == expected && !outside)
        guard case .text(let bytes, _) = await NotesTools.readServable(resolved, host: host) else { Issue.record("not served"); return }
        #expect(String(decoding: bytes, as: UTF8.self) == "hello\n")
        #expect(await NotePath.resolve("/etc/hosts", root: v, scope: scope, host: host) == nil)
    }

    // MARK: Data loss: a remote store written before it is loaded, or over a file that could not be read

    /// Forwards to a real host; `read` of a file named in `unreadable` throws.
    struct FlakyFS: HostFileSystem {
        let base: any HostFileSystem
        let unreadable: Set<String>
        var isLocal: Bool { base.isLocal }
        struct Boom: Error {}
        func readForEditing(_ url: URL, limit: Int) async -> EditorFileRead { await base.readForEditing(url, limit: limit) }
        func read(_ url: URL, limit: Int?) async throws -> Data {
            if unreadable.contains(url.lastPathComponent) { throw Boom() }
            return try await base.read(url, limit: limit)
        }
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
    struct FlakyHost: ProjectHost {
        let base: any ProjectHost
        let unreadable: Set<String>
        var id: HostID { base.id }
        var fs: any HostFileSystem { FlakyFS(base: base.fs, unreadable: unreadable) }
        var processes: any HostProcesses { base.processes }
        func changes(root: URL) -> any FileChangeSource { base.changes(root: root) }
        func projectStore(root: URL, appSupport: URL) -> URL { base.projectStore(root: root, appSupport: appSupport) }
        func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                    maxResults: Int) -> AsyncStream<SearchBatch> {
            base.search(root: root, query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated, maxResults: maxResults)
        }
    }

    @Test func writesBeforePrepareDoNotReplaceTheSharedStore() async throws {
        let (host, v, r) = TranslatingHost.make()
        try "one\n".write(to: r.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "two\n".write(to: r.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let first = make(host, v)
        await first.prepareStore()
        _ = await first.newSession(name: "Ann")
        await first.appendToLedger("a.txt", saved: nil, edits: [(.outside, "changed\n")])
        await first.settle()

        // A second window mutates and persists before its store has loaded.
        let second = make(host, v)
        second.persistLedger()
        second.persistSessions()
        await second.settle()
        _ = await second.newSession(name: "Bob")
        await second.appendToLedger("b.txt", saved: nil, edits: [(.outside, "changed\n")])
        await second.prepareStore()
        await second.settle()

        let third = make(host, v)
        await third.prepareStore()
        #expect(Set(third.records.map(\.name)) == ["Ann", "Bob"])
        #expect(third.ledger.files["a.txt"] != nil)
        #expect(third.ledger.files["b.txt"] != nil)
    }

    @Test func unreadableStoreFileIsNeverOverwritten() async throws {
        let (inner, v, r) = TranslatingHost.make()
        try "one\n".write(to: r.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let first = make(inner, v)
        await first.prepareStore()
        await first.appendToLedger("a.txt", saved: nil, edits: [(.outside, "changed\n")])
        await first.settle()
        let ledgerURL = try #require(storeFile(r, "ledger.json"))
        let before = try Data(contentsOf: ledgerURL)

        let flaky = FlakyHost(base: inner, unreadable: ["ledger.json"])
        let ws = Workspace(projectRoot: v, appSupport: v.deletingLastPathComponent().appendingPathComponent("store"),
                           settings: AlloySettings(), host: flaky, locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                           makeTransport: { _ in ScriptedTransport() })
        await ws.prepareStore()
        #expect(ws.errors.contains { $0.contains("ledger.json") })
        await ws.appendToLedger("a.txt", saved: nil, edits: [(.outside, "again\n")])
        _ = await ws.newSession(name: "Zed")
        await ws.settle()
        #expect(try Data(contentsOf: ledgerURL) == before, "the unreadable ledger was left alone")
        // The other files are still written.
        let sessions = try #require(storeFile(r, "sessions.json"))
        #expect(try String(contentsOf: sessions, encoding: .utf8).contains("Zed"))
    }

    @Test func unreadableLegacyNotesAreNotMarkedImported() async throws {
        let (inner, v, _) = TranslatingHost.make()
        // The app-local pool needs a real folder, so this workspace's support folder is a local one.
        let seed = Workspace(projectRoot: v, appSupport: support.url, settings: AlloySettings(), host: inner)
        let dir = seed.storeDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(NotesStore()).write(to: dir.appendingPathComponent("notes.json"))

        let flaky = FlakyHost(base: inner, unreadable: ["notes.json"])
        let blocked = Workspace(projectRoot: v, appSupport: support.url, settings: AlloySettings(), host: flaky,
                                locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in ScriptedTransport() })
        await blocked.prepareStore()
        let pool = try #require(blocked.pool)
        // A remote project's pool key is namespaced by its host (`toPool`).
        #expect(!pool.isImported(blocked.toPool(blocked.knowledgeScope.ownRoot)), "an unreadable legacy file is not an empty one")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes.json").path))

        // Once it can be read, the import runs and the project is marked.
        let ok = Workspace(projectRoot: v, appSupport: support.url, settings: AlloySettings(), host: inner,
                           locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in ScriptedTransport() })
        await ok.prepareStore()
        #expect(ok.pool?.isImported(ok.toPool(ok.knowledgeScope.ownRoot)) == true)
    }
}
