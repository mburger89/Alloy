@testable import AlloyCore
import AlloyTestSupport
import Foundation
import MetalUICodeBuffer
import Testing

/// Offline mode and takeover of a remote workspace, against `TranslatingHost` with a scripted link (no ssh).
@MainActor @Suite struct WorkspaceRemoteTests {
    @Test func theRigRemovesItsSupportFolder() {
        let rig = Rig()
        let dir = rig.support.url
        #expect(FileManager.default.fileExists(atPath: dir.path))
        rig.cleanUp()
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    /// A store write still running when the test ends must not bring the folder back.
    @Test func aLateStoreWriteDoesNotBringTheSupportFolderBack() async throws {
        let rig = Rig()
        let dir = rig.support.url
        try rig.write("a.swift", "let a = 1\n")
        await rig.ws.open("a.swift")
        await rig.ws.prepareStore()  // loaded: a persist writes (before this it is deferred, and the test would prove nothing)
        _ = rig.ws.document("a.swift")?.buffer.replace(0..<0, with: "// x\n")
        rig.ws.persistLedger()
        #expect(rig.ws.ledgerPersistCount > 0, "no ledger write was started, so there was nothing late to bring the folder back")
        // The clean-up ends after the workspace's detached writes have: whatever the late write did to the folder is done by then.
        await rig.cleanUp().value
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @MainActor final class Rig {
        let script = LinkScript()
        let clock = ManualClock()
        let changes = ScriptedChangeSource()
        let ws: Workspace
        let v: URL, r: URL
        /// Tracked by `TempFiles` for the life of the process (not a `TempDir`, whose `deinit` would untrack it, so a store write that
        /// lands after the test would leave the folder behind): `cleanUp` removes it now and the process exit removes what is left.
        let support = Support(url: TempFiles.directory("alloy-remote-ws"))
        struct Support { let url: URL }
        let reconnecting = Workspace.reconnectingReason(to: "tripwire")
        /// Other windows on the same store (`sibling(of:)`), which write into it too.
        var siblings: [Workspace] = []

        init() {
            let (inner, v, r) = TranslatingHost.make()
            self.v = v; self.r = r
            let transports = ScriptedTransports(), source = changes
            ws = Workspace(projectRoot: v, appSupport: support.url, settings: AlloySettings(),
                           host: ScriptedHost(base: inner, script: script),
                           locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                           makeTransport: { _ in transports.make() },
                           autosaveClock: clock, changes: { _ in source })
        }
        /// The workspace keeps the rig alive past its test, so the scratch folder's `deinit` never runs: each test removes it.
        /// The folder goes now, and again once the workspace's detached store writes (the ledger's) have finished, since one of
        /// those may still be running and would write its file back.
        /// Returns the task that finishes the clean-up (a test that looks at the folder afterwards awaits it).
        @discardableResult
        func cleanUp() -> Task<Void, Never> {
            let dir = support.url, all = [ws] + siblings
            // Removed without `TempFiles.remove`, so the path stays tracked and a write that still lands is removed at exit.
            try? FileManager.default.removeItem(at: dir)
            return Task { @MainActor in for w in all { await w.stopAll(); await w.settle() }; try? FileManager.default.removeItem(at: dir) }
        }
        func real(_ name: String) -> String {
            (try? String(contentsOf: r.appendingPathComponent(name), encoding: .utf8)) ?? "<missing>"
        }
        func write(_ name: String, _ text: String) throws { try writeFile(r, name, text) }
        func text(_ path: String) -> String? { ws.document(path)?.buffer.snapshot().text }
        /// The link drops, and the connection says so.
        func goOffline() {
            script.mode = .down
            ws.setRemoteAvailability(.offline(reason: reconnecting))
        }
        /// The link is back, and the connection says so; waits for the re-sync.
        func goOnline() async {
            script.mode = .up
            ws.setRemoteAvailability(.online)
            await ws.settle()
        }
        /// Runs every autosave timer that is due within `seconds`.
        func runAutosave(after seconds: Double = 1.1) async {
            clock.advance(by: seconds)
            await ws.autosave.idle()
            await ws.settle()
        }
    }

    /// A first save to a new name while the link has just dropped (the connection has not said so yet): `kind` answers
    /// "unknown", which is not "a file is there". It says the host is unreachable, and writes nothing.
    @Test func claudeMissingOnTheServerSaysToInstallItThere() async {
        let (inner, v, _) = TranslatingHost.make()
        let transports = ScriptedTransports()
        let ws = Workspace(projectRoot: v, appSupport: TempFiles.directory("alloy-remote-claude"), settings: AlloySettings(),
                           host: inner, locate: { _ in throw ClaudeNotFound(tried: []) },
                           makeTransport: { _ in transports.make() })
        let s = await ws.newSession(name: "A")
        guard case .failedToLaunch(let why) = s.status else { Issue.record("status \(s.status)"); return }
        #expect(why == "claude not found on tripwire. Install Claude Code on tripwire and run `claude` there once to sign in")
        await ws.stopAll()
    }

    @Test func newFileSaveWithTheLinkDownSaysReconnectingNotExists() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let untitled = rig.ws.newUntitled(in: rig.ws.defaultPane)
        _ = try #require(rig.ws.document(untitled)).buffer.replace(0..<0, with: "notes")
        rig.script.mode = .down
        #expect(rig.ws.remoteAvailability == .online)
        await #expect(throws: RemoteReadOnly(reason: rig.reconnecting)) {
            _ = try await rig.ws.saveUntitled(untitled, to: rig.v.appendingPathComponent("n.txt"), in: rig.ws.defaultPane)
        }
        #expect(rig.ws.errors.contains { $0.contains("Reconnecting to tripwire") })
        #expect(!rig.ws.errors.contains { $0.contains("now exists") })
        #expect(!rig.script.writes.contains { $0.hasPrefix("replace") }, "nothing was written")
        #expect(rig.ws.isUntitled(untitled))
        #expect(rig.ws.remoteAvailability == .offline(reason: rig.reconnecting), "the window noticed the link")
        await rig.ws.stopAll()
    }

    @Test func offlineMakesEditorsReadOnlyAndRestores() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        try Data([0x61, 0xFF, 0x62, 0x0A]).write(to: rig.r.appendingPathComponent("bad.txt"))
        await rig.ws.restore()
        await rig.ws.open("a.swift")
        await rig.ws.open("bad.txt")
        let a = try #require(rig.ws.document("a.swift")), bad = try #require(rig.ws.document("bad.txt"))
        let badState = bad.state
        #expect(badState == .readOnly(reason: "File is not valid UTF-8"))
        _ = a.buffer.replace(0..<0, with: "// typed\n")
        #expect(rig.ws.remoteAvailability == .online)

        let untitled = rig.ws.newUntitled(in: rig.ws.defaultPane)
        let scratch = try #require(rig.ws.document(untitled))

        rig.goOffline()
        #expect(rig.ws.remoteAvailability == .offline(reason: rig.reconnecting))
        #expect(a.state == .readOnly(reason: "Reconnecting to tripwire\u{2026}"))
        // An Untitled buffer never touches the host: it stays editable, and only its Save As refuses.
        #expect(scratch.state == .editable && !scratch.buffer.isReadOnly)
        _ = scratch.buffer.replace(0..<0, with: "notes")
        await #expect(throws: RemoteReadOnly(reason: rig.reconnecting)) {
            _ = try await rig.ws.saveUntitled(untitled, to: rig.v.appendingPathComponent("n.txt"), in: rig.ws.defaultPane)
        }
        #expect(a.buffer.isReadOnly)
        #expect(bad.state == badState)                // already read-only: its own reason stays
        #expect(rig.text("a.swift") == "// typed\nlet a = 1\n")   // the unsaved edit is kept
        // Saves and reverts refuse with the reason; nothing reaches the disk.
        await #expect(throws: RemoteReadOnly(reason: rig.reconnecting)) { try await rig.ws.save("a.swift") }
        #expect(await rig.ws.revert(edit: UUID(), path: "a.swift") == .conflict(reason: rig.reconnecting))
        #expect(rig.real("a.swift") == "let a = 1\n")

        // Taken over while offline: the reason follows; going offline again does not leave "taken over".
        rig.ws.setRemoteAvailability(.takenOver(by: "studio"))
        #expect(a.state == .readOnly(reason: "This project is open on studio"))
        rig.ws.setRemoteAvailability(.offline(reason: rig.reconnecting))
        #expect(rig.ws.remoteAvailability == .takenOver(by: "studio"))
        #expect(a.state == .readOnly(reason: "This project is open on studio"))

        // "Reopen here" ends with `.online`: every state comes back exactly as it was.
        await rig.goOnline()
        #expect(rig.ws.remoteAvailability == .online)
        #expect(a.state == .editable)
        #expect(!a.buffer.isReadOnly)
        #expect(bad.state == badState)
        #expect(bad.buffer.isReadOnly)
        #expect(rig.text("a.swift") == "// typed\nlet a = 1\n")
        await rig.ws.stopAll()
    }

    @Test func autosavePausesAndFlushesOnResume() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        await rig.ws.restore()
        // Opening saved the auto-created first session's record; only writes after that count against the pause.
        await rig.ws.settle()
        let writesAfterOpen = rig.script.writes
        await rig.ws.open("a.swift")
        let doc = try #require(rig.ws.document("a.swift"))
        _ = doc.buffer.replace(0..<0, with: "// typed\n")
        await waitUntil("timer armed") { rig.clock.pendingSleepers == 1 }

        rig.goOffline()
        #expect(rig.ws.autosave.paused)
        await rig.runAutosave(after: 5)
        #expect(rig.clock.pendingSleepers == 0)        // no timer fires while paused
        #expect(rig.script.writes == writesAfterOpen)
        #expect(doc.isDirty)

        await rig.goOnline()
        #expect(!rig.ws.autosave.paused)
        await rig.ws.autosave.idle()                    // the kept path is flushed at once, not after a new delay
        await rig.ws.settle()
        #expect(rig.real("a.swift") == "// typed\nlet a = 1\n")
        #expect(!doc.isDirty)
        await rig.ws.stopAll()
    }

    @Test func dropDuringSaveKeepsTheEdit() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        await rig.ws.restore()
        await rig.ws.open("a.swift")
        let doc = try #require(rig.ws.document("a.swift"))
        _ = doc.buffer.replace(0..<0, with: "// typed\n")

        // The link drops under the write; the connection has not noticed yet.
        rig.script.dropNextReplaces(1)
        await #expect(throws: HostUnavailable.self) { try await rig.ws.save("a.swift") }
        #expect(doc.isDirty)
        #expect(rig.text("a.swift") == "// typed\nlet a = 1\n")
        #expect(rig.real("a.swift") == "let a = 1\n")
        // The workspace defends itself: read-only and paused until the connection says the link is back.
        #expect(rig.ws.remoteAvailability == .offline(reason: rig.reconnecting))
        #expect(doc.state == .readOnly(reason: rig.reconnecting))
        #expect(rig.ws.autosave.paused)
        #expect(rig.clock.pendingSleepers == 0)
        #expect(!rig.ws.errors.contains { $0.contains("Can't save") })

        await rig.goOnline()
        await rig.ws.autosave.idle()
        await rig.ws.settle()
        #expect(rig.real("a.swift") == "// typed\nlet a = 1\n")
        #expect(!doc.isDirty)
        #expect(rig.ws.ledger.files["a.swift"]?.edits.last?.author == .user)
        await rig.ws.stopAll()
    }

    @Test func saveThatLandedBeforeTheDropIsRecognisedOnReconnect() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        await rig.ws.restore()
        await rig.ws.open("a.swift")
        let doc = try #require(rig.ws.document("a.swift"))
        _ = doc.buffer.replace(0..<0, with: "// typed\n")
        rig.goOffline()
        // The write reached the disk, but its reply was lost with the link.
        try rig.write("a.swift", "// typed\nlet a = 1\n")
        await rig.goOnline()
        await rig.runAutosave()
        #expect(!doc.isDirty)
        #expect(rig.ws.notices.isEmpty)
        #expect(rig.ws.ledger.files["a.swift"]?.edits.last?.author == .user)
        await rig.ws.stopAll()
    }

    @Test func reconnectWithChangedDiskUsesConflictFlow() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "one\ntwo\nthree\nfour\nfive\n")
        try rig.write("b.swift", "alpha\nbeta\n")
        await rig.ws.restore()
        await rig.ws.open("a.swift")
        await rig.ws.open("b.swift")
        let a = try #require(rig.ws.document("a.swift")), b = try #require(rig.ws.document("b.swift"))
        _ = a.buffer.replace(0..<0, with: "typed\n")
        _ = b.buffer.replace(0..<5, with: "ALPHA")
        rig.goOffline()
        // Another program changed both files while the link was down: one change apart from the typing, one on top of it.
        try rig.write("a.swift", "one\ntwo\nthree\nfour\nFIVE\n")
        try rig.write("b.swift", "omega\nbeta\n")

        await rig.goOnline()
        // A merge into a buffer re-arms its timer (it then saves a clean document): run every timer there is.
        await rig.runAutosave()
        // Merged, never overwritten: both changes survive in a, and the overlap in b keeps the user's text with a notice.
        #expect(rig.text("a.swift") == "typed\none\ntwo\nthree\nfour\nFIVE\n")
        #expect(rig.real("a.swift") == "typed\none\ntwo\nthree\nfour\nFIVE\n")
        #expect(rig.text("b.swift") == "ALPHA\nbeta\n")
        #expect(rig.ws.notices.contains { $0.path == "b.swift" && $0.text.contains("overlaps") })
        #expect(!rig.ws.notices.contains { $0.path == "a.swift" })
        #expect(!a.isDirty && !b.isDirty)
        await rig.ws.stopAll()
    }

    @Test func takenOverClientNeverWrites() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        try rig.write("c.swift", "let c = 1\n")
        await rig.ws.restore()
        await rig.ws.open("a.swift")
        let doc = try #require(rig.ws.document("a.swift"))
        _ = doc.buffer.replace(0..<0, with: "// typed\n")
        await rig.ws.appendToLedger("c.swift", saved: nil, edits: [(.outside, "let c = 2\n")])
        await rig.ws.settle()

        let stamp = try #require(await rig.ws.host.fs.stamp(rig.v.appendingPathComponent("c.swift")))
        // A finished search, so Replace All would be offered but for the takeover.
        rig.ws.search.setQuery(SearchQuery(text: "let"))
        rig.ws.search.submit()
        await waitUntil("search finished") { !rig.ws.search.isRunning && !rig.ws.search.groups.isEmpty }
        #expect(rig.ws.search.canReplace)

        // Another Mac takes the project; this one learns it from the refused write.
        rig.script.mode = .takenOver("studio")
        await #expect(throws: HostAccessError.takenOver(by: "studio")) { try await rig.ws.save("a.swift") }
        #expect(rig.ws.remoteAvailability == .takenOver(by: "studio"))
        #expect(doc.state == .readOnly(reason: "This project is open on studio"))
        let before = rig.script.writes

        // Nothing writes now: no save, no autosave, no store, no save-as or edit, no revert.
        await #expect(throws: RemoteReadOnly.self) { try await rig.ws.save("a.swift") }
        await rig.ws.saveAll()
        await rig.runAutosave(after: 5)
        rig.ws.persistLedger(); rig.ws.persistSessions(); rig.ws.persistClaims(); rig.ws.persistTold()
        await #expect(throws: RemoteReadOnly.self) {
            try await rig.ws.saveAs("a.swift", to: rig.v.appendingPathComponent("z.swift"))
        }
        await #expect(throws: RemoteReadOnly.self) {
            try await rig.ws.applyToClosedFile("c.swift", edits: [(0..<0, "x")], expectedStamp: stamp, group: nil)
        }
        let edit = try #require(rig.ws.ledger.files["c.swift"]?.edits.last?.id)
        if case .reverted = await rig.ws.revert(edit: edit, path: "c.swift") { Issue.record("reverted while taken over") }
        let git = GitService(root: rig.v, clock: rig.clock, host: rig.ws.host, runner: nil, writeGate: rig.ws.gitWriteGate)
        let staged = await git.stage(["a.swift"])
        #expect(!staged.ok && staged.stderr == "This project is open on studio")
        // Replace All: refused as a whole, and the Search tab offers none.
        #expect(!rig.ws.search.canReplace)
        let plan = ReplacePlan(files: [ReplaceFile(path: "c.swift", matches: []), ReplaceFile(path: "a.swift", matches: [])],
                               query: SearchQuery(text: "let"), template: "var")
        let replaced = await rig.ws.replace(plan)
        #expect(replaced.perFile.count == 2)
        #expect(replaced.perFile.allSatisfy { $0.outcome == .skipped(reason: "This project is open on studio") })
        // A plugin's project/write is refused before it resolves anything.
        #expect(await rig.ws.pluginWriteRefusalOnHost(for: "c.swift") == .readOnly)
        await rig.ws.settle()
        #expect(rig.script.writes == before)
        #expect(rig.ws.remoteAvailability == .takenOver(by: "studio"))
        #expect(rig.text("a.swift") == "// typed\nlet a = 1\n")

        // ui-state.json is this Mac's own file: it is still written, locally.
        rig.ws.setMode(.code)
        rig.clock.advance(by: 1)
        await waitUntil("ui-state written") { rig.ws.uiStateWriteCount > 0 }
        #expect(rig.script.writes == before)
        await rig.ws.stopAll()
    }

    @Test func localWorkspaceIgnoresAvailability() async throws {
        let e = Env(); defer { e.cleanup() }
        e.write("a.txt", "hello\n")
        await e.ws.open("a.txt")
        let doc = try #require(e.ws.document("a.txt"))
        #expect(e.ws.remoteAvailability == .local)
        #expect(e.ws.remoteReadOnlyReason == nil)
        #expect(e.ws.gitWriteGate == nil)
        e.ws.setRemoteAvailability(.offline(reason: "Reconnecting to nowhere\u{2026}"))
        e.ws.setRemoteAvailability(.takenOver(by: "studio"))
        #expect(e.ws.remoteAvailability == .local)
        #expect(doc.state == .editable)
        #expect(!doc.buffer.isReadOnly)
        #expect(!e.ws.autosave.paused)
        _ = doc.buffer.replace(0..<0, with: "big ")
        await waitUntil("timer armed") { e.clock.pendingSleepers == 1 }
        e.clock.advance(by: 1.1)
        await waitUntil("autosave") { !doc.isDirty }
        #expect(e.read("a.txt") == "big hello\n")
        await e.ws.stopAll()
    }

    @Test func offlineNeverDeletesTabsOrEmptiesTree() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        try rig.write("b.swift", "let b = 1\n")
        try FileManager.default.createDirectory(at: rig.r.appendingPathComponent("dir"), withIntermediateDirectories: true)
        try rig.write("dir/c.swift", "let c = 1\n")
        await rig.ws.restore()
        await rig.ws.open("a.swift")
        rig.ws.startWatching()
        await rig.ws.settle()
        rig.ws.fileTreeViewAppeared()
        await rig.ws.settle()
        let listed = ["a.swift", "b.swift", "dir/c.swift"]
        #expect(await rig.ws.fileIndex.paths().sorted() == listed)
        let doc = try #require(rig.ws.document("a.swift"))

        // The link drops before the connection notices: a rescan's "unknown" answer must not empty the tree.
        rig.script.mode = .down
        await rig.ws.refreshFileTreeNow()
        #expect(await rig.ws.fileIndex.paths().sorted() == listed)
        #expect(rig.ws.fileTree.snapshot.contains("a.swift"))

        rig.ws.setRemoteAvailability(.offline(reason: rig.reconnecting))
        // Change events, rescans, a search's index refresh and an existence check all fail; nothing reads as gone.
        rig.ws.enqueueOutside([rig.v.appendingPathComponent("a.swift").path, rig.v.appendingPathComponent("b.swift").path])
        rig.clock.advance(by: 1)
        await rig.ws.settle()
        await rig.ws.refreshFileTreeNow()
        rig.ws.fileIndexStale = true
        _ = await rig.ws.refreshFileIndexIfStale()
        #expect(await rig.ws.fileIndex.paths().sorted() == listed)
        #expect(rig.ws.fileTree.snapshot.contains("a.swift") && rig.ws.fileTree.snapshot.contains("dir/c.swift"))
        #expect(rig.ws.document("a.swift") === doc)
        #expect(doc.state == .readOnly(reason: rig.reconnecting))
        #expect(rig.ws.holds("a.swift"))
        #expect(!rig.ws.notices.contains { $0.text.contains("deleted") })
        let kept = await Workspace.existing(files: ["a.swift"], folders: ["dir"], under: rig.v, fs: rig.ws.host.fs)
        #expect(kept.files == ["a.swift"] && kept.folders == ["dir"])

        // Back online: the suspended work runs once, against the real disk. b.swift was deleted while offline.
        try FileManager.default.removeItem(at: rig.r.appendingPathComponent("b.swift"))
        await rig.goOnline()
        await rig.ws.settle()
        #expect(doc.state == .editable)
        #expect(await rig.ws.fileIndex.paths().sorted() == ["a.swift", "dir/c.swift"])
        #expect(!rig.ws.fileTree.snapshot.contains("b.swift"))
        await rig.ws.stopAll()
    }

    @Test func storeLoadWaitsForTheLinkAndMerges() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        // An earlier window left a ledger in the shared store.
        let earlier = Rig.sibling(of: rig)
        await earlier.prepareStore()
        await earlier.appendToLedger("a.swift", saved: nil, edits: [(.outside, "let a = 2\n")])
        await earlier.settle()

        // This window opens with the link already down: the store is not read as empty, and nothing is written over it.
        rig.goOffline()
        await rig.ws.restore()
        #expect(!rig.ws.loaded)
        #expect(!rig.ws.errors.contains { $0.contains("could not be read") })
        rig.ws.persistLedger()
        // An edit recorded before the store could load: the late load must keep the disk's history and this edit.
        await rig.ws.appendToLedger("a.swift", saved: nil, edits: [(.user, "let a = 3\n")])
        await rig.ws.settle()
        let memoryEdit = try #require(rig.ws.ledger.files["a.swift"]?.edits.last?.id)
        #expect(rig.script.writes.isEmpty)
        let diskEdits = try #require(earlier.ledger.files["a.swift"]?.edits)

        await rig.goOnline()
        #expect(rig.ws.loaded)
        let file = try #require(rig.ws.ledger.files["a.swift"])
        #expect(file.text.text == "let a = 3\n")
        #expect(Array(file.edits.prefix(diskEdits.count)).map(\.id) == diskEdits.map(\.id))   // disk history kept
        #expect(file.edits.count > diskEdits.count)
        #expect(file.edits.last?.author == .user)
        #expect(file.edits.last?.id == memoryEdit)              // an id the UI may hold still resolves
        // The deferred persist ran once the store loaded: the shared ledger now holds the merged file.
        await rig.ws.settle()
        #expect(rig.script.writes.contains { $0.hasSuffix("ledger.json") })
        await rig.ws.stopAll()
        await earlier.stopAll()
    }
}

extension WorkspaceRemoteTests {
    /// An edit recorded while another Mac had the project never reached the shared ledger (the host refused the store
    /// write), and may never have reached the file either. "Reopen here" must not replay it onto the ledger the other Mac
    /// wrote: the ledger has to match what the host actually holds.
    @Test func reopenHereDropsAnEditTheTakeoverRefused() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("c.swift", "let c = 1\n")
        await rig.ws.restore()
        await rig.ws.appendToLedger("c.swift", saved: nil, edits: [(.outside, "let c = 2\n")])
        await rig.ws.settle()

        // Another Mac takes the project; this one learns it, and records an edit its store write cannot persist.
        rig.script.mode = .takenOver("studio")
        rig.ws.setRemoteAvailability(.takenOver(by: "studio"))
        await rig.ws.appendToLedger("c.swift", saved: nil, edits: [(.user, "let c = 3\n")])
        await rig.ws.settle()

        // That Mac changed the file and the shared ledger meanwhile.
        let other = Rig.sibling(of: rig)
        await other.prepareStore()
        try rig.write("c.swift", "let c = 4\n")
        await other.appendToLedger("c.swift", saved: nil, edits: [(.outside, "let c = 4\n")])
        await other.settle()
        let diskEdits = try #require(other.ledger.files["c.swift"]?.edits.map(\.id))

        await rig.goOnline()
        #expect(rig.ws.loaded)
        let file = try #require(rig.ws.ledger.files["c.swift"])
        #expect(file.text.text == rig.real("c.swift"), "the ledger holds the file's text, not the refused edit's")
        #expect(file.edits.map(\.id) == diskEdits, "no edit the host refused is replayed")
        await rig.ws.stopAll()
        await other.stopAll()
    }

    @Test func dropMidScanNeverEmptiesTheIndex() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try git(rig.r, "init", "-q", "-b", "main")
        try rig.write("a.swift", "let a = 1\n")
        try rig.write("b.swift", "let b = 1\n")
        try git(rig.r, "add", "-A"); try git(rig.r, "commit", "-qm", "init")
        await rig.ws.restore()
        rig.ws.fileTreeViewAppeared()
        await rig.ws.settle()
        #expect(await rig.ws.fileIndex.paths().sorted() == ["a.swift", "b.swift"])

        // git lists the files, then the link drops under the existence check (which answers `[]`), before the
        // connection notices: the scan is unknown, so neither the index nor the tree is replaced.
        rig.script.failListings = true
        await rig.ws.refreshFileTreeNow()
        #expect(await rig.ws.fileIndex.paths().sorted() == ["a.swift", "b.swift"])
        #expect(rig.ws.fileTree.snapshot.contains("a.swift") && rig.ws.fileTree.snapshot.contains("b.swift"))
        #expect(rig.ws.fileIndexStale)

        rig.script.failListings = false
        rig.script.mode = .up
        await rig.ws.refreshFileTreeNow()
        #expect(await rig.ws.fileIndex.paths().sorted() == ["a.swift", "b.swift"])

        // A host that still answers after an empty existence check: the files really are gone, and the index says so.
        try FileManager.default.removeItem(at: rig.r.appendingPathComponent("a.swift"))
        try FileManager.default.removeItem(at: rig.r.appendingPathComponent("b.swift"))
        await rig.ws.refreshFileTreeNow()
        #expect(await rig.ws.fileIndex.paths().isEmpty)
        await rig.ws.stopAll()
    }

    @Test func failedSaveRetriesOnceWhenStaleAndWaitsWhenOffline() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        await rig.ws.restore()
        await rig.ws.open("a.swift")
        let doc = try #require(rig.ws.document("a.swift"))
        _ = doc.buffer.replace(0..<0, with: "// typed\n")
        // Stale: the connection says "online" while the write is out (it reconnected meanwhile). The window stays online
        // and the save gets one ordinary autosave retry, which succeeds.
        let ws = rig.ws
        rig.script.beforeDroppedReplace = { await MainActor.run { ws.setRemoteAvailability(.online) } }
        rig.script.dropNextReplaces(1)
        await #expect(throws: HostUnavailable.self) { try await rig.ws.save("a.swift") }
        #expect(rig.ws.remoteAvailability == .online)
        await waitUntil("retry armed") { rig.clock.pendingSleepers == 1 }
        await rig.runAutosave()
        #expect(rig.real("a.swift") == "// typed\nlet a = 1\n")
        #expect(!doc.isDirty)

        // Current: the failure flips the window offline; the save waits for the host with no timer, and the reconnect
        // flushes it.
        rig.script.beforeDroppedReplace = nil
        _ = doc.buffer.replace(0..<0, with: "// more\n")
        rig.script.dropNextReplaces(1)
        await #expect(throws: HostUnavailable.self) { try await rig.ws.save("a.swift") }
        #expect(rig.ws.remoteAvailability == .offline(reason: rig.reconnecting))
        for _ in 0..<50 { await Task.yield() }
        #expect(rig.clock.pendingSleepers == 0)
        let writes = rig.script.writes.count
        rig.clock.advance(by: 5)
        await rig.ws.settle()
        #expect(rig.script.writes.count == writes)
        #expect(doc.isDirty)
        await rig.goOnline()
        await rig.ws.autosave.idle()
        await rig.ws.settle()
        #expect(rig.real("a.swift") == "// more\n// typed\nlet a = 1\n")
        await rig.ws.stopAll()
    }

    @Test func storeLoadThatEndsTakenOverWritesNothing() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        // The shared store holds a corrupt file (moved aside on load) and a 5a-era notes file (imported, then renamed).
        let store = rig.ws.projectStoreDirectory
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.appendingPathComponent("claims.json"))
        try JSONEncoder().encode(NotesStore()).write(to: store.appendingPathComponent("notes.json"))
        // Another Mac takes the project while this one's store reads are out; the host still serves them.
        rig.script.mode = .takenOver("studio")
        let ws = rig.ws
        rig.script.onNextRead { await MainActor.run { ws.setRemoteAvailability(.takenOver(by: "studio")) } }
        await rig.ws.prepareStore()
        await rig.ws.settle()
        #expect(!rig.ws.loaded)
        #expect(rig.script.writes.isEmpty)
        #expect(FileManager.default.fileExists(atPath: store.appendingPathComponent("claims.json").path))
        #expect(FileManager.default.fileExists(atPath: store.appendingPathComponent("notes.json").path))

        // "Reopen here": the load runs, and only now are the files moved aside and renamed.
        rig.script.mode = .up
        await rig.goOnline()
        await rig.ws.settle()
        #expect(rig.ws.loaded)
        #expect(rig.script.writes.contains { $0.hasPrefix("move") && $0.hasSuffix("claims.json") })
        #expect(rig.script.writes.contains { $0.hasPrefix("move") && $0.hasSuffix("notes.json") })
        await rig.ws.stopAll()
    }

    @Test func storeLoadRetriesWhenTheConnectionSpeaksDuringIt() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        let earlier = Rig.sibling(of: rig)
        await earlier.prepareStore()
        _ = await earlier.newSession(name: "Ann")
        await earlier.appendToLedger("a.swift", saved: nil, edits: [(.outside, "let a = 2\n")])
        await earlier.settle()
        // Window open: the connection's first `.online` lands while the restore's store reads are out.
        let ws = rig.ws
        rig.script.onNextRead { await MainActor.run { ws.setRemoteAvailability(.online) } }
        await rig.ws.restore()
        #expect(rig.ws.loaded)
        #expect(rig.ws.ledger.files["a.swift"] != nil)
        #expect(rig.ws.sessions.map(\.name) == ["Ann"])
        await rig.ws.stopAll()
        await earlier.stopAll()
    }

    @Test func storeLoadRetriesAfterAStaleHostFailure() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        let earlier = Rig.sibling(of: rig)
        await earlier.prepareStore()
        await earlier.appendToLedger("a.swift", saved: nil, edits: [(.outside, "let a = 2\n")])
        await earlier.settle()
        // A read fails with `HostUnavailable`, but the connection had already reconnected: the window stays online and
        // the load runs again at once.
        let ws = rig.ws
        rig.script.onNextRead { await MainActor.run { ws.setRemoteAvailability(.online) } }
        rig.script.dropNextReads(1)
        await rig.ws.prepareStore()
        #expect(rig.ws.remoteAvailability == .online)
        #expect(rig.ws.loaded)
        #expect(rig.ws.ledger.files["a.swift"] != nil)
        await rig.ws.stopAll()
        await earlier.stopAll()
    }

    @Test func moveAsideWaitsWhenTheWindowGoesReadOnlyBeforeTheMove() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let store = rig.ws.projectStoreDirectory
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.appendingPathComponent("claims.json"))
        // The load passes its check; the takeover arrives while the move-aside looks for a free name.
        let ws = rig.ws
        rig.script.onNextKind(containing: ".corrupt-") {
            await MainActor.run { ws.setRemoteAvailability(.takenOver(by: "studio")) }
        }
        await rig.ws.prepareStore()
        await rig.ws.settle()
        #expect(rig.ws.loaded)
        #expect(!rig.script.writes.contains { $0.hasPrefix("move") })
        #expect(FileManager.default.fileExists(atPath: store.appendingPathComponent("claims.json").path))
        #expect(rig.ws.corruptStoreFiles.count == 1)
        // "Reopen here": the re-sync moves it aside.
        await rig.goOnline()
        #expect(rig.script.writes.contains { $0.hasPrefix("move") && $0.hasSuffix("claims.json") })
        #expect(rig.ws.corruptStoreFiles.isEmpty)
        await rig.ws.stopAll()
    }

    @Test func moveAsideAndRenamesRefusedByTheHostFlipTheWindow() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let store = rig.ws.projectStoreDirectory
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.appendingPathComponent("claims.json"))
        try Data("not json".utf8).write(to: store.appendingPathComponent("told.json"))
        try JSONEncoder().encode(NotesStore()).write(to: store.appendingPathComponent("notes.json"))
        // Another Mac took the project and the connection has not said so: the host serves the reads and refuses the
        // first write, which flips the window; nothing after it is attempted.
        rig.script.mode = .takenOver("studio")
        await rig.ws.prepareStore()
        await rig.ws.settle()
        #expect(rig.ws.remoteAvailability == .takenOver(by: "studio"))
        let corruptMoves = rig.script.writes.filter { $0.hasPrefix("move") && ($0.hasSuffix("claims.json") || $0.hasSuffix("told.json")) }
        #expect(corruptMoves.count <= 1)
        #expect(rig.ws.corruptStoreFiles.count == 2)
        #expect(!rig.ws.errors.contains { $0.contains("could not be moved aside") || $0.contains("could not be renamed") })
        for name in ["claims.json", "told.json", "notes.json"] {
            #expect(FileManager.default.fileExists(atPath: store.appendingPathComponent(name).path))
        }
        // "Reopen here": both corrupt files are moved aside.
        rig.script.mode = .up
        await rig.goOnline()
        #expect(rig.ws.corruptStoreFiles.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.appendingPathComponent("claims.json").path))
        #expect(!FileManager.default.fileExists(atPath: store.appendingPathComponent("told.json").path))
        await rig.ws.stopAll()
    }

    @Test func gitWriteFailuresOnTheHostMarkTheWindow() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try git(rig.r, "init", "-q", "-b", "main")
        try rig.write("a.swift", "let a = 1\n")
        try git(rig.r, "add", "-A"); try git(rig.r, "commit", "-qm", "init")
        try rig.write("a.swift", "let a = 2\n")
        await rig.ws.restore()
        let service = GitService(root: rig.v, clock: rig.clock, host: rig.ws.host, runner: nil, writeGate: rig.ws.gitWriteGate)
        #expect(await service.stage(["a.swift"]).ok)
        // A run that never reached the host: the window goes offline.
        rig.script.mode = .down
        #expect(!(await service.unstage(["a.swift"]).ok))
        await rig.ws.settle()
        #expect(rig.ws.remoteAvailability == .offline(reason: rig.reconnecting))
        // Back online, a write the host refuses because another Mac took the project (a takeover the connection has not
        // reported yet): the window is taken over, and the write says so, not "git failed (exit -1)".
        rig.script.mode = .up
        await rig.goOnline()
        #expect(rig.ws.remoteAvailability == .online)
        rig.script.mode = .takenOver("studio")
        let refused = await service.unstage(["a.swift"])
        #expect(!refused.ok && refused.stderr == "This project is open on studio", Comment(rawValue: refused.stderr))
        await rig.ws.settle()
        #expect(rig.ws.remoteAvailability == .takenOver(by: "studio"))
        // An ordinary git failure on a live link leaves the window as it is.
        rig.script.mode = .up
        await rig.goOnline()
        let bad = await service.stage(["no-such-file.swift"])
        #expect(!bad.ok && bad.stderr != "This project is open on studio")
        await rig.ws.settle()
        #expect(rig.ws.remoteAvailability == .online)
        await rig.ws.stopAll()
    }

    /// A git write whose repository lookup (`discover`) never reaches the host: the window goes offline, as it does when the
    /// write itself can't reach it.
    @Test func gitWriteWhoseLookupCannotReachTheHostGoesOffline() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try git(rig.r, "init", "-q", "-b", "main")
        try rig.write("a.swift", "let a = 1\n")
        await rig.ws.restore()
        let service = GitService(root: rig.v, clock: rig.clock, host: rig.ws.host, runner: nil, writeGate: rig.ws.gitWriteGate)
        rig.script.mode = .down
        let staged = await service.stage(["a.swift"])
        #expect(!staged.ok && staged.stderr == "Git is not available.")
        await rig.ws.settle()
        #expect(rig.ws.remoteAvailability == .offline(reason: rig.reconnecting))
        await rig.ws.stopAll()
    }

    @Test func storePersistThatFailedLateRunsOnTheNextOnline() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        try rig.write("a.swift", "let a = 1\n")
        await rig.ws.restore()
        await rig.ws.appendToLedger("a.swift", saved: nil, edits: [(.outside, "let a = 2\n")])
        await rig.ws.settle()
        // The link drops under the ledger write: the persist is kept, and the window goes offline.
        rig.script.mode = .down
        rig.ws.persistLedger()
        await rig.ws.settle()
        #expect(rig.ws.storePersistDeferred)
        #expect(rig.ws.remoteAvailability == .offline(reason: rig.reconnecting))
        let before = rig.script.writes.count
        await rig.goOnline()
        #expect(rig.script.writes.count > before)
        #expect(!rig.ws.storePersistDeferred)

        // A failure the connection had already moved past leaves the window online; the next `.online` runs it.
        rig.ws.storePersistDeferred = true
        let again = rig.script.writes.count
        rig.ws.setRemoteAvailability(.online)
        await rig.ws.settle()
        #expect(rig.script.writes.count > again)
        #expect(!rig.ws.storePersistDeferred)
        await rig.ws.stopAll()
    }
}

extension WorkspaceRemoteTests.Rig {
    /// Another window on the same project and store, over the real (unscripted) translated host.
    static func sibling(of rig: WorkspaceRemoteTests.Rig) -> Workspace {
        let host = TranslatingHost(virtualRoot: rig.v, realRoot: rig.r)
        let sibling = Workspace(projectRoot: rig.v, appSupport: rig.support.url, settings: AlloySettings(), host: host,
                                locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in ScriptedTransport() })
        rig.siblings.append(sibling)
        return sibling
    }
}
