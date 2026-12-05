@testable import AlloyCore
import AlloyTestSupport
import Foundation
import MetalUICodeBuffer
import Testing

/// File index, tree and search over a host whose project root never exists on the local disk.
@MainActor
@Suite struct HostIndexSearchTests {
    private func workspace(_ host: any ProjectHost, _ root: URL, _ support: TempDir) -> Workspace {
        Workspace(projectRoot: root, appSupport: support.url, settings: AlloySettings(), host: host)
    }

    @Test func indexListsRealFilesUnderVirtualRootWithoutGit() async throws {
        let (host, v, r) = TranslatingHost.make()
        try writeFile(r, "src/a.swift", "a"); try writeFile(r, "b.txt", "b")
        try writeFile(r, "node_modules/x.js", "x"); try writeFile(r, ".build/y", "y")
        let index = FileIndex(root: v, host: host)
        await index.refresh()
        #expect(await index.paths() == ["b.txt", "src/a.swift"])
        #expect(await index.isTruncated == false)
    }

    @Test func indexListsRealFilesUnderVirtualRootWithGit() async throws {
        let (host, v, r) = TranslatingHost.make()
        try git(r, "init", "-q", "-b", "main")
        try writeFile(r, ".gitignore", "build/\n"); try writeFile(r, "build/out.o", "o")
        try writeFile(r, "src/a.swift", "a"); try writeFile(r, "tracked.txt", "t")
        try git(r, "add", "tracked.txt")
        try git(r, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "x")
        try FileManager.default.removeItem(at: r.appendingPathComponent("tracked.txt"))
        let index = FileIndex(root: v, host: host)
        await index.refresh()
        let paths = await index.paths()
        #expect(paths.sorted() == [".gitignore", "src/a.swift"])
    }

    @Test func treeExpandListsThroughHost() async throws {
        let (host, v, r) = TranslatingHost.make()
        let support = TempDir("alloy-support")
        try writeFile(r, "src/deep/a.swift", "a"); try writeFile(r, "top.txt", "t")
        let ws = workspace(host, v, support)
        await ws.refreshFileTreeNow()
        let snapshot = ws.fileTree.snapshot
        #expect(snapshot.children(of: "").map(\.path).sorted() == ["src", "top.txt"])
        #expect(snapshot.children(of: "src/deep").map(\.path) == ["src/deep/a.swift"])
    }

    @Test func searchFindsMatchInRealRoot() async throws {
        let (host, v, r) = TranslatingHost.make()
        let support = TempDir("alloy-support")
        try writeFile(r, "a.txt", "alpha needle\n"); try writeFile(r, "b.txt", "nothing\n")
        let ws = workspace(host, v, support)
        let model = ws.search
        model.setQuery(SearchQuery(text: "needle"))
        model.submit()
        await waitUntil("finished run") { model.facts != nil && !model.isRunning }
        #expect(model.groups.map(\.path) == ["a.txt"])
        #expect(model.facts?.totalMatches == 1)
    }

    @Test func searchOverlayStillWinsOverDisk() async throws {
        let (host, v, r) = TranslatingHost.make()
        try writeFile(r, "f.txt", "disk needle\n")
        let engine = SearchEngine(root: v, fs: host.fs)
        let overlay = CodeBuffer(utf8: Array("unsaved text\n".utf8)).snapshot()
        let stream = await engine.run(SearchQuery(text: "needle"), paths: ["f.txt"], indexTruncated: false,
                                      overlays: ["f.txt": overlay], extraExclude: [], maxResults: 100)
        var files: [SearchFileResult] = []
        for await batch in stream { files += batch.files }
        #expect(files.isEmpty)
    }

    @Test func searchSkipsBinaryAndOversizedFilesThroughHost() async throws {
        let (host, v, r) = TranslatingHost.make()
        try writeFile(r, "ok.txt", "needle\n")
        try Data("needle\0bin".utf8).write(to: r.appendingPathComponent("bin.dat"))
        try writeFile(r, "big.txt", "needle " + String(repeating: "x", count: 200))
        var limits = SearchLimits(); limits.maxFileBytes = 100
        let engine = SearchEngine(root: v, fs: host.fs, limits: limits)
        let stream = await engine.run(SearchQuery(text: "needle"), paths: ["bin.dat", "big.txt", "ok.txt"],
                                      indexTruncated: false, overlays: [:], extraExclude: [], maxResults: 100)
        var files: [SearchFileResult] = []
        var facts: SearchSummaryFacts?
        for await batch in stream { files += batch.files; if let f = batch.finished { facts = f } }
        #expect(files.map(\.path) == ["ok.txt"])
        #expect(facts?.skipped == 2)
    }

    @Test func fifoInTripwireRootIsNotIndexedAndSearchFinishes() async throws {
        let (host, v, r) = TranslatingHost.make()
        let support = TempDir("alloy-support")
        try writeFile(r, "a.txt", "needle\n")
        #expect(mkfifo(r.appendingPathComponent("pipe").path, 0o644) == 0)
        let index = FileIndex(root: v, host: host)
        await index.refresh()
        #expect(await index.paths() == ["a.txt"])
        // Search is handed the fifo anyway (a stale index): it is skipped, not opened.
        let engine = SearchEngine(root: v, fs: host.fs)
        let stream = await engine.run(SearchQuery(text: "needle"), paths: ["a.txt", "pipe"], indexTruncated: false,
                                      overlays: [:], extraExclude: [], maxResults: 100)
        var files: [SearchFileResult] = []
        var facts: SearchSummaryFacts?
        for await batch in stream { files += batch.files; if let f = batch.finished { facts = f } }
        #expect(files.map(\.path) == ["a.txt"])
        #expect(facts?.skipped == 1)
        _ = support
    }

    @Test func symlinkToDevZeroIsSkippedBySearchAndReadBytesIsNil() async throws {
        let (host, v, r) = TranslatingHost.make()
        try writeFile(r, "a.txt", "needle\n")
        try FileManager.default.createSymbolicLink(atPath: r.appendingPathComponent("zero").path, withDestinationPath: "/dev/zero")
        #expect(try await host.fs.readBytes(v.appendingPathComponent("zero"), limit: 1_000_000) == nil)
        let engine = SearchEngine(root: v, fs: host.fs)
        let stream = await engine.run(SearchQuery(text: "needle"), paths: ["a.txt", "zero"], indexTruncated: false,
                                      overlays: [:], extraExclude: [], maxResults: 100)
        var files: [SearchFileResult] = []
        var facts: SearchSummaryFacts?
        for await batch in stream { files += batch.files; if let f = batch.finished { facts = f } }
        #expect(files.map(\.path) == ["a.txt"])
        #expect(facts?.skipped == 1)
    }

    @Test func readBytesIsNilForAFifoWithoutBlocking() async throws {
        let (host, v, r) = TranslatingHost.make()
        #expect(mkfifo(r.appendingPathComponent("pipe").path, 0o644) == 0)
        #expect(try await host.fs.readBytes(v.appendingPathComponent("pipe"), limit: 1_000_000) == nil)
    }

    @Test func readBytesReadsRegularFilesUpToTheLimit() async throws {
        let (host, v, r) = TranslatingHost.make()
        try writeFile(r, "f.txt", "hello"); try writeFile(r, "empty.txt", "")
        #expect(try await host.fs.readBytes(v.appendingPathComponent("f.txt"), limit: 5) == Array("hello".utf8))
        #expect(try await host.fs.readBytes(v.appendingPathComponent("f.txt"), limit: 4) == nil)
        #expect(try await host.fs.readBytes(v.appendingPathComponent("empty.txt"), limit: 4) == [])
        #expect(try await host.fs.readBytes(v.appendingPathComponent("missing"), limit: 4) == nil)
    }

    @Test func restoreUIStateKeepsOnlyFoldersThatExistOnTheHost() async throws {
        let (host, v, r) = TranslatingHost.make()
        let support = TempDir("alloy-support")
        try writeFile(r, "src/a.swift", "a")
        let ws = workspace(host, v, support)
        var saved = UIState.defaults
        saved.expandedFolders = ["src", "gone"]
        try UIStateFile.save(saved, to: ws.uiStateURL)
        await ws.restoreUIState()
        #expect(ws.expandedFolders == ["src"])
    }

    @Test func restoredFolderExistenceThroughHost() async throws {
        let (host, v, r) = TranslatingHost.make()
        try writeFile(r, "src/a.swift", "a"); try writeFile(r, "keep.txt", "k")
        let found = await Workspace.existing(files: ["keep.txt", "src/a.swift", "gone.txt", "src"],
                                             folders: ["src", "keep.txt", "gone"], under: v, fs: host.fs)
        #expect(found.files == ["keep.txt", "src/a.swift"])
        #expect(found.folders == ["src"])
    }
}
