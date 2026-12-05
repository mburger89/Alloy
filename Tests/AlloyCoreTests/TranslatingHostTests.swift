@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

@Suite struct TranslatingHostTests {
    @Test func virtualRootNeverExistsOnDisk() {
        let (_, virtualRoot, _) = TranslatingHost.make()
        #expect(FileManager.default.fileExists(atPath: virtualRoot.path) == false)
    }

    @Test func writesLandInRealRoot() async throws {
        let (host, v, r) = TranslatingHost.make()
        try await host.fs.write(Data("hi".utf8), to: v.appendingPathComponent("a.txt"), mode: nil)
        #expect(try String(contentsOf: r.appendingPathComponent("a.txt"), encoding: .utf8) == "hi")
        #expect(await host.fs.kind(v.appendingPathComponent("a.txt")) == .file)
        #expect(FileManager.default.fileExists(atPath: v.path) == false)
    }

    @Test func listReturnsVirtualNames() async throws {
        let (host, v, r) = TranslatingHost.make()
        try writeFile(r, "sub/x.txt", "x"); try writeFile(r, "b.txt", "b")
        let names = try await host.fs.list(v).map(\.name).sorted()
        #expect(names == ["b.txt", "sub"])
        #expect(try await host.fs.list(v).first { $0.name == "sub" }?.isDirectory == true)
    }

    @Test func realpathKeepsVirtualRootForm() async throws {
        let (host, v, r) = TranslatingHost.make()
        try writeFile(r, "sub/keep.txt", "k"); try writeFile(r, "a.txt", "a")
        let resolved = await host.fs.realpath(v.appendingPathComponent("sub/../a.txt"))
        #expect(resolved.path == v.path + "/a.txt")
    }

    @Test func changesEmitVirtualPaths() async throws {
        let (host, v, r) = TranslatingHost.make()
        let stream = host.changes(root: v).changes()
        let found = Task { () -> Bool in
            for await batch in stream where batch.contains(v.path + "/x") { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(500))
        try writeFile(r, "x", "1")
        let result = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await found.value }
            group.addTask { try? await Task.sleep(for: .seconds(20)); found.cancel(); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(result)
    }

    @Test func gitCwdIsTranslated() async throws {
        let (host, v, r) = TranslatingHost.make()
        try git(r, "init", "-q", "-b", "main")
        let run = await host.processes.git(["rev-parse", "--show-toplevel"], in: v, stdin: nil, readOnly: true,
                                           terminateAfter: 10, killAfter: 12)
        #expect(run.status == 0)
        #expect(String(decoding: run.stdout, as: UTF8.self) == v.path + "\n")
    }

    @Test func idIsRemoteSoNothingTakesTheLocalFastPath() {
        #expect(TranslatingHost.make().host.id == .remote(alias: "tripwire"))
    }

    @Test func optionArgumentsAndStderrAreTranslated() async {
        let (host, v, r) = TranslatingHost.make()
        let run = await host.processes.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "echo \"$0\" >&2; echo \"$1\"", "--dir=" + v.path, "x"],
                                           cwd: v.deletingLastPathComponent().appendingPathComponent("proj"), stdin: nil,
                                           environment: nil, terminateAfter: 10, killAfter: 12)
        _ = r
        #expect(run.status == 0)
        #expect(String(decoding: run.stderr, as: UTF8.self) == "--dir=" + v.path + "\n")
    }

    @Test func projectStoreIsVirtual() {
        let (host, v, _) = TranslatingHost.make()
        let store = host.projectStore(root: v, appSupport: v.deletingLastPathComponent().appendingPathComponent("store"))
        #expect(store.path.hasPrefix(v.deletingLastPathComponent().path + "/store"))
    }

    @MainActor @Test func workspaceWriteFileGoesThroughTheHost() async throws {
        let (host, v, r) = TranslatingHost.make()
        let support = TempDir("alloy-support")
        try writeFile(r, "a.txt", "old")
        let ws = Workspace(projectRoot: v, appSupport: support.url, settings: AlloySettings(), host: host)
        let stamp = await host.fs.stamp(v.appendingPathComponent("a.txt"))
        let aborted = try await ws.writeFile(Data("new".utf8), v.appendingPathComponent("a.txt"), stamp)
        #expect(aborted == false)
        #expect(try String(contentsOf: r.appendingPathComponent("a.txt"), encoding: .utf8) == "new")
        // A moved stamp aborts without writing.
        try writeFile(r, "a.txt", "other")
        let moved = try await ws.writeFile(Data("late".utf8), v.appendingPathComponent("a.txt"), stamp)
        #expect(moved == true)
        #expect(try String(contentsOf: r.appendingPathComponent("a.txt"), encoding: .utf8) == "other")
    }
}
