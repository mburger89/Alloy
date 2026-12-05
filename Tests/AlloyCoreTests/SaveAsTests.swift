@testable import AlloyCore
import Foundation
import AlloyTestSupport
import MetalUICodeBuffer
import Testing

/// `Workspace.saveAs`: inside the project the tab is replaced in place; outside, the copy is written and the tab stays.
@MainActor @Suite struct SaveAsTests {
    @MainActor final class Counter { var calls = 0 }

    private func open3(_ e: Env) async throws {
        for name in ["a.txt", "b.txt", "c.txt"] { e.write(name, "hello\n"); await e.ws.open(name) }
        _ = try #require(e.ws.document("b.txt")).buffer.replace(0..<0, with: "x")
    }

    @Test func insideTheProjectReplacesTheTabAtItsIndexAndClosesTheOriginal() async throws {
        let e = Env(); defer { e.cleanup() }
        try await open3(e)
        try await e.ws.saveAs("b.txt", to: e.ws.projectRoot.appendingPathComponent("copy.txt"))
        #expect(e.ws.tabs == ["a.txt", "copy.txt", "c.txt"])
        #expect(e.ws.activeTab == "copy.txt")
        #expect(e.ws.document("b.txt") == nil)
        #expect(e.read("b.txt") == "xhello\n")
        #expect(e.read("copy.txt") == "xhello\n")
    }

    @Test func ownPathIsAPlainFormattedSave() async throws {
        let e = Env(); defer { e.cleanup() }
        try await open3(e)
        let formats = Counter()
        e.ws.formatBeforeSave = { _ in formats.calls += 1 }
        try await e.ws.saveAs("b.txt", to: e.ws.projectRoot.appendingPathComponent("b.txt"))
        #expect(e.ws.tabs == ["a.txt", "b.txt", "c.txt"] && formats.calls == 1)
        #expect(e.read("b.txt") == "xhello\n")
    }

    @Test func outsideTheProjectWritesTheCopyAndKeepsTheTab() async throws {
        let e = Env(); defer { e.cleanup() }
        try await open3(e)
        let elsewhere = TempFiles.url("alloy-core-saveas", ext: ".txt")
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        try await e.ws.saveAs("b.txt", to: elsewhere)
        #expect(try String(contentsOf: elsewhere, encoding: .utf8) == "xhello\n")
        #expect(e.ws.tabs == ["a.txt", "b.txt", "c.txt"])
        #expect(e.ws.document("b.txt") != nil)
    }

    /// Master wrote with `String.write(atomically: true)`: onto a symlink that replaces the link with a regular file and
    /// leaves what it pointed at alone. The local branch keeps that exact call.
    @Test func localSaveAsOntoASymlinkReplacesTheLink() async throws {
        let e = Env(); defer { e.cleanup() }
        try await open3(e)
        let dir = TempDir("alloy-core-saveas-link")
        let real = dir.file("real.txt"), link = dir.file("link.txt")
        try "original".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try await e.ws.saveAs("b.txt", to: link)
        let attrs = try FileManager.default.attributesOfItem(atPath: link.path)
        #expect(attrs[.type] as? FileAttributeType == .typeRegular, "the link was replaced, not followed")
        #expect(try String(contentsOf: link, encoding: .utf8) == "xhello\n")
        #expect(try String(contentsOf: real, encoding: .utf8) == "original")
    }

    /// Save Untitled onto an existing symlink does the same.
    @Test func localSaveUntitledOntoASymlinkReplacesTheLink() async throws {
        let e = Env(); defer { e.cleanup() }
        let dir = TempDir("alloy-core-untitled-link")
        let real = dir.file("real.txt"), link = dir.file("link.txt")
        try "original".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let key = e.ws.newUntitled()
        _ = try #require(e.ws.document(key)).buffer.replace(0..<0, with: "fresh")
        _ = try await e.ws.saveUntitled(key, to: link, in: e.ws.defaultPane)
        let attrs = try FileManager.default.attributesOfItem(atPath: link.path)
        #expect(attrs[.type] as? FileAttributeType == .typeRegular)
        #expect(try String(contentsOf: link, encoding: .utf8) == "fresh")
        #expect(try String(contentsOf: real, encoding: .utf8) == "original")
    }

    /// A local store file is a plain `Data.write(options: .atomic)`: it replaces a link at the path (no follow) and the
    /// folder is created first.
    @Test func localStoreWriteIsAPlainAtomicWrite() async throws {
        let dir = TempDir("alloy-core-store")
        let real = dir.file("real.json"), store = dir.file("nested/deeper/ledger.json"), link = dir.file("claims.json")
        try "old".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try await Workspace.writeStoreFile(Data("new".utf8), to: link, host: LocalHost())
        #expect(try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType == .typeRegular)
        #expect(try String(contentsOf: link, encoding: .utf8) == "new")
        #expect(try String(contentsOf: real, encoding: .utf8) == "old")
        try await Workspace.writeStoreFile(Data("x".utf8), to: store, host: LocalHost())
        #expect(try String(contentsOf: store, encoding: .utf8) == "x")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.deletingLastPathComponent().path)
        #expect(leftovers == ["ledger.json"])
    }
}
