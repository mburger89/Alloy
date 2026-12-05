@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

@MainActor @Suite struct WhileAwayRaceTests {
    /// R20: an import whose disk read is in flight when something else records the same file (a forwarded write, say) must not then
    /// record its own, older text on top.
    @Test func anImportSkipsAnEntryWhoseFileWasRecordedDuringItsRead() async throws {
        let base = TempFiles.url("alloy-away-race")
        let project = base.appendingPathComponent("p"), support = base.appendingPathComponent("s")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = project.resolvingSymlinksInPath()
        let file = root.appendingPathComponent("a.txt")
        try "one\nTWO\nthree\n".write(to: file, atomically: true, encoding: .utf8)
        let box = WorkspaceBox()
        let gateHits = Counter()
        let host = GatedHost(gate: { url in
            guard url.lastPathComponent == "a.txt", gateHits.bump() == 1 else { return }
            // While the import's read of the file is in flight, another session's write of it is recorded.
            await MainActor.run { box.record() }
        })
        let ws = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(), host: host,
                           locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in ScriptedTransport() },
                           home: base.appendingPathComponent("home"))
        box.ws = ws
        await ws.restore()
        let a = await ws.newSession(name: "A")
        let b = await ws.newSession(name: "B")
        box.session = b
        box.url = file
        let entry = WhileAwayEntry(sessionID: a.id, path: "a.txt", date: Date(), beforeSHA256: WhileAwayEntry.hash("one\ntwo\nthree\n"),
                                   afterSHA256: WhileAwayEntry.hash("one\nTWO\nthree\n"), before: "one\ntwo\nthree\n", after: "one\nTWO\nthree\n")
        ws.importWhileAway([entry])
        await ws.settle()
        #expect(gateHits.value >= 1, "the gate ran during the import's read")
        let authors = ws.ledger.files["a.txt"]?.edits.map(\.author) ?? []
        #expect(authors.first == .session(b.id), "the write recorded during the read is the ledger's: \(authors)")
        #expect(!authors.contains(.session(a.id)), "the import did not record its older text on top: \(authors)")
    }
}

@MainActor private final class WorkspaceBox {
    var ws: Workspace?
    var session: Session?
    var url: URL?
    func record() {
        guard let ws, let session, let url else { return }
        ws.recordAgentWrite(by: session, author: .session(session.id), rel: "a.txt", url: url, content: "newer\n", before: nil, isCreate: true, date: Date())
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func bump() -> Int { lock.withLock { n += 1; return n } }
}
