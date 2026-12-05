import AlloyTestSupport
import Foundation
import Testing
@testable import AlloyCore

private final class CDHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var _transports: [ScriptedTransport] = []
    var transports: [ScriptedTransport] { lock.withLock { _transports } }
    var factory: TransportFactory {
        { [self] _ in
            let t = ScriptedTransport()
            lock.withLock { _transports.append(t) }
            return t
        }
    }
}

@Suite final class CloseDeleteSessionTests {
    private var dirs: [URL] = []
    deinit { dirs.forEach { try? FileManager.default.removeItem(at: $0) } }

    private func tempDir() -> URL {
        let u = TempFiles.url("alloy-cd")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        let r = u.resolvingSymlinksInPath()
        dirs.append(r)
        return r
    }

    @MainActor
    private func workspace(_ h: CDHarness, root: URL, support: URL, home: URL) -> Workspace {
        Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(),
                  locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                  makeTransport: h.factory, now: Date.init, home: home)
    }

    private let done = InboundMessage.result(TurnResult(subtype: "success", isError: false, costUSD: 0, inputTokens: 0,
                                                      outputTokens: 0, sessionID: "s", terminalReason: nil))

    /// A workspace with sessions A, B, C, each idle with a conversation.
    @MainActor
    private func three(_ h: CDHarness, root: URL, support: URL, home: URL) async -> (Workspace, [Session]) {
        let ws = workspace(h, root: root, support: support, home: home)
        var made: [Session] = []
        for (i, name) in ["A", "B", "C"].enumerated() {
            let s = await ws.newSession(name: name)
            await h.transports[i].emit(fixture: Fixture.lines("fork-init"))
            await h.transports[i].emit(done)
            await waitUntil("idle \(name)") { s.status == .idle && s.hasConversation }
            made.append(s)
        }
        return (ws, made)
    }

    @Test @MainActor func closeRemovesTheSessionStopsItAndSelectsTheNeighbour() async throws {
        let (root, home, support) = (tempDir(), tempDir(), tempDir())
        let h = CDHarness()
        let (ws, s) = await three(h, root: root, support: support, home: home)
        ws.selectedSessionID = s[1].id
        await ws.closeSession(s[1].id)
        #expect(ws.sessions.map(\.name) == ["A", "C"])
        #expect(ws.selectedSessionID == s[2].id)
        #expect(ws.closedSessions.map(\.name) == ["B"])
        #expect(await h.transports[1].terminated)
        // The last row closing selects the one above; the only row closing leaves nothing selected.
        await ws.closeSession(s[2].id)
        #expect(ws.selectedSessionID == s[0].id)
        await ws.closeSession(s[0].id)
        #expect(ws.sessions.isEmpty && ws.selectedSessionID == nil)
        await ws.stopAll()
    }

    @Test @MainActor func aClosedSessionStaysClosedAfterRestartAndReopensDormantNewestFirst() async throws {
        let (root, home, support) = (tempDir(), tempDir(), tempDir())
        let h1 = CDHarness()
        let (ws1, s) = await three(h1, root: root, support: support, home: home)
        await ws1.closeSession(s[0].id)
        try await Task.sleep(for: .milliseconds(20))
        await ws1.closeSession(s[2].id)
        #expect(ws1.closedSessions.map(\.name) == ["C", "A"])
        await ws1.stopAll()

        let h2 = CDHarness()
        let ws2 = workspace(h2, root: root, support: support, home: home)
        await ws2.restore()
        #expect(ws2.sessions.map(\.name) == ["B"])
        #expect(ws2.closedSessions.map(\.name) == ["C", "A"])
        ws2.reopenSession(s[0].id)
        let a = try #require(ws2.sessions.first { $0.id == s[0].id })
        #expect(a.status == .dormant && a.hasConversation && a.cliSessionID == s[0].cliSessionID)
        #expect(ws2.selectedSessionID == a.id)
        #expect(ws2.closedSessions.map(\.name) == ["C"])
        await ws2.stopAll()

        let ws3 = workspace(CDHarness(), root: root, support: support, home: home)
        await ws3.restore()
        #expect(Set(ws3.sessions.map(\.name)) == ["A", "B"])
        await ws3.stopAll()
    }

    @Test @MainActor func closeAsksOnlyWhileTheSessionIsMidTurn() async throws {
        let (root, home, support) = (tempDir(), tempDir(), tempDir())
        let h = CDHarness()
        let ws = workspace(h, root: root, support: support, home: home)
        let s = await ws.newSession(name: "A")
        await h.transports[0].emit(fixture: Fixture.lines("fork-init"))
        await h.transports[0].emit(done)
        await waitUntil("idle") { s.status == .idle }
        ws.requestClose(s.id)
        await waitUntil("closed") { ws.sessions.isEmpty }
        #expect(ws.sessionPrompt == nil)

        let t = await ws.newSession(name: "B")
        await h.transports[1].emit(fixture: Fixture.lines("fork-init"))
        await waitUntil("working") { t.status == .working }
        ws.requestClose(t.id)
        let prompt = try #require(ws.sessionPrompt)
        #expect(prompt.question == "Close \u{201C}B\u{201D}?")
        #expect(ws.sessions.count == 1)
        prompt.answer(false)
        #expect(ws.sessionPrompt == nil && ws.sessions.count == 1)
        ws.requestClose(t.id)
        ws.sessionPrompt?.answer(true)
        await waitUntil("closed") { ws.sessions.isEmpty }
        #expect(ws.closedSessions.map(\.name).contains("B"))
        await ws.stopAll()
    }

    @Test @MainActor func closeAlsoAsksWhileASendToADormantSessionIsStillLaunching() async throws {
        let (root, home, support) = (tempDir(), tempDir(), tempDir())
        let h = CDHarness()
        let (ws, s) = await three(h, root: root, support: support, home: home)
        await ws.closeSession(s[0].id)
        ws.reopenSession(s[0].id)
        let a = try #require(ws.session(s[0].id))
        #expect(a.status == .dormant)
        await ws.send("hello", to: a.id)
        // The process has not announced itself yet: the message just sent must not be dropped silently.
        ws.requestClose(a.id)
        #expect(ws.sessionPrompt != nil && ws.session(a.id) != nil)
        ws.sessionPrompt?.answer(false)
        await ws.stopAll()
    }

    @Test @MainActor func deleteAlwaysAsksThenRemovesAlloysRecordsButNotTheLedgerOrTheTranscript() async throws {
        let (root, home, support) = (tempDir(), tempDir(), tempDir())
        let h = CDHarness()
        let (ws, s) = await three(h, root: root, support: support, home: home)
        ws.ledger.files["a.txt"] = FileLedger(path: "a.txt", baseline: "x")
        let ledger = ws.ledger
        let transcript = TranscriptFile.url(cliSessionID: s[1].cliSessionID, projectRoot: root, home: home)
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: transcript)
        ws.selectedSessionID = s[1].id
        ws.requestDelete(s[1].id)
        let prompt = try #require(ws.sessionPrompt)
        #expect(prompt.question == "Delete \u{201C}B\u{201D}?")
        #expect(prompt.message == "This can\u{2019}t be undone. Files it changed stay as they are.")
        #expect(ws.sessions.count == 3)
        prompt.answer(true)
        await waitUntil("deleted") { ws.sessions.count == 2 }
        #expect(ws.selectedSessionID == s[2].id)
        #expect(ws.closedSessions.isEmpty)
        #expect(await h.transports[1].terminated)
        #expect(ws.ledger == ledger)
        #expect(FileManager.default.fileExists(atPath: transcript.path))
        await ws.stopAll()

        let ws2 = workspace(CDHarness(), root: root, support: support, home: home)
        await ws2.restore()
        #expect(Set(ws2.sessions.map(\.name)) == ["A", "C"] && ws2.closedSessions.isEmpty)
        await ws2.stopAll()
    }

    @Test @MainActor func deleteDropsWhatAlloyKeptAboutTheSession() async throws {
        let (root, home, support) = (tempDir(), tempDir(), tempDir())
        let h = CDHarness()
        let (ws, s) = await three(h, root: root, support: support, home: home)
        ws.told[s[0].id] = [:]
        let history = ACPHistory.url(directory: ws.projectStoreDirectory.appendingPathComponent("acp-history", isDirectory: true), sessionID: s[0].id)
        try FileManager.default.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: history)
        await ws.deleteSession(s[0].id)
        #expect(ws.told[s[0].id] == nil)
        #expect(!FileManager.default.fileExists(atPath: history.path))
        await ws.stopAll()
    }
}
