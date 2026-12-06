@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The tree's file operations (right-click menu, name prompt, trash and delete), on this Mac and on a remote host
/// (`TranslatingHost`: the project's path never exists on this disk, so a call that skips the host fails loudly).
@MainActor
@Suite struct FileTreeOpsTests {
    /// Records what the tree sends to the Trash, moving it into a folder of the test instead: the real Trash is never touched.
    final class FakeTrash: @unchecked Sendable {
        let folder = TempFiles.directory("alloy-fake-trash")
        private let lock = NSLock()
        private var items: [URL] = []
        var trashed: [URL] { lock.withLock { items } }
        func take(_ url: URL) throws {
            try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
            lock.withLock { items.append(url) }
        }
    }

    @MainActor private struct Fixture {
        let rig: Rig
        let window: TestWindow
        let trash: FakeTrash
        var workspace: Workspace { rig.workspace }
        var remote: Bool { !rig.workspace.host.fs.isLocal }
    }

    private func fixture(_ paths: [String], remote: Bool = false, expanded: Set<String> = []) async throws -> Fixture {
        let rig: Rig
        if remote {
            let (host, v, r) = TranslatingHost.make()
            rig = Rig(remote: (host, v, r))
        } else {
            rig = Rig()
        }
        for path in paths {
            let url = rig.realRoot.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "text of \(path)\n".write(to: url, atomically: true, encoding: .utf8)
        }
        let trash = FakeTrash()
        rig.workspace.trashLocalItem = { [trash] url in try trash.take(url) }
        await rig.workspace.restoreUIState()
        rig.workspace.expandedFolders = expanded
        rig.workspace.setMode(.code)
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { !rig.workspace.fileTree.snapshot.children(of: "").isEmpty }
        for _ in 0..<4 { window.tick(); await Task.yield() }
        return Fixture(rig: rig, window: window, trash: trash)
    }

    private func settle(_ f: Fixture) async { for _ in 0..<4 { f.window.tick(); await Task.yield() } }

    private func rowPaths(_ f: Fixture) -> [String] {
        let rows = ((try? f.window.elements { ($0.identifier ?? "").hasPrefix("file-tree-row-") }) ?? [])
            .sorted { $0.frame.minY.value < $1.frame.minY.value }
        return rows.compactMap { $0.identifier?.dropFirst("file-tree-row-".count).description }
    }

    private func exists(_ f: Fixture, _ path: String) -> Bool {
        FileManager.default.fileExists(atPath: f.rig.realRoot.appendingPathComponent(path).path)
    }

    private func onDisk(_ f: Fixture, _ path: String) -> String? {
        try? String(contentsOf: f.rig.realRoot.appendingPathComponent(path), encoding: .utf8)
    }

    private func menuTitles(_ f: Fixture) -> [String] {
        (f.window.presentedMenu?.items ?? []).filter { $0.kind == .action }.map(\.title)
    }

    private func rightClickRow(_ f: Fixture, _ path: String) throws {
        try f.window.rightClick(f.window.element(identifier: "file-tree-row-\(path)"))
    }

    private func submit(_ f: Fixture, name: String) async throws {
        let prompt = try #require(f.workspace.treePrompt)
        prompt.name = name
        await f.workspace.submitTreePrompt()
        await settle(f)
    }

    private let rowMenu = ["New File\u{2026}", "New Folder\u{2026}", "Rename\u{2026}", "Move to Trash", "Reveal in Finder", "Copy Path",
                           "Copy Relative Path"]

    // MARK: - the menu

    @Test func aFileRowsMenuOffersEveryItem() async throws {
        let f = try await fixture(["src/a.swift", "z.txt"], expanded: ["src"])
        try rightClickRow(f, "src/a.swift")
        #expect(menuTitles(f) == rowMenu)
    }

    @Test func aFolderRowsMenuOffersEveryItem() async throws {
        let f = try await fixture(["src/a.swift", "z.txt"])
        try rightClickRow(f, "src")
        #expect(menuTitles(f) == rowMenu)
    }

    @Test func emptySpaceOffersNewFileAndNewFolderAtTheRoot() async throws {
        let f = try await fixture(["a.swift"])
        let tree = try f.window.element(identifier: "file-tree").frame
        f.window.rightClick(at: Point(x: Pixels((tree.minX.value + tree.maxX.value) / 2), y: Pixels(tree.maxY.value - 20)))
        #expect(menuTitles(f) == ["New File\u{2026}", "New Folder\u{2026}"])
        try f.window.chooseMenuItem("New File\u{2026}")
        await settle(f)
        let prompt = try #require(f.workspace.treePrompt)
        #expect(prompt.kind == .newFile(parent: ""))
    }

    @Test func aRemoteWindowsMenuHasNoRevealAndSaysDelete() async throws {
        let f = try await fixture(["a.swift"], remote: true)
        #expect(f.remote)
        try rightClickRow(f, "a.swift")
        #expect(menuTitles(f) == ["New File\u{2026}", "New Folder\u{2026}", "Rename\u{2026}", "Delete\u{2026}", "Copy Path", "Copy Relative Path"])
    }

    @Test func copyPathAndCopyRelativePathPutTheTextOnTheClipboard() async throws {
        let f = try await fixture(["src/a.swift"], expanded: ["src"])
        try rightClickRow(f, "src/a.swift")
        try f.window.chooseMenuItem("Copy Relative Path")
        #expect(f.window.window.clipboard.read(String.self) == "src/a.swift")
        try rightClickRow(f, "src/a.swift")
        try f.window.chooseMenuItem("Copy Path")
        let path = try #require(f.window.window.clipboard.read(String.self))
        #expect(path.hasSuffix("/src/a.swift") && path.hasPrefix("/"))
        #expect(path == f.workspace.projectRoot.appendingPathComponent("src/a.swift").path)
    }

    @Test func revealInFinderHandsTheItemToTheHook() async throws {
        let f = try await fixture(["a.swift"])
        var revealed: [URL] = []
        let saved = FileTreeHooks.revealInFinder
        FileTreeHooks.revealInFinder = { revealed.append($0) }
        defer { FileTreeHooks.revealInFinder = saved }
        try rightClickRow(f, "a.swift")
        try f.window.chooseMenuItem("Reveal in Finder")
        #expect(revealed.map(\.path) == [f.workspace.projectRoot.appendingPathComponent("a.swift").path])
    }

    // MARK: - the name prompt

    @Test(arguments: [false, true]) func newFileInAFolderCreatesItThereAndOpensIt(remote: Bool) async throws {
        let f = try await fixture(["src/a.swift", "z.txt"], remote: remote)
        try rightClickRow(f, "src")
        try f.window.chooseMenuItem("New File\u{2026}")
        await settle(f)
        #expect(f.workspace.treePrompt?.kind == .newFile(parent: "src"))
        #expect((try? f.window.element(identifier: "file-tree-prompt-field")) != nil)
        f.window.typeText("new.swift")
        f.window.typeKey(.return)
        try await f.window.runUntil { f.workspace.codeLayout.focusedGroup.activeTab == "src/new.swift" }
        #expect(onDisk(f, "src/new.swift") == "", "an empty file, written through the host")
        #expect(f.workspace.treePrompt == nil, "the prompt closed")
        try await f.window.runUntil { f.workspace.focusedCodePane == f.workspace.defaultPane }
        #expect(f.workspace.fileTreeSelection == "src/new.swift", "the tree selects it")
        #expect(f.workspace.expandedFolders == ["src"], "and opened its folder")
        await settle(f)
        #expect(rowPaths(f) == ["src", "src/a.swift", "src/new.swift", "z.txt"])
        // The keyboard is in the new file's editor.
        f.window.typeText("x")
        await settle(f)
        #expect(try #require(f.workspace.document("src/new.swift")).buffer.snapshot().text.hasPrefix("x"))
    }

    @Test(arguments: [false, true]) func newFileOnAFileCreatesItBeside(remote: Bool) async throws {
        let f = try await fixture(["src/a.swift"], remote: remote, expanded: ["src"])
        f.workspace.beginNewFile(near: "src/a.swift")
        try await submit(f, name: "b.swift")
        #expect(onDisk(f, "src/b.swift") == "")
        #expect(f.workspace.fileTreeSelection == "src/b.swift")
    }

    @Test(arguments: [false, true]) func newFileWithNoRowCreatesItAtTheRoot(remote: Bool) async throws {
        let f = try await fixture(["src/a.swift"], remote: remote)
        f.workspace.beginNewFile(near: nil)
        try await submit(f, name: "top.txt")
        #expect(onDisk(f, "top.txt") == "")
        #expect(rowPaths(f) == ["src", "top.txt"])
    }

    @Test(arguments: [false, true]) func newFolderIsListedSelectedAndSurvivesARescan(remote: Bool) async throws {
        let f = try await fixture(["a.swift"], remote: remote)
        f.workspace.beginNewFolder(near: nil)
        try await submit(f, name: "docs")
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: f.rig.realRoot.appendingPathComponent("docs").path, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(rowPaths(f) == ["docs", "a.swift"], "an empty folder is listed")
        #expect(f.workspace.fileTreeSelection == "docs")
        await f.workspace.refreshFileTreeNow()
        await settle(f)
        #expect(rowPaths(f) == ["docs", "a.swift"], "a rescan keeps it while the host has it")
        // A new file made inside it lands in it.
        f.workspace.beginNewFile(near: "docs")
        try await submit(f, name: "n.md")
        #expect(onDisk(f, "docs/n.md") == "")
        #expect(rowPaths(f) == ["docs", "docs/n.md", "a.swift"])
    }

    @Test func anEmptyFolderThatLeavesTheDiskLeavesTheTree() async throws {
        let f = try await fixture(["a.swift"])
        f.workspace.beginNewFolder(near: nil)
        try await submit(f, name: "docs")
        try FileManager.default.removeItem(at: f.rig.realRoot.appendingPathComponent("docs"))
        await f.workspace.refreshFileTreeNow()
        await settle(f)
        #expect(rowPaths(f) == ["a.swift"])
    }

    @Test func aBadNameKeepsThePromptOpenWithTheReason() async throws {
        let f = try await fixture(["a.swift"])
        f.workspace.beginNewFile(near: nil)
        try await submit(f, name: "")
        #expect(f.workspace.treePrompt?.error == "Enter a name.")
        try await submit(f, name: "a.swift")
        #expect(f.workspace.treePrompt?.error?.contains("already exists") == true)
        try await submit(f, name: "x/y")
        #expect(f.workspace.treePrompt?.error?.contains("not a valid name") == true)
        #expect(exists(f, "x") == false)
        #expect(onDisk(f, "a.swift") == "text of a.swift\n", "the existing file is untouched")
        f.workspace.cancelTreePrompt()
        #expect(f.workspace.treePrompt == nil)
    }

    @Test func escapeCancelsThePrompt() async throws {
        let f = try await fixture(["a.swift"])
        f.workspace.beginNewFile(near: nil)
        await settle(f)
        f.window.typeKey(.escape)
        await settle(f)
        #expect(f.workspace.treePrompt == nil)
    }

    // MARK: - rename

    @Test func renameStartsWithTheNameWithoutItsExtensionSelected() async throws {
        let f = try await fixture(["src/App.swift", ".env", "archive.tar.gz", "README"])
        f.workspace.beginRename("src/App.swift")
        #expect(f.workspace.treePrompt?.name == "App.swift" && f.workspace.treePrompt?.selection == 0..<3)
        f.workspace.beginRename(".env")
        #expect(f.workspace.treePrompt?.selection == 0..<4, "a dotfile has no extension")
        f.workspace.beginRename("archive.tar.gz")
        #expect(f.workspace.treePrompt?.selection == 0..<11)
        f.workspace.beginRename("README")
        #expect(f.workspace.treePrompt?.selection == 0..<6)
        f.workspace.beginRename("src")
        #expect(f.workspace.treePrompt?.selection == 0..<3, "a folder's whole name")
    }

    @Test(arguments: [false, true]) func renamingAFileMovesItAndItsOpenTabKeepsTheUnsavedText(remote: Bool) async throws {
        let f = try await fixture(["a.swift", "b.swift"], remote: remote)
        let pane = f.workspace.defaultPane
        await f.workspace.open("a.swift", in: pane)
        await f.workspace.open("b.swift", in: pane)
        let doc = try #require(f.workspace.document("a.swift"))
        doc.buffer.replace(0..<0, with: "typed ")
        #expect(doc.isDirty)
        f.workspace.beginRename("a.swift")
        try await submit(f, name: "c.swift")
        #expect(!exists(f, "a.swift") && exists(f, "c.swift"))
        #expect(f.workspace.treePrompt == nil)
        #expect(f.workspace.codeLayout.focusedGroup.tabs == ["c.swift", "b.swift"], "the tab stays where it was")
        #expect(f.workspace.codeLayout.focusedGroup.activeTab == "b.swift", "and the active tab is unchanged")
        #expect(f.workspace.document("a.swift") == nil)
        let moved = try #require(f.workspace.document("c.swift"))
        #expect(moved.buffer.snapshot().text.hasPrefix("typed text of a.swift"), "the unsaved text came along")
        #expect(onDisk(f, "c.swift")?.hasPrefix("typed ") == true)
        #expect(f.workspace.fileTreeSelection == "c.swift" || f.workspace.fileTreeSelection == "b.swift")
        #expect(rowPaths(f) == ["b.swift", "c.swift"])
    }

    @Test func renamingAFolderMovesTheTabsUnderIt() async throws {
        let f = try await fixture(["src/a.swift", "src/lib/b.swift", "z.txt"], expanded: ["src", "src/lib"])
        let pane = f.workspace.defaultPane
        await f.workspace.open("src/a.swift", in: pane)
        await f.workspace.open("src/lib/b.swift", in: pane)
        f.workspace.beginRename("src")
        try await submit(f, name: "core")
        #expect(f.workspace.codeLayout.focusedGroup.tabs == ["core/a.swift", "core/lib/b.swift"])
        #expect(f.workspace.codeLayout.focusedGroup.activeTab == "core/lib/b.swift")
        #expect(onDisk(f, "core/lib/b.swift") == "text of src/lib/b.swift\n")
        #expect(!exists(f, "src"))
    }

    @Test func renameRefusesAClashAndKeepsTheName() async throws {
        let f = try await fixture(["a.swift", "b.swift"])
        f.workspace.beginRename("a.swift")
        try await submit(f, name: "b.swift")
        #expect(f.workspace.treePrompt?.error?.contains("already exists") == true)
        #expect(exists(f, "a.swift") && onDisk(f, "b.swift") == "text of b.swift\n")
        // Returning the same name just closes the prompt.
        f.workspace.beginRename("a.swift")
        try await submit(f, name: "a.swift")
        #expect(f.workspace.treePrompt == nil)
    }

    @Test func renameThroughTheMenuAndTheField() async throws {
        let f = try await fixture(["a.swift"])
        try rightClickRow(f, "a.swift")
        try f.window.chooseMenuItem("Rename\u{2026}")
        await settle(f)
        #expect(f.workspace.treePrompt?.kind == .rename(path: "a.swift"))
        f.window.typeKey("a", modifierFlags: [.command])
        f.window.typeText("z.swift")
        f.window.typeKey(.return)
        try await f.window.runUntil { self.exists(f, "z.swift") }
        #expect(!exists(f, "a.swift"))
    }

    // MARK: - delete

    @Test func moveToTrashOnThisMacGoesAtOnceWithNoQuestion() async throws {
        let f = try await fixture(["a.swift", "b.swift"])
        await f.workspace.open("a.swift", in: f.workspace.defaultPane)
        try rightClickRow(f, "a.swift")
        try f.window.chooseMenuItem("Move to Trash")
        try await f.window.runUntil { !self.exists(f, "a.swift") }
        await settle(f)
        #expect(f.workspace.treePrompt == nil, "no confirmation")
        #expect(f.trash.trashed.map(\.lastPathComponent) == ["a.swift"], "through the Trash hook, not a delete")
        #expect(f.workspace.codeLayout.focusedGroup.tabs.isEmpty, "its tab closed")
        #expect(f.workspace.document("a.swift") == nil)
        #expect(rowPaths(f) == ["b.swift"])
    }

    @Test func trashingAFolderClosesTheTabsUnderIt() async throws {
        let f = try await fixture(["src/a.swift", "src/b.swift", "z.txt"], expanded: ["src"])
        let pane = f.workspace.defaultPane
        await f.workspace.open("src/a.swift", in: pane)
        await f.workspace.open("z.txt", in: pane)
        f.workspace.beginTrash("src")
        try await f.window.runUntil { !self.exists(f, "src") }
        await settle(f)
        #expect(f.workspace.codeLayout.focusedGroup.tabs == ["z.txt"])
        #expect(rowPaths(f) == ["z.txt"])
    }

    @Test func aDirtyBufferAsksBeforeTheTrashAndDiscardingNeverRecreatesTheFile() async throws {
        let f = try await fixture(["a.swift"])
        await f.workspace.open("a.swift", in: f.workspace.defaultPane)
        try #require(f.workspace.document("a.swift")).buffer.replace(0..<0, with: "dirty ")
        f.workspace.beginTrash("a.swift")
        await settle(f)
        let prompt = try #require(f.workspace.treePrompt)
        #expect(prompt.kind == .confirmDelete(path: "a.swift") && prompt.question.contains("a.swift") && prompt.question.contains("unsaved"))
        #expect(exists(f, "a.swift"), "nothing happens until the answer")
        // Cancel keeps everything.
        f.workspace.cancelTreePrompt()
        #expect(exists(f, "a.swift") && f.workspace.document("a.swift")?.isDirty == true)
        // Confirm trashes and drops the buffer.
        f.workspace.beginTrash("a.swift")
        await f.workspace.submitTreePrompt()
        await settle(f)
        #expect(!exists(f, "a.swift") && f.workspace.document("a.swift") == nil && f.workspace.codeLayout.focusedGroup.tabs.isEmpty)
        f.rig.clock.advance(by: 30)
        await settle(f)
        #expect(!exists(f, "a.swift"), "an autosave does not bring the file back")
    }

    @Test func aRemoteDeleteAsksFirstNamingTheItemThenDeletes() async throws {
        let f = try await fixture(["a.swift", "b.swift"], remote: true)
        await f.workspace.open("a.swift", in: f.workspace.defaultPane)
        try rightClickRow(f, "a.swift")
        try f.window.chooseMenuItem("Delete\u{2026}")
        await settle(f)
        let prompt = try #require(f.workspace.treePrompt)
        #expect(prompt.kind == .confirmDelete(path: "a.swift"))
        #expect(prompt.question.contains("a.swift") && prompt.question.contains("server"), "\(prompt.question)")
        #expect(exists(f, "a.swift"), "still there until confirmed")
        #expect(f.trash.trashed.isEmpty)
        try f.window.click(f.window.element(identifier: "file-tree-prompt-confirm"))
        try await f.window.runUntil { !self.exists(f, "a.swift") }
        await settle(f)
        #expect(f.trash.trashed.isEmpty, "a remote host has no Trash: it is deleted")
        #expect(f.workspace.treePrompt == nil)
        #expect(f.workspace.codeLayout.focusedGroup.tabs.isEmpty)
        #expect(rowPaths(f) == ["b.swift"])
    }

    @Test func cancellingARemoteDeleteDeletesNothing() async throws {
        let f = try await fixture(["a.swift"], remote: true)
        f.workspace.beginTrash("a.swift")
        await settle(f)
        try f.window.click(f.window.element(identifier: "file-tree-prompt-cancel"))
        await settle(f)
        #expect(f.workspace.treePrompt == nil && exists(f, "a.swift"))
    }

    @Test func aDeleteThatFailsKeepsTheTabs() async throws {
        let f = try await fixture(["a.swift"])
        f.workspace.trashLocalItem = { _ in throw CocoaError(.fileWriteNoPermission) }
        await f.workspace.open("a.swift", in: f.workspace.defaultPane)
        f.workspace.beginTrash("a.swift")
        try await f.window.runUntil { !f.workspace.errors.isEmpty }
        #expect(exists(f, "a.swift") && f.workspace.codeLayout.focusedGroup.tabs == ["a.swift"])
    }
    @Test func aConfirmedDeleteThatFailsIsShownOnceInThePromptNotAlsoAsAnError() async throws {
        let f = try await fixture(["a.swift"])
        f.workspace.trashLocalItem = { _ in throw CocoaError(.fileWriteNoPermission) }
        await f.workspace.open("a.swift", in: f.workspace.defaultPane)
        try #require(f.workspace.document("a.swift")).buffer.replace(0..<0, with: "dirty ")
        f.workspace.beginTrash("a.swift")
        await settle(f)
        await f.workspace.submitTreePrompt()
        #expect(f.workspace.treePrompt?.error?.contains("Can't delete") == true)
        #expect(f.workspace.errors.isEmpty, "\(f.workspace.errors)")
    }

    @Test func escapeCancelsADeletePromptAndReturnConfirmsIt() async throws {
        let f = try await fixture(["a.swift", "b.swift"], remote: true)
        f.workspace.beginTrash("a.swift")
        await settle(f)
        f.window.typeKey(.escape)
        await settle(f)
        #expect(f.workspace.treePrompt == nil && exists(f, "a.swift"), "Esc cancels")
        f.workspace.beginTrash("b.swift")
        await settle(f)
        f.window.typeKey(.return)
        try await f.window.runUntil { f.workspace.treePrompt == nil }
        #expect(!exists(f, "b.swift"), "Return confirms")
    }
}
