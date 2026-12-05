@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

private final class AwayRig: @unchecked Sendable {
    private let lock = NSLock()
    private var _transports: [ScriptedTransport] = []
    var transports: [ScriptedTransport] { lock.withLock { _transports } }
    var factory: ACPTransportFactory {
        { [self] _ in let t = ScriptedTransport(); lock.withLock { _transports.append(t) }; return t }
    }
}

private let fakeAgent = AgentDefinition(id: "fake", name: "Fake", command: "/abs/fake-agent", args: ["acp"])

/// A workspace over a temp project; its disk stands for the server's, which the while-away entries describe.
@MainActor
private final class AwayEnv {
    let base: URL, root: URL
    let rig = AwayRig()
    let clock = ManualClock()
    let changes = ScriptedChangeSource()
    let ws: Workspace

    init() {
        base = TempFiles.url("alloy-away")
        let project = base.appendingPathComponent("p"), support = base.appendingPathComponent("s")
        try? FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        root = project.resolvingSymlinksInPath()
        let rig = rig, source = changes, c = clock
        ws = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(),
                       locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                       makeTransport: { _ in ScriptedTransport() }, makeACPTransport: rig.factory,
                       agentDefinitions: { [fakeAgent] },
                       agentDetector: AgentDetector(resolve: { _ in [:] }, isExecutable: { _ in true }, home: "/nohome",
                                                    helpRunner: { _ in nil }),
                       now: Date.init, home: base.appendingPathComponent("home"),
                       autosaveClock: clock, changes: { _ in source })
    }
    func cleanup() { try? FileManager.default.removeItem(at: base) }
    func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    func write(_ name: String, _ text: String) {
        try? FileManager.default.createDirectory(at: url(name).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url(name), atomically: true, encoding: .utf8)
    }
    func read(_ name: String) -> String? { try? String(contentsOf: url(name), encoding: .utf8) }

    func start(_ name: String = "A") async -> Session {
        let s = await ws.newSession(name: name, backend: .acp(agentID: "fake"))
        let i = rig.transports.count - 1
        await rig.transports[i].emit(.systemInit(SystemInit(model: "", permissionMode: "", sessionID: "ses_\(i)", tools: [], slashCommands: [])))
        await waitUntil("idle") { s.status == .idle }
        return s
    }

    func authors(_ name: String) -> [Author] { ws.ledger.files[name]?.edits.map(\.author) ?? [] }

    func entry(_ s: Session, _ path: String, before: String?, after: String, forward: Bool = false) -> WhileAwayEntry {
        WhileAwayEntry(sessionID: s.id, path: path, date: Date(), beforeSHA256: before.map(WhileAwayEntry.hash),
                       afterSHA256: WhileAwayEntry.hash(after), before: before, after: after, afterForward: forward ? true : nil)
    }

    func warnings(_ s: Session) -> [String] {
        s.transcript.blocks.compactMap { b -> String? in if case .notice(_, _, let text) = b { text } else { nil } }
    }
}

@MainActor @Suite struct WhileAwayImportTests {
    @Test func importRecordsTheWriteAsTheSessionsAndSkipsARepeat() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        e.write("a.txt", "one\ntwo\nthree\n")
        // The server wrote this while the Mac was away: its disk (here, ours) already holds it.
        e.write("a.txt", "one\nTWO\nthree\n")
        let entry = e.entry(s, "a.txt", before: "one\ntwo\nthree\n", after: "one\nTWO\nthree\n")
        e.ws.importWhileAway([entry])
        await e.ws.settle()
        #expect(e.authors("a.txt") == [.session(s.id)])
        // The clear did not reach the server: the same log comes again.
        e.ws.importWhileAway([entry])
        await e.ws.settle()
        #expect(e.authors("a.txt") == [.session(s.id)])
        // A created file is a create.
        e.write("new/n.txt", "fresh\n")
        e.ws.importWhileAway([e.entry(s, "new/n.txt", before: nil, after: "fresh\n")])
        await e.ws.settle()
        #expect(e.authors("new/n.txt") == [.session(s.id)])
        #expect(e.ws.ledger.files["new/n.txt"]?.text.text == "fresh\n")
    }

    @Test func aForwardedWriteIsNotRecordedAgainWhenItsEntryComes() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        e.write("a.txt", "one\ntwo\n")
        try await e.ws.handleForwardedACPWrite(session: s.id, path: "a.txt", content: "one\nTWO\n")
        #expect(e.read("a.txt") == "one\nTWO\n")
        #expect(e.authors("a.txt") == [.session(s.id)])
        // The server could not hear the answer, wrote the same text itself and logged it.
        e.ws.importWhileAway([e.entry(s, "a.txt", before: "one\ntwo\n", after: "one\nTWO\n", forward: true)])
        await e.ws.settle()
        #expect(e.authors("a.txt") == [.session(s.id)], "the write was recorded twice")
        // A later write of the same text, once the first was matched, is a write of its own.
        try await e.ws.handleForwardedACPWrite(session: s.id, path: "a.txt", content: "other\n")
        #expect(e.authors("a.txt").count == 2)
    }

    @Test func importWithoutTextsReadsTheDiskWhenItStillMatches() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        e.write("a.txt", "old\n")
        e.write("a.txt", "new\n")
        var entry = e.entry(s, "a.txt", before: "old\n", after: "new\n")
        entry.before = nil; entry.after = nil
        e.ws.importWhileAway([entry])
        await e.ws.settle()
        #expect(e.authors("a.txt") == [.session(s.id)])
        // A file that changed again since is not the entry's: nothing is recorded for it.
        e.write("b.txt", "different\n")
        var stale = e.entry(s, "b.txt", before: "x\n", after: "claimed\n")
        stale.before = nil; stale.after = nil
        e.ws.importWhileAway([stale])
        await e.ws.settle()
        #expect(e.authors("b.txt").isEmpty)
    }

    @Test func whileAwayImportRaisesConflictForUnsavedBuffer() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        e.write("a.txt", "one\ntwo\nthree\n")
        await e.ws.open("a.txt")
        let doc = try #require(e.ws.document("a.txt"))
        _ = doc.buffer.replace(4..<7, with: "MINE")  // line 2, unsaved
        #expect(doc.isDirty)
        // The agent rewrote the same line on the server.
        e.write("a.txt", "one\nTWO\nthree\n")
        e.ws.importWhileAway([e.entry(s, "a.txt", before: "one\ntwo\nthree\n", after: "one\nTWO\nthree\n")])
        await e.ws.settle()
        let snap = doc.buffer.snapshot()
        let text = String(decoding: snap.utf8(in: 0..<snap.utf8Count), as: UTF8.self)
        #expect(text.contains("MINE"), "the unsaved typing was overwritten: \(text)")
        #expect(e.warnings(s).contains { $0.contains("overlaps") && $0.contains("your text was kept") })
        #expect(e.authors("a.txt").filter { $0 == .session(s.id) }.count == 1, "the agent write is in the ledger once, as the session's")
    }

    @Test func importMergesNonOverlappingTypingWithoutAConflict() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        e.write("a.txt", "one\ntwo\nthree\n")
        await e.ws.open("a.txt")
        let doc = try #require(e.ws.document("a.txt"))
        _ = doc.buffer.replace(0..<3, with: "ONE")  // line 1, unsaved
        e.write("a.txt", "one\ntwo\nTHREE\n")
        e.ws.importWhileAway([e.entry(s, "a.txt", before: "one\ntwo\nthree\n", after: "one\ntwo\nTHREE\n")])
        await e.ws.settle()
        #expect(e.read("a.txt") == "ONE\ntwo\nTHREE\n")
        #expect(e.warnings(s).allSatisfy { !$0.contains("overlaps") })
    }

    @Test func aGenuineDetachedWriteOfTheSameTextIsStillAttributed() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        e.write("a.txt", "base\n")
        try await e.ws.handleForwardedACPWrite(session: s.id, path: "a.txt", content: "x\n")
        try await e.ws.handleForwardedACPWrite(session: s.id, path: "a.txt", content: "y\n")
        #expect(e.authors("a.txt").count == 2)
        // While away the agent wrote "x" again on the server. It was not a retry of a forward, so it must not eat the old key.
        e.write("a.txt", "x\n")
        e.ws.importWhileAway([e.entry(s, "a.txt", before: "y\n", after: "x\n")])
        await e.ws.settle()
        #expect(e.authors("a.txt").count == 3, "the later write of the same text was not recorded")
    }

    @Test func anEntryWhoseTextTheDiskNoLongerHoldsDoesNotMoveTheLedgerBack() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        e.write("a.txt", "base\n")
        try await e.ws.handleForwardedACPWrite(session: s.id, path: "a.txt", content: "newer\n")
        let before = e.ws.ledger.files["a.txt"]?.text.text
        // An old while-away entry (after = "older") for a file that has moved on since.
        e.ws.importWhileAway([e.entry(s, "a.txt", before: "base\n", after: "older\n")])
        await e.ws.settle()
        #expect(e.ws.ledger.files["a.txt"]?.text.text == before && before == "newer\n")
        #expect(e.authors("a.txt").count == 1)
    }

    /// C8: two sessions that wrote one file while away each keep their own edit, in the order they were made. (Each entry was judged alone
    /// against the disk, which holds only the last writer's text, so the first writer's edit was dropped and the whole change went to the last.)
    @Test func twoSessionsThatWroteOneFileWhileAwayAreEachAttributed() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let first = await e.start("First")
        let second = await e.start("Second")
        e.write("p.txt", "v0\n")
        e.write("p.txt", "v2\n")  // the server's disk: the second session wrote last
        e.ws.importWhileAway([e.entry(first, "p.txt", before: "v0\n", after: "v1\n"), e.entry(second, "p.txt", before: "v1\n", after: "v2\n")])
        await e.ws.settle()
        #expect(e.authors("p.txt") == [.session(first.id), .session(second.id)], "got \(e.authors("p.txt"))")
        #expect(e.ws.ledger.files["p.txt"]?.text.text == "v2\n")
        // The same text from two sessions are two entries (the key names the session): neither skips the other.
        e.write("q.txt", "same\n")
        e.ws.importWhileAway([e.entry(first, "q.txt", before: nil, after: "same\n"), e.entry(second, "q.txt", before: nil, after: "same\n")])
        await e.ws.settle()
        // The text was written once on the disk, so the ledger records it once: for the first of the two entries, in log order.
        #expect(e.authors("q.txt") == [.session(first.id)], "got \(e.authors("q.txt"))")
    }

    /// C8: the keys of what was imported are dropped when the host's log is cleared of it. A later write of the same text (after the file
    /// moved on) is then a write of its own; until the clear they still skip a repeat of the same log.
    @Test func importedKeysAreDroppedWhenTheLogIsCleared() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        e.write("a.txt", "x\n")
        let created = e.entry(s, "a.txt", before: nil, after: "x\n")
        e.ws.importWhileAway([created])
        await e.ws.settle()
        e.ws.whileAwayCleared()
        e.write("a.txt", "y\n")
        e.ws.importWhileAway([e.entry(s, "a.txt", before: "x\n", after: "y\n")])
        await e.ws.settle()
        // The clear did not reach the host: the same log comes again and is skipped.
        e.ws.importWhileAway([e.entry(s, "a.txt", before: "x\n", after: "y\n")])
        await e.ws.settle()
        #expect(e.ws.ledger.files["a.txt"]?.edits.count == 2)
        e.ws.whileAwayCleared()
        // The agent writes "x" again while away: the same session, path and text as the first entry, which was cleared long ago.
        e.write("a.txt", "x\n")
        e.ws.importWhileAway([e.entry(s, "a.txt", before: "y\n", after: "x\n")])
        await e.ws.settle()
        #expect(e.ws.ledger.files["a.txt"]?.text.text == "x\n" && e.ws.ledger.files["a.txt"]?.edits.count == 3,
                "the later write of the same text was skipped by a key that outlived its clear")
    }

    /// NB4: a log imported again because its clear never happened (a crash, or a window that went read-only before it could clear) records
    /// nothing twice, even in a new window (no keys) over the ledger the store wrote: an ACP agent's two writes of one file (no tool use)
    /// stay two edits, and the ledger is not moved back to the first write's text.
    @Test func importingALogWhoseClearNeverHappenedRecordsNothingTwice() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        e.write("a.txt", "v2\n")  // the server's disk: the agent created the file with v1, then wrote v2
        let log = [e.entry(s, "a.txt", before: nil, after: "v1\n"), e.entry(s, "a.txt", before: "v1\n", after: "v2\n")]
        e.ws.importWhileAway(log)
        await e.ws.settle()
        #expect(e.authors("a.txt") == [.session(s.id), .session(s.id)])
        // A new window: no keys, the ledger as the store holds it, and the entries as they cross the wire again.
        e.ws.whileAwayKeys = WhileAwayKeys()
        e.ws.ledger = try JSONDecoder().decode(ProjectLedger.self, from: JSONEncoder().encode(e.ws.ledger))
        let again = try JSONDecoder().decode([WhileAwayEntry].self, from: JSONEncoder().encode(log))
        e.ws.importWhileAway(again)
        await e.ws.settle()
        #expect(e.authors("a.txt") == [.session(s.id), .session(s.id)], "recorded again: \(e.authors("a.txt"))")
        #expect(e.ws.ledger.files["a.txt"]?.text.text == "v2\n")
    }

    /// A Claude session's while-away entry carries its tool use: it is recorded as that tool use's edit, and an entry for a tool use and
    /// file the ledger already holds (a replayed tool result recorded it first) is skipped.
    @Test func anEntryWithAToolUseIsIndexedAndSkippedWhenTheLedgerHoldsIt() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        e.write("a.txt", "new\n")
        var entry = e.entry(s, "a.txt", before: "old\n", after: "new\n")
        entry.toolUseID = "toolu_1"
        e.ws.importWhileAway([entry])
        await e.ws.settle()
        #expect(e.authors("a.txt") == [.session(s.id)])
        #expect(e.ws.ledger.edits(ofToolUse: "toolu_1").map(\.path) == ["a.txt"])
        // The result of that tool use is replayed later (not through the import): the ledger holds it already.
        #expect(e.ws.ledger.hasEdit(ofToolUse: "toolu_1"))
        // The other order: the ledger holds the tool use's edit first (the replayed result), then the entry comes (same key, new log).
        e.write("b.txt", "after\n")
        _ = e.ws.ledger.record(.write(filePath: e.url("b.txt").path, isCreate: false, content: "after\n", originalFile: "before\n", hunks: []),
                               author: .session(s.id), toolUseID: "toolu_2", date: Date())
        #expect(e.authors("b.txt").count == 1)
        var second = e.entry(s, "b.txt", before: "before\n", after: "after\n")
        second.toolUseID = "toolu_2"
        e.ws.importWhileAway([second])
        await e.ws.settle()
        #expect(e.authors("b.txt").count == 1, "the same tool use's edit was recorded twice")
    }

    @Test func toolUseIDIsOptionalAndTolerantOnTheWire() throws {
        let plain = WhileAwayEntry(sessionID: UUID(), path: "a", date: Date(timeIntervalSince1970: 5), beforeSHA256: nil, afterSHA256: "h")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        #expect(try decoder.decode(WhileAwayEntry.self, from: encoder.encode(plain)).toolUseID == nil)
        // An entry from before the field (no member at all) decodes.
        let old = Data(#"{"sessionID":"\#(UUID().uuidString)","path":"a","date":5,"afterSHA256":"h"}"#.utf8)
        #expect(try decoder.decode(WhileAwayEntry.self, from: old).toolUseID == nil)
        var with = plain; with.toolUseID = "toolu_7"
        #expect(try decoder.decode(WhileAwayEntry.self, from: encoder.encode(with)).toolUseID == "toolu_7")
        #expect(with.withoutTexts.toolUseID == "toolu_7")
    }

    @Test func aCancelledForwardedWriteWithdrawsItsCardAndWritesNothing() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        let s = await e.start()
        let ws = e.ws, id = s.id
        let task = Task { try await ws.handleForwardedACPWrite(session: id, path: ".env", content: "C1\n") }
        func card() -> PermissionBlock? { for case .permission(let p) in s.transcript.blocks where p.state == .pending { return p }; return nil }
        await waitUntil("card") { card() != nil }
        let stale = try #require(card())
        task.cancel()
        await waitUntil("withdrawn") { card() == nil }
        await #expect(throws: (any Error).self) { try await task.value }
        // The agent wrote again meanwhile (unprotected here), then someone clicks the stale card: nothing is written.
        try await e.ws.handleForwardedACPWrite(session: s.id, path: "other.txt", content: "C2\n")
        await e.ws.answerPermission(session: s.id, requestID: stale.requestID, allow: true)
        await e.ws.settle()
        #expect(e.read(".env") == nil, "a cancelled request wrote")
        #expect(e.authors(".env").isEmpty && s.status != .awaitingPermission)
    }

    /// A2: the keys of what a pass took stay within `limit`, as the imported ones do (a log near its cap of entries without texts is far
    /// more than that); the keys that were dropped are then not skipped on a repeat of the log, and a clear drops what is left.
    @Test func theUnclearedKeysAreBoundedLikeTheImportedOnes() {
        var keys = WhileAwayKeys()
        let batch = (0 ..< WhileAwayKeys.limit + 500).map { "key-\($0)" }
        keys.noteBatch(batch)
        for key in batch { keys.noteImported(key) }
        #expect(keys.imported.count == WhileAwayKeys.limit)
        #expect(keys.uncleared.count <= WhileAwayKeys.limit, "uncleared holds \(keys.uncleared.count)")
        #expect(keys.uncleared.isSubset(of: Set(keys.imported)), "a key outlived its place in the imported keys")
        keys.cleared()
        #expect(keys.imported.isEmpty && keys.uncleared.isEmpty)
    }

    /// M7: a key imported twice (two identical entries in one batch) that is dropped from the older copy keeps its `uncleared` mark while the
    /// newer copy stays, so a clear still removes it.
    @Test func aKeyImportedTwiceIsClearedWithItsNewerCopy() {
        var keys = WhileAwayKeys()
        keys.noteBatch(["dup"])
        keys.noteImported("dup")
        keys.noteImported("dup")
        for i in 0 ..< WhileAwayKeys.limit - 1 { keys.noteImported("filler-\(i)") }  // pushes the older copy out, not the newer
        #expect(keys.wasImported("dup"))
        keys.cleared()
        #expect(!keys.wasImported("dup"), "a cleared key stayed imported, so a later write of the same text would be skipped")
    }

    /// M6: a local project's ledger write is not announced to the window (only a remote one waits on that), so its chain of writes never
    /// waits on the main actor.
    @Test func aLocalLedgerWriteIsNotAnnounced() async throws {
        let e = AwayEnv(); defer { e.cleanup() }
        nonisolated(unsafe) var told = 0
        e.ws.remoteLedgerWritable = { told += 1 }
        e.write("a.txt", "x\n")
        e.ws.persistLedger()
        await e.ws.settle()
        await Task.yield()
        #expect(e.ws.ledgerPersistCount > 0 && told == 0)
    }
}
