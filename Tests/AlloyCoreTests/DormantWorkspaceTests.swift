@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Observation
import Testing

private final class Made: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }
    var factory: TransportFactory {
        { [self] _ in lock.withLock { n += 1 }; return ScriptedTransport() }
    }
}

/// Keeps the scripted transports it hands out, so a test can end a turn on one.
private final class KeptTransports: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [ScriptedTransport] = []
    subscript(i: Int) -> ScriptedTransport { lock.withLock { all[i] } }
    var factory: TransportFactory {
        { [self] _ in let t = ScriptedTransport(); lock.withLock { all.append(t) }; return t }
    }
}

@MainActor
private func makeWS(root: URL, support: URL, made: Made) -> Workspace {
    var settings = AlloySettings()
    settings.followEdits = false
    return Workspace(projectRoot: root, appSupport: support, settings: settings,
                     locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                     makeTransport: made.factory, now: Date.init,
                     writeFile: { d, u, _ in try d.write(to: u, options: .atomic); return false },
                     home: FileManager.default.homeDirectoryForCurrentUser)
}

@MainActor
struct DormantWorkspaceTests {
    private func dir() -> URL {
        let u = TempFiles.url("alloy-dormant")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u.resolvingSymlinksInPath()
    }

    /// A store with two open sessions and one closed, written by a first workspace.
    private func seed(root: URL, support: URL) async {
        let ws = makeWS(root: root, support: support, made: Made())
        _ = await ws.newSession(name: "A")
        _ = await ws.newSession(name: "B")
        let c = await ws.newSession(name: "C")
        await ws.closeSession(c.id)
    }

    @Test func loadSessionListListsRecordedSessionsAndStartsNothing() async {
        let root = dir(), support = dir()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: support) }
        await seed(root: root, support: support)
        let made = Made()
        let ws = makeWS(root: root, support: support, made: made)
        #expect(!ws.isSessionListLoaded)
        await ws.loadSessionList()
        await ws.loadSessionList()
        #expect(ws.sessions.count == 2)
        #expect(ws.sessions.allSatisfy { $0.status == .dormant })
        #expect(ws.serverURL == nil)
        #expect(ws.isSessionListLoaded)
        #expect(made.count == 0)
    }

    @Test func restoreAfterLoadSessionListDoesNotDuplicate() async {
        let root = dir(), support = dir()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: support) }
        await seed(root: root, support: support)
        let ws = makeWS(root: root, support: support, made: Made())
        await ws.loadSessionList()
        await ws.restore()
        #expect(ws.sessions.count == 2)
        #expect(ws.serverURL != nil)
    }

    @Test func onSettingsSavedFiresOnlyForPersistingUpdates() throws {
        let root = dir(), support = dir()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: support) }
        let ws = makeWS(root: root, support: support, made: Made())
        var fired: [AlloySettings] = []
        ws.onSettingsSaved = { fired.append($0) }
        var s = AlloySettings(); s.followEdits = false; s.openProjects = ["/home/me/a"]
        try ws.updateSettings(s)
        #expect(fired == [s])
        var s2 = s; s2.openProjects = ["/home/me/a", "/home/me/b"]
        try ws.updateSettings(s2, persist: false)
        #expect(fired == [s])
    }

    // MARK: needsYou

    private func session(_ status: SessionStatus) -> Session {
        let s = Session(id: UUID(), name: "S", colorIndex: 0, projectRoot: URL(fileURLWithPath: "/home/me/a"))
        s.status = status
        return s
    }

    @Test func needsYouRule() {
        #expect(session(.awaitingPermission).needsYou)
        #expect(session(.failedToLaunch("no claude")).needsYou)
        #expect(session(.exited(status: 1, message: "crashed")).needsYou)
        #expect(!session(.exited(status: 0, message: "Stopped")).needsYou)
        #expect(!session(.dormant).needsYou)
        #expect(!session(.idle).needsYou)
        #expect(!session(.working).needsYou)
        #expect(!session(.starting).needsYou)
    }

    @Test func needsYouWithPendingPermissionBlock() {
        let s = session(.working)
        s.transcript.apply(.controlRequest(ControlRequest(requestID: "r1", kind: .canUseTool(
            toolName: "Bash", input: .object(["command": .string("ls")]), description: "ls", toolUseID: "tu1", suggestions: []))))
        #expect(s.hasPendingPermission)
        #expect(s.needsYou)
    }

    @Test func hasPendingCardIsWrittenOnlyWhenItChanges() {
        final class Counter: @unchecked Sendable { var n = 0 }
        /// Starts watching `hasPendingCard`; the count says how many writes happened since.
        func watch(_ s: Session) -> Counter {
            let counter = Counter()
            withObservationTracking({ _ = s.hasPendingCard }, onChange: { counter.n += 1 })
            return counter
        }
        let s = session(.working)
        var counter = watch(s)
        for i in 0..<5 {
            s.transcript.appendNotice(kind: .commandOutput, text: "block \(i)")
            s.transcript.appendUser(text: "hello \(i)", id: UUID())
        }
        #expect(counter.n == 0, "blocks that are no card do not write hasPendingCard")
        #expect(!s.hasPendingCard && !s.needsYou)
        s.transcript.apply(.controlRequest(ControlRequest(requestID: "r1", kind: .canUseTool(
            toolName: "Bash", input: .object(["command": .string("ls")]), description: "ls", toolUseID: "tu1", suggestions: []))))
        #expect(counter.n == 1)
        #expect(s.hasPendingCard && s.needsYou)
        counter = watch(s)
        s.transcript.appendNotice(kind: .commandOutput, text: "more output while it waits")
        #expect(counter.n == 0, "a block after the card leaves the flag as it was")
        s.transcript.resolvePermission(requestID: "r1", allowed: true)
        #expect(counter.n == 1)
        #expect(!s.hasPendingCard && !s.needsYou)
    }

    @Test func pendingCardCountStaysRightThroughAddResolveCancelAndReplace() {
        var t = Transcript(projectRoot: URL(fileURLWithPath: "/home/me/proj"))
        func scan() -> Int {
            t.blocks.filter {
                switch $0 {
                case .permission(let p): p.state == .pending
                case .question(let q): q.state == .pending
                case .plan(let p): p.state == .pending
                default: false
                }
            }.count
        }
        func ask(_ id: String, _ tool: String, _ input: JSONValue = .object([:])) {
            t.apply(.controlRequest(ControlRequest(requestID: id, kind: .canUseTool(
                toolName: tool, input: input, description: nil, toolUseID: "tu-\(id)", suggestions: []))))
        }
        #expect(t.pendingCardCount == 0)
        ask("p1", "Bash", .object(["command": .string("ls")]))
        ask("q1", "AskUserQuestion", .object(["questions": .array([])]))
        ask("pl1", "ExitPlanMode", .object(["plan": .string("do it")]))
        ask("p2", "Bash", .object(["command": .string("pwd")]))
        #expect(t.pendingCardCount == 4 && scan() == 4)
        // A streamed text delta touches no card: the count is as it was.
        t.apply(.delta(.blockStart(index: 0, kind: "text")))
        t.apply(.delta(.text(index: 0, "hello")))
        #expect(t.pendingCardCount == 4 && scan() == 4)
        // Resolve one of each kind.
        t.resolvePermission(requestID: "p1", allowed: false)
        #expect(t.pendingCardCount == 3 && scan() == 3)
        t.resolvePermission(requestID: "p1", allowed: true)
        #expect(t.pendingCardCount == 3, "a card that is no longer pending is not counted twice")
        t.resolveQuestion(requestID: "q1", answers: [:])
        t.resolvePlan(requestID: "pl1", approved: false, feedback: "no")
        #expect(t.pendingCardCount == 1 && scan() == 1)
        // A withdrawn request replaces the card with a cancelled one.
        t.apply(.controlCancel(requestID: "p2"))
        #expect(t.pendingCardCount == 0 && scan() == 0)
        // Removing text blocks and notices leaves it alone; a card in history that waits is counted.
        ask("p3", "Bash", .object(["command": .string("date")]))
        let notice = t.appendNotice(kind: .commandOutput, text: "x")
        t.removeNotice(id: notice)
        t.finalizeStreaming()
        #expect(t.pendingCardCount == 1 && scan() == 1)
        t.cancelPendingPermissions()
        #expect(t.pendingCardCount == 0 && scan() == 0)
        t.prepend(history: [.permission(PermissionBlock(requestID: "h1", toolName: "Bash", summary: "ls", input: .object([:]), toolUseID: nil))])
        #expect(t.pendingCardCount == 1 && scan() == 1)
        _ = t.cancelPendingPrompts(except: ["h1"])
        #expect(t.pendingCardCount == 1 && scan() == 1, "a kept request stays pending")
        _ = t.cancelPendingPrompts(except: [])
        #expect(t.pendingCardCount == 0 && scan() == 0)
    }

    // MARK: A listed repo reads no transcript

    /// A store with one session that has a conversation (a turn finished on it), written by a first workspace.
    private func seedConversation(root: URL, support: URL) async -> UUID {
        let kept = KeptTransports()
        var settings = AlloySettings()
        settings.followEdits = false
        let ws = Workspace(projectRoot: root, appSupport: support, settings: settings,
                           locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: kept.factory, now: Date.init,
                           writeFile: { d, u, _ in try d.write(to: u, options: .atomic); return false },
                           home: FileManager.default.homeDirectoryForCurrentUser)
        let session = await ws.newSession(name: "Talked")
        await kept[0].emit(.result(TurnResult(subtype: "success", isError: false, costUSD: 0, inputTokens: 0, outputTokens: 0,
                                              sessionID: "s0", terminalReason: nil)))
        for _ in 0..<200_000 where !session.hasConversation { await Task.yield() }
        #expect(session.hasConversation)
        await ws.stopAll()
        return session.id
    }

    @Test func loadSessionListSelectsNothingAndReadsNoTranscript() async {
        let root = dir(), support = dir()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: support) }
        let id = await seedConversation(root: root, support: support)
        let ws = makeWS(root: root, support: support, made: Made())
        await ws.loadSessionList()
        for _ in 0..<50 { await Task.yield() }
        #expect(ws.sessions.map(\.id) == [id])
        #expect(ws.selectedSessionID == nil, "listing selects nothing, so no history load starts")
        #expect(ws.historyLoads.isEmpty)
        #expect(ws.isHistoryPending(id), "the transcript is still unread")
    }

    @Test func restoreAfterLoadSessionListEndsLikeAPlainRestore() async {
        let root = dir(), support = dir()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: support) }
        let id = await seedConversation(root: root, support: support)
        let plain = makeWS(root: root, support: support, made: Made())
        await plain.restore()
        await plain.loadHistory(id)
        let listed = makeWS(root: root, support: support, made: Made())
        await listed.loadSessionList()
        await listed.restore()
        await listed.loadHistory(id)
        #expect(plain.selectedSessionID == id)
        #expect(listed.selectedSessionID == plain.selectedSessionID)
        #expect(listed.historyLoads.keys.sorted { $0.uuidString < $1.uuidString } == plain.historyLoads.keys.sorted { $0.uuidString < $1.uuidString })
        #expect(!listed.isHistoryPending(id))
        #expect(listed.sessions.first?.transcript.blocks.count == plain.sessions.first?.transcript.blocks.count)
        #expect(listed.sessions.map(\.id) == plain.sessions.map(\.id))
        await plain.stopAll()
        await listed.stopAll()
    }
}
