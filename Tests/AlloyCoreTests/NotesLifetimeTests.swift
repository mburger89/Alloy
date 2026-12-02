@testable import AlloyCore
import AlloyTestSupport
import Foundation
import SQLite3
import Testing

private final class Dirs: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func make() -> URL {
        let u = TempFiles.url("alloy-lifetime")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        let r = u.resolvingSymlinksInPath()
        lock.withLock { urls.append(r) }
        return r
    }
    func cleanup() { lock.withLock { urls }.forEach { try? FileManager.default.removeItem(at: $0) } }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(days: Double) { lock.withLock { date = date.addingTimeInterval(days * 86_400) } }
}

private let day: TimeInterval = 86_400

/// Notes expire by last use and are capped per project; the pool file shrinks when rows go.
@MainActor
@Suite(.timeLimit(.minutes(1))) final class NotesLifetimeTests {
    private let dirs = Dirs()
    private let clock = Clock()
    deinit { dirs.cleanup() }

    private func makeWS(root: URL, support: URL) -> Workspace {
        let clock = self.clock
        return Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(),
                         locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in ScriptedTransport() },
                         now: { clock.now })
    }

    private func note(_ topic: String, project: String? = "/p", text: String = "t", date: Date, lastUsed: Date? = nil) -> Note {
        Note(author: UUID(), subject: .topic(topic), text: text, stamp: nil, date: date, project: project, lastUsed: lastUsed)
    }

    // MARK: Model

    @Test func oldRowsWithoutLastUsedDecode() throws {
        let n = note("a", date: Date(timeIntervalSince1970: 5))
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(n)) as? [String: Any])
        json["lastUsed"] = nil
        let decoded = try JSONDecoder().decode(Note.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.lastUsed == nil)
        #expect(decoded.id == n.id)
    }

    @Test func lastUsedRoundTripsThroughJSON() throws {
        let n = note("a", date: Date(timeIntervalSince1970: 5), lastUsed: Date(timeIntervalSince1970: 9))
        #expect(try JSONDecoder().decode(Note.self, from: JSONEncoder().encode(n)).lastUsed == Date(timeIntervalSince1970: 9))
    }

    @Test func projectCapDropsLeastRecentlyUsedWithinThatProjectOnly() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let big = String(repeating: "x", count: 600_000)
        var store = NotesStore()
        let oldUnused = note("u1", project: "/a", text: big, date: t0)
        let servedRecently = note("u2", project: "/a", text: big, date: t0.addingTimeInterval(10), lastUsed: t0.addingTimeInterval(1000))
        let newer = note("u3", project: "/a", text: big, date: t0.addingTimeInterval(20))
        let newest = note("u4", project: "/a", text: big, date: t0.addingTimeInterval(30))
        let other = note("o1", project: "/b", text: big, date: t0)   // /b is under its own cap
        for n in [oldUnused, servedRecently, newer, newest, other] { store.add(n) }
        let dropped = store.enforceProjectLimit(defaultProject: "/a")
        #expect(dropped)
        let ids = Set(store.all.map(\.id))
        #expect(ids.contains(servedRecently.id), "a note served recently survives over older unused ones")
        #expect(ids.contains(other.id), "another project's notes are never dropped for this project's cap")
        let bytes = store.all.filter { $0.project == "/a" }.reduce(0) { $0 + $1.text.utf8.count }
        #expect(bytes <= NotesStore.projectByteLimit)
        // 2.4 MB against a 2 MB cap: one note goes, the least recently used (never served, oldest date).
        #expect(!ids.contains(oldUnused.id) && ids.contains(newer.id) && ids.contains(newest.id))
    }

    @Test func projectCapCountsNilProjectUnderTheDefault() {
        let big = String(repeating: "x", count: 1_200_000)
        var store = NotesStore()
        let a = note("a", project: nil, text: big, date: Date(timeIntervalSince1970: 1))
        let b = note("b", project: "/own", text: big, date: Date(timeIntervalSince1970: 2))
        store.add(a); store.add(b)
        let dropped = store.enforceProjectLimit(defaultProject: "/own")
        #expect(dropped)
        #expect(store.all.map(\.id) == [b.id])
    }

    @Test func unusedExpiryUsesLastUsedThenDate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var store = NotesStore()
        let served29 = note("s", date: now.addingTimeInterval(-90 * day), lastUsed: now.addingTimeInterval(-29 * day))
        let served31 = note("t", date: now.addingTimeInterval(-90 * day), lastUsed: now.addingTimeInterval(-31 * day))
        let unserved29 = note("u", date: now.addingTimeInterval(-29 * day))
        let unserved31 = note("v", date: now.addingTimeInterval(-31 * day))
        for n in [served29, served31, unserved29, unserved31] { store.add(n) }
        let expired = store.expireUnused(before: now.addingTimeInterval(-NotesStore.unusedExpiry))
        #expect(expired)
        #expect(Set(store.all.map(\.id)) == [served29.id, unserved29.id])
        #expect(NotesStore.unusedExpiry == 30 * day && NotesStore.projectByteLimit == 2 * 1024 * 1024)
    }

    // MARK: Workspace

    @Test func servedNoteSurvivesBecauseOfUseAndUnservedOneUsesItsWriteDate() throws {
        let root = dirs.make(), ws = makeWS(root: root, support: dirs.make())
        ws.ensureLoaded()
        #expect(ws.addNote(author: UUID(), subject: .topic("served"), text: "a", stamp: nil))
        #expect(ws.addNote(author: UUID(), subject: .topic("unserved"), text: "b", stamp: nil))
        clock.advance(days: 1)
        _ = ws.lookupTopic("served")
        clock.advance(days: 29)   // 30 days since written, 29 since served
        ws.expireNotes()
        #expect(ws.notes.notes(for: .topic("served")).count == 1)
        #expect(ws.notes.notes(for: .topic("unserved")).count == 1)
        clock.advance(days: 0.5)  // unserved is now 30.5 days old
        ws.expireNotes()
        #expect(ws.notes.notes(for: .topic("unserved")).isEmpty)
        #expect(ws.notes.notes(for: .topic("served")).count == 1)
        clock.advance(days: 1.6)  // served is now 31.1 days since use
        ws.expireNotes()
        #expect(ws.notes.notes(for: .topic("served")).isEmpty)
        // The deletions reached the shared pool.
        ws.pool?.flush()
        #expect(ws.pool?.loadNotes().isEmpty == true)
    }

    @Test func servingUpdatesLastUsedAfterTheBatchFlushAndRoundTrips() throws {
        let ws = makeWS(root: dirs.make(), support: dirs.make())
        ws.ensureLoaded()
        ws.servedFlushDelay = 3600
        _ = ws.addNote(author: UUID(), subject: .topic("t"), text: "hello", stamp: nil)
        ws.pool?.flush()
        clock.advance(days: 2)
        let served = clock.now
        _ = ws.lookupTopic("t")
        #expect(ws.pool?.loadNotes().first?.lastUsed == nil, "the call path does not write")
        ws.flushServedNotes()
        #expect(ws.notes.all.first?.lastUsed == served)
        ws.pool?.flush()
        #expect(ws.pool?.loadNotes().first?.lastUsed == served)
    }

    @Test func aBurstOfServesIsAtMostOnePoolWrite() throws {
        let ws = makeWS(root: dirs.make(), support: dirs.make())
        ws.ensureLoaded()
        ws.servedFlushDelay = 3600
        _ = ws.addNote(author: UUID(), subject: .topic("t"), text: "hello", stamp: nil)
        _ = ws.addNote(author: UUID(), subject: .topic("u"), text: "hello", stamp: nil)
        let pool = try #require(ws.pool)
        pool.flush()
        let base = pool.applyCount
        for i in 0..<60 { clock.advance(days: 0.001); _ = ws.lookupTopic(i.isMultiple(of: 2) ? "t" : "u") }
        #expect(pool.applyCount == base, "no write on the lookup path")
        ws.flushServedNotes()
        ws.flushServedNotes()
        pool.flush()
        #expect(pool.applyCount == base + 1)
    }

    @Test func capAtPoolOpenDropsOldestWithinTheOwnProjectAndReachesThePool() throws {
        let root = dirs.make(), support = dirs.make()
        let own = try #require(NotePath.realPath(root.path))
        let ws0 = makeWS(root: root, support: support)
        let poolURL = ws0.poolURL
        let seed = try KnowledgePool(url: poolURL, onError: { _ in })
        let big = String(repeating: "x", count: 900_000)
        let now = clock.now
        let mine = (0..<3).map { note("m\($0)", project: own, text: big, date: now.addingTimeInterval(Double($0) * -60)) }
        let other = note("o", project: "/other", text: big, date: now.addingTimeInterval(-3600))
        seed.register(KnownProject(root: "/other", name: "other"))
        seed.upsert(notes: mine + [other])
        seed.flush()
        let ws = makeWS(root: root, support: support)
        ws.ensureLoaded()
        ws.pool?.flush()
        let kept = Set(try #require(ws.pool).loadNotes().map(\.id))
        #expect(kept.count == 3)
        #expect(!kept.contains(mine[2].id), "the least recently used (oldest date) goes first")
        #expect(kept.contains(other.id), "another project's notes are untouched")
    }

    @Test func lookupFileNeverWalksTheStore() throws {
        let ws = makeWS(root: dirs.make(), support: dirs.make())
        ws.ensureLoaded()
        ws.servedFlushDelay = 3600
        _ = ws.addNote(author: UUID(), subject: .file("a.swift"), text: "hello", stamp: nil)
        let before = ws.noteStoreWalks
        for _ in 0..<20 { _ = ws.lookupFile("a.swift", key: "a.swift", stamp: nil) }
        #expect(ws.noteStoreWalks == before, "a lookup only records ids; the walk happens at the flush")
        ws.flushServedNotes()
        #expect(ws.notes.all.first?.lastUsed == clock.now)
    }

    @Test func anExpiredNoteIsNotServedNorResurrected() throws {
        let ws = makeWS(root: dirs.make(), support: dirs.make())
        ws.ensureLoaded()
        ws.servedFlushDelay = 3600
        _ = ws.addNote(author: UUID(), subject: .topic("t"), text: "old news", stamp: nil)
        _ = ws.addNote(author: UUID(), subject: .file("a.swift"), text: "old file news", stamp: nil)
        clock.advance(days: 31)
        #expect(ws.lookupTopic("t")?.contains("old news") == false)
        #expect(ws.lookupFile("a.swift", key: "a.swift", stamp: nil)?.contains("old file news") == false)
        ws.flushServedNotes()
        #expect(ws.notes.all.isEmpty, "the flush sweeps it, and the serve attempt did not extend its life")
    }

    @Test func anotherWindowsServeReachesThisWindow() throws {
        let support = dirs.make()
        let a = makeWS(root: dirs.make(), support: support), b = makeWS(root: dirs.make(), support: support)
        a.ensureLoaded(); b.ensureLoaded()
        _ = a.addNote(author: UUID(), subject: .topic("shared"), text: "hi", stamp: nil)
        a.pool?.flush()
        clock.advance(days: 3)
        #expect(b.lookupTopic("shared")?.contains("hi") == true)
        b.flushServedNotes()
        b.pool?.flush()
        _ = a.lookupTopic("shared")   // refreshKnowledge picks up B's write
        #expect(a.notes.all.first?.lastUsed == clock.now)
    }

    @Test func conversionRunsOnThePoolQueueAfterTheOpenReturns() throws {
        let url = dirs.make().appendingPathComponent("knowledge.sqlite")
        _ = try KnowledgePool(url: url, onError: { _ in })
        rawExec(url, "PRAGMA auto_vacuum=0; VACUUM")
        var holder: OpaquePointer?
        sqlite3_open(url.path, &holder)
        defer { sqlite3_close(holder) }
        sqlite3_exec(holder, "BEGIN IMMEDIATE", nil, nil, nil)
        let start = DispatchTime.now()
        let pool = try KnowledgePool(url: url, busyTimeoutMS: 1500, onError: { _ in })
        pool.convertToIncrementalVacuum()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
        #expect(elapsed < 1.0, "neither the open nor scheduling the conversion waits for the file lock")
        sqlite3_exec(holder, "ROLLBACK", nil, nil, nil)
        #expect(pool.pragma("auto_vacuum") == 2, "the queued conversion ran once the lock was free")
    }

    // MARK: Pool file

    private func rawExec(_ url: URL, _ sql: String) {
        var h: OpaquePointer?
        sqlite3_open(url.path, &h)
        sqlite3_exec(h, sql, nil, nil, nil)
        sqlite3_close(h)
    }

    @Test func poolOpenConvertsAutoVacuumToIncremental() throws {
        let url = dirs.make().appendingPathComponent("knowledge.sqlite")
        rawExec(url, "PRAGMA auto_vacuum=0; PRAGMA journal_mode=WAL; CREATE TABLE junk(x); PRAGMA user_version=4")
        let pool = try KnowledgePool(url: url, onError: { _ in })
        #expect(pool.pragma("auto_vacuum") == 0, "the open itself does not convert")
        pool.convertToIncrementalVacuum()
        #expect(pool.pragma("auto_vacuum") == 2)
        let fresh = try KnowledgePool(url: dirs.make().appendingPathComponent("k.sqlite"), onError: { _ in })
        #expect(fresh.pragma("auto_vacuum") == 2)
    }

    @Test func busyVacuumIsSkippedAndRetriedAtTheNextOpen() throws {
        let url = dirs.make().appendingPathComponent("knowledge.sqlite")
        _ = try KnowledgePool(url: url, onError: { _ in })   // creates the schema
        rawExec(url, "PRAGMA auto_vacuum=0; VACUUM")          // back to an unconverted file
        var holder: OpaquePointer?
        sqlite3_open(url.path, &holder)
        defer { sqlite3_close(holder) }
        sqlite3_exec(holder, "BEGIN IMMEDIATE", nil, nil, nil)
        let skipped = try KnowledgePool(url: url, busyTimeoutMS: 50, onError: { _ in })
        skipped.convertToIncrementalVacuum()
        #expect(skipped.pragma("auto_vacuum") == 0, "the VACUUM was skipped, the open succeeded")
        sqlite3_exec(holder, "ROLLBACK", nil, nil, nil)
        let retried = try KnowledgePool(url: url, busyTimeoutMS: 50, onError: { _ in })
        retried.convertToIncrementalVacuum()
        #expect(retried.pragma("auto_vacuum") == 2)
    }

    @Test func deletingNotesShrinksThePool() throws {
        let url = dirs.make().appendingPathComponent("knowledge.sqlite")
        let pool = try KnowledgePool(url: url, onError: { _ in })
        let notes = (0..<300).map { note("n\($0)", text: String(repeating: "y", count: 1900), date: Date(timeIntervalSince1970: Double($0))) }
        pool.upsert(notes: notes)
        pool.flush()
        let grown = try #require(pool.pragma("page_count"))
        pool.delete(noteIDs: notes.map(\.id))
        pool.flush()
        #expect(pool.pragma("page_count") ?? .max < grown)
        #expect(pool.pragma("freelist_count") == 0)
    }
}
