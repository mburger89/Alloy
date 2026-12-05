@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// A latch a test opens when it wants a held call to go on.
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var _arrived = 0
    var arrived: Int { lock.withLock { _arrived } }
    func wait() async {
        lock.withLock { _arrived += 1 }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiters.append(c)
                return false
            }
            if ready { c.resume() }
        }
    }
    func open() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in isOpen = true; defer { waiters = [] }; return waiters }
        for c in all { c.resume() }
    }
}

/// A session on another host whose `start()` is held open: `detach()` and `terminate()` are counted. It has no `stopAndWait` of its
/// own, so the default (which terminates) is what a careless caller would get.
private actor HeldRemote: DetachingTransport {
    private(set) var detached = 0, terminated = 0
    private(set) var sent: [OutboundMessage] = []
    private let latch: Latch
    init(latch: Latch) { self.latch = latch }
    func start() async throws -> AsyncStream<ProcessEvent> {
        await latch.wait()
        return AsyncStream { _ in }
    }
    func send(_ message: OutboundMessage) async throws { sent.append(message) }
    func terminate() async { terminated += 1 }
    func detach() async { detached += 1 }
}

/// A session whose `start()` is held and then fails (the link dropped, the session ended meanwhile).
private actor FailingRemote: DetachingTransport {
    private(set) var terminated = 0
    private let latch: Latch
    init(latch: Latch) { self.latch = latch }
    struct Gone: Error {}
    func start() async throws -> AsyncStream<ProcessEvent> { await latch.wait(); throw Gone() }
    func send(_ message: OutboundMessage) async throws {}
    func terminate() async { terminated += 1 }
    func detach() async {}
}

/// A session on another host that ends while a message is being handed to it: `send` publishes the exit and holds until the test says the
/// window has seen it.
private actor ExitsOnSend: DetachingTransport {
    private(set) var sent: [OutboundMessage] = []
    private let started: Latch, exitSeen: Latch
    private var continuation: AsyncStream<ProcessEvent>.Continuation?
    init(started: Latch, exitSeen: Latch) { self.started = started; self.exitSeen = exitSeen }
    func start() async throws -> AsyncStream<ProcessEvent> {
        await started.wait()
        let (stream, c) = AsyncStream<ProcessEvent>.makeStream()
        continuation = c
        return stream
    }
    func send(_ message: OutboundMessage) async throws {
        sent.append(message)
        continuation?.yield(.exited(status: 1, stderrTail: "gone"))
        await exitSeen.wait()
    }
    func terminate() async {}
    func detach() async {}
}

/// What `project.attach` answered, as a test sets it.
private final class AttachedRoot: @unchecked Sendable {
    private let lock = NSLock()
    private var root: String?
    var value: String? { get { lock.withLock { root } } set { lock.withLock { root = newValue } } }
}

/// A session on another host that the host was already running when a launch asked for it (`start()` attached to it).
private actor RunningRemote: DetachingTransport {
    private(set) var sent: [OutboundMessage] = []
    func start() async throws -> AsyncStream<ProcessEvent> { AsyncStream { _ in } }
    func send(_ message: OutboundMessage) async throws { sent.append(message) }
    func terminate() async {}
    func detach() async {}
    func attachedToRunningSession() async -> Bool { true }
}

/// A session on another host whose `agent.stop` fails (the link is down): it still runs there.
private actor StopFails: DetachingTransport {
    private(set) var terminated = 0
    private var failing = true
    func start() async throws -> AsyncStream<ProcessEvent> { AsyncStream { _ in } }
    func send(_ message: OutboundMessage) async throws {}
    func terminate() async { terminated += 1 }
    func detach() async {}
    func terminationFailure() async -> String? { failing ? "The link is down." : nil }
    func recover() { failing = false }
}

/// Quitting and stopping while a session on another host is being attached (R22): a shutdown only detaches, a user's Stop ends it.
@MainActor @Suite struct RemoteReattachTests {
    private struct Env {
        let ws: Workspace, support: TempDir, session: Session
        let historyGate: Latch
        let home: URL
    }

    private func env(historyHeld: Bool = false, makeTransport: (@Sendable (LaunchConfiguration) -> any SessionTransport)? = nil) async throws -> Env {
        let base = TempFiles.url("alloy-reattach")
        let project = base.appendingPathComponent("p"), support = TempDir("alloy-reattach-support")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let history = Latch()
        let host = GatedHost(gate: { url in if historyHeld, url.pathExtension == "jsonl" { await history.wait() } })
        let ws = Workspace(projectRoot: project.resolvingSymlinksInPath(), appSupport: support.url, settings: AlloySettings(), host: host,
                           locate: { _ in URL(fileURLWithPath: "/srv/bin/claude") }, makeTransport: makeTransport ?? { _ in ScriptedTransport() },
                           home: base.appendingPathComponent("home"))
        let s = await ws.newSession(name: "C")
        await ws.stop(s.id)
        s.status = .dormant
        if historyHeld { s.hasConversation = true; ws.historyPending.insert(s.id) }
        return Env(ws: ws, support: support, session: s, historyGate: history, home: base.appendingPathComponent("home"))
    }

    private func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async {
        for _ in 0 ..< 400 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for \(what)")
    }

    @Test func quitDuringReattachLeavesTheServerSessionRunning() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let latch = Latch()
        let transport = HeldRemote(latch: latch)
        let attach = Task { await e.ws.attachRemoteSession(e.session.id, transport: transport) }
        await waitUntil("start() entered") { latch.arrived == 1 }
        // The window closes while `start()` is still being answered.
        let quit = Task { await e.ws.stopAll() }
        await waitUntil("shutting down") { e.ws.isShuttingDown }
        latch.open()
        await attach.value
        await quit.value
        #expect(await transport.detached >= 1, "the attach let go of the session")
        #expect(await transport.terminated == 0, "a quit never ends a session on the server")
    }

    @Test func userStopDuringReattachStopsIt() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let latch = Latch()
        let transport = HeldRemote(latch: latch)
        let attach = Task { await e.ws.attachRemoteSession(e.session.id, transport: transport) }
        await waitUntil("start() entered") { latch.arrived == 1 }
        await e.ws.stop(e.session.id)
        latch.open()
        await attach.value
        #expect(await transport.terminated == 1, "the user's Stop ends the session")
    }

    @Test func userStopWhileTheHistoryLoadsStopsIt() async throws {
        let e = try await env(historyHeld: true)
        defer { withExtendedLifetime(e.support) {} }
        let start = Latch()
        start.open()
        let transport = HeldRemote(latch: start)
        let attach = Task { await e.ws.attachRemoteSession(e.session.id, transport: transport) }
        await waitUntil("the history read is held") { e.historyGate.arrived >= 1 }
        await e.ws.stop(e.session.id)
        e.historyGate.open()
        await attach.value
        #expect(await transport.terminated == 1, "Stop while the chat loads still ends the session")
    }

    /// If `start()` fails after the user pressed Stop, the host's session may still have been started: it is told to stop all the same.
    /// C3: a stop the host did not take leaves the session running there, so it stays live (a second Stop retries) and the chat says so,
    /// instead of showing Stopped while the agent runs.
    @Test func aFailedStopKeepsTheSessionLiveAndSaysSo() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let transport = StopFails()
        await e.ws.attachRemoteSession(e.session.id, transport: transport)
        await waitUntil("attached") { e.session.status != .dormant }
        // What a session that goes on running keeps: its frozen tool scopes, replay filter, open prompts, claims and unechoed messages.
        let id = e.session.id
        e.ws.remoteLaunchScopes[id] = [.shared]
        e.ws.remoteReplayFilters[id] = RemoteReplayFilter(assistantIDs: [], userIDs: [])
        e.ws.promptInputs["q1"] = (session: id, input: .object([:]))
        e.ws.addClaim(session: id, path: "a.txt", lines: 1...3, note: "mine")
        let told = PendingTold(session: id, updates: [:])
        e.ws.awaitingEcho[UUID()] = told
        await e.ws.stop(e.session.id)
        #expect(e.ws.remoteLaunchScopes[id] == [.shared], "a failed stop dropped the session's tool scopes")
        #expect(e.ws.remoteReplayFilters[id] != nil, "a failed stop dropped the replay filter")
        #expect(e.ws.promptInputs["q1"] != nil, "a failed stop dropped the open prompt's input")
        #expect(e.ws.claims.contains { $0.session == id }, "a failed stop dropped the session's claims")
        #expect(e.ws.awaitingEcho.values.contains { $0.session == id }, "a failed stop settled the session's messages as not sent")
        #expect(await transport.terminated == 1)
        if case .exited = e.session.status { Issue.record("shown as stopped while the agent still runs") }
        let notices = e.session.transcript.blocks.compactMap { b -> String? in if case .notice(_, .error, let text) = b { text } else { nil } }
        #expect(notices.contains { $0.contains("Could not stop") && $0.contains("The link is down.") }, "\(notices)")
        // Once the host takes the stop, the second Stop ends it.
        await transport.recover()
        await e.ws.stop(e.session.id)
        #expect(await transport.terminated == 2)
        if case .exited = e.session.status {} else { Issue.record("the retry did not stop it: \(e.session.status)") }
    }

    private func errorNotices(_ s: Session) -> [String] {
        s.transcript.blocks.compactMap { b -> String? in if case .notice(_, .error, let text) = b { text } else { nil } }
    }

    /// A Close whose stop the host did not take must not orphan the agent still running there: the session stays in the sidebar.
    @Test func aCloseWhoseStopFailsKeepsTheSession() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let transport = StopFails()
        await e.ws.attachRemoteSession(e.session.id, transport: transport)
        await waitUntil("attached") { e.session.status != .dormant }
        let id = e.session.id
        let status = e.session.status
        let closed = await e.ws.closeSession(id)
        #expect(!closed, "a failed stop reported the close as done")
        #expect(e.ws.sessions.contains { $0.id == id }, "a failed stop removed the session from the sidebar")
        #expect(e.ws.closedSessions.isEmpty)
        #expect(e.ws.records.first { $0.id == id }?.closedAt == nil, "a failed stop marked the record closed")
        #expect(e.session.status == status)
        #expect(errorNotices(e.session).contains { $0.contains("Could not stop") && $0.contains("The link is down.") })
        #expect(await transport.terminated == 1)
        // Once the host takes the stop, the retry closes it.
        await transport.recover()
        #expect(await e.ws.closeSession(id))
        #expect(!e.ws.sessions.contains { $0.id == id })
    }

    /// A Delete whose stop the host did not take removes nothing, from any store.
    @Test func aDeleteWhoseStopFailsRemovesNothing() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let transport = StopFails()
        await e.ws.attachRemoteSession(e.session.id, transport: transport)
        await waitUntil("attached") { e.session.status != .dormant }
        let id = e.session.id
        e.ws.told[id] = [:]
        let history = ACPHistory.url(directory: e.ws.projectStoreDirectory.appendingPathComponent("acp-history", isDirectory: true), sessionID: id)
        try FileManager.default.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: history)
        let recordCount = e.ws.records.count
        let deleted = await e.ws.deleteSession(id)
        #expect(!deleted, "a failed stop reported the delete as done")
        #expect(e.ws.sessions.contains { $0.id == id }, "a failed stop removed the session from the sidebar")
        #expect(e.ws.records.count == recordCount && e.ws.records.contains { $0.id == id }, "a failed stop removed the record")
        #expect(e.ws.told[id] != nil, "a failed stop dropped what Alloy told the session")
        #expect(FileManager.default.fileExists(atPath: history.path), "a failed stop removed the history file")
        #expect(errorNotices(e.session).contains { $0.contains("Could not stop") && $0.contains("The link is down.") })
        await transport.recover()
        #expect(await e.ws.deleteSession(id))
        #expect(!e.ws.sessions.contains { $0.id == id })
    }

    @Test func userStopThenAFailedStartStillStopsTheHostSession() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let latch = Latch()
        let transport = FailingRemote(latch: latch)
        let attach = Task { await e.ws.attachRemoteSession(e.session.id, transport: transport) }
        await waitUntil("start() entered") { latch.arrived == 1 }
        await e.ws.stop(e.session.id)
        latch.open()
        await attach.value
        #expect(await transport.terminated == 1)
        // Without a Stop a failed start ends nothing.
        let other = try await env()
        defer { withExtendedLifetime(other.support) {} }
        let l2 = Latch()
        l2.open()
        let t2 = FailingRemote(latch: l2)
        await other.ws.attachRemoteSession(other.session.id, transport: t2)
        #expect(await t2.terminated == 0)
        #expect(other.session.status == .dormant)
    }

    /// M11: the restore seeds the launch scopes from the records, so a persist before the session attaches keeps them and an early
    /// tool call from the running agent already has them.
    @Test func restoredRecordsSeedTheLaunchScopesAndAPersistKeepsThem() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let id = UUID()
        e.ws.records.append(SessionRecord(id: id, name: "Found", colorIndex: 1, hasConversation: false, launchScopes: ["shared"]))
        e.ws.restoreRecordedSessions()
        let found = try #require(e.ws.sessions.first { $0.id == id })
        #expect(found.status == .dormant && e.ws.remoteLaunchScopes[id] == [.shared])
        let list: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/list")])
        let names = (await e.ws.remoteToolCall(session: id, message: list))?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
        #expect(names.contains("notes_lookup"), "an early tool call already has the launch scopes")
        // Sharing is off now; another persist happens before the session attaches.
        var off = e.ws.settings
        off.shareKnowledge = false
        try e.ws.updateSettings(off)
        e.ws.persistSessions()
        #expect(e.ws.records.first { $0.id == id }?.launchScopes == ["shared"], "the persist did not wipe them")
        // And the attach keeps them.
        let latch = Latch()
        latch.open()
        await e.ws.attachRemoteSession(id, transport: HeldRemote(latch: latch))
        #expect(e.ws.remoteLaunchScopes[id] == [.shared])
    }

    @Test func quitWhileTheHistoryLoadsOnlyDetaches() async throws {
        let e = try await env(historyHeld: true)
        defer { withExtendedLifetime(e.support) {} }
        let start = Latch()
        start.open()
        let transport = HeldRemote(latch: start)
        let attach = Task { await e.ws.attachRemoteSession(e.session.id, transport: transport) }
        await waitUntil("the history read is held") { e.historyGate.arrived >= 1 }
        let quit = Task { await e.ws.stopAll() }
        await waitUntil("shutting down") { e.ws.isShuttingDown }
        e.historyGate.open()
        await attach.value
        await quit.value
        let (detached, terminated) = (await transport.detached, await transport.terminated)
        #expect(detached >= 1 && terminated == 0)
    }

    /// C2: the transcript was read after message M's text block and before its tool_use block; the stream then delivers both. The
    /// text is the transcript's, the tool use is new and must show (once).
    @Test func aMessageSplitAcrossTheTranscriptReadShowsItsLaterBlockOnce() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let s = e.session
        let real = realpath(e.ws.projectRoot.path, nil).map { String(cString: $0) } ?? e.ws.projectRoot.path
        let url = TranscriptFile.url(cliSessionID: s.cliSessionID, realProjectPath: real, home: e.home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = #"{"type":"assistant","message":{"id":"msg_m","role":"assistant","content":[{"type":"text","text":"Before the tool"}]},"uuid":"a1","timestamp":"2026-11-07T09:35:53.142Z"}"# + "\n"
        try Data(line.utf8).write(to: url)
        s.hasConversation = true
        await e.ws.reloadChat(s)
        #expect(e.ws.remoteReplayFilters[s.id] != nil, "the transcript's ids are held for the stream")
        let (stream, continuation) = AsyncStream<ProcessEvent>.makeStream()
        let task = e.ws.consume(stream, of: s)
        continuation.yield(.message(.assistantBlock(messageID: "msg_m", block: .text("Before the tool"))))
        continuation.yield(.message(.assistantBlock(messageID: "msg_m", block: .toolUse(id: "toolu_1", name: "Bash", input: .object([:])))))
        continuation.finish()
        await task.value
        let blocks = s.transcript.blocks
        #expect(blocks.filter { if case .assistantText = $0 { true } else { false } }.count == 1, "the text showed twice")
        #expect(blocks.filter { if case .tool(let t) = $0 { t.toolUseID == "toolu_1" } else { false } }.count == 1, "the tool use was lost")
    }

    /// C2: the stream attached after M's text block finished (the live stream starts at the tool_use), and the transcript holds the text:
    /// the tool use must show. Counting the stream's blocks from its first one would have dropped it.
    @Test func aStreamAttachedAfterTheTextBlockStillDeliversTheToolUse() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let s = e.session
        let real = realpath(e.ws.projectRoot.path, nil).map { String(cString: $0) } ?? e.ws.projectRoot.path
        let url = TranscriptFile.url(cliSessionID: s.cliSessionID, realProjectPath: real, home: e.home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = #"{"type":"assistant","message":{"id":"msg_m","role":"assistant","content":[{"type":"text","text":"Before the tool"}]},"uuid":"a1","timestamp":"2026-11-07T09:35:53.142Z"}"# + "\n"
        try Data(line.utf8).write(to: url)
        s.hasConversation = true
        await e.ws.reloadChat(s)
        #expect(e.ws.remoteReplayFilters[s.id] != nil, "the transcript's ids are held for the stream")
        let (stream, continuation) = AsyncStream<ProcessEvent>.makeStream()
        let task = e.ws.consume(stream, of: s)
        continuation.yield(.message(.assistantBlock(messageID: "msg_m", block: .toolUse(id: "toolu_1", name: "Bash", input: .object([:])))))
        continuation.finish()
        await task.value
        let blocks = s.transcript.blocks
        #expect(blocks.filter { if case .assistantText = $0 { true } else { false } }.count == 1, "the text showed twice")
        #expect(blocks.filter { if case .tool(let t) = $0 { t.toolUseID == "toolu_1" } else { false } }.count == 1, "the tool use was lost")
    }

    /// M2: a tool result the ledger already holds an edit for is not recorded a second time while the stream overlaps the chat.
    @Test func aToolResultTheLedgerAlreadyHasIsNotRecordedTwice() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let s = e.session
        e.ws.remoteReplayFilters[s.id] = RemoteReplayFilter(assistantIDs: [], userIDs: [])
        let path = e.ws.projectRoot.appendingPathComponent("a.txt").path
        func result(_ content: String, create: Bool) -> ProcessEvent {
            .message(.toolResult(ToolResultMessage(toolUseID: "tool-1", isError: false, text: "ok",
                                                   result: .write(filePath: path, isCreate: create, content: content, originalFile: create ? nil : "A\n", hunks: []))))
        }
        let (stream, continuation) = AsyncStream<ProcessEvent>.makeStream()
        let task = e.ws.consume(stream, of: s)
        continuation.yield(result("A\n", create: true))
        continuation.yield(result("B\n", create: false))   // the same tool use, delivered again by the overlap
        continuation.finish()
        await task.value
        #expect(e.ws.ledger.files["a.txt"]?.edits.count == 1, "recorded once: \(e.ws.ledger.files["a.txt"]?.edits.count ?? 0)")
        #expect(e.ws.ledger.files["a.txt"]?.text.text == "A\n")
    }

    /// C4: with no replay filter left (the window is over), a replayed result for a tool use the ledger already holds (the other Mac
    /// recorded it before "Reopen here" reloaded the store) is not recorded again: a stale `originalFile` would add an `.outside` revert.
    @Test func aReplayedToolResultAfterTheStoreReloadIsNotRecordedAgain() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let s = e.session
        #expect(e.ws.remoteReplayFilters[s.id] == nil)
        let path = e.ws.projectRoot.appendingPathComponent("a.txt").path
        _ = e.ws.ledger.record(.write(filePath: path, isCreate: true, content: "B\n", originalFile: nil, hunks: []),
                               author: .session(s.id), toolUseID: "tool-1", date: Date())
        let (stream, continuation) = AsyncStream<ProcessEvent>.makeStream()
        let task = e.ws.consume(stream, of: s)
        continuation.yield(.message(.toolResult(ToolResultMessage(toolUseID: "tool-1", isError: false, text: "ok",
            result: .write(filePath: path, isCreate: false, content: "C\n", originalFile: "A\n", hunks: [])))))
        continuation.finish()
        await task.value
        #expect(e.ws.ledger.files["a.txt"]?.edits.count == 1, "recorded again: \(e.ws.ledger.files["a.txt"]?.edits.map(\.author) ?? [])")
        #expect(e.ws.ledger.files["a.txt"]?.text.text == "B\n")
    }

    /// C6: a message sent to a dormant session that is still running on the host reaches it through the attach path: its chat is
    /// reloaded and the (already initialised) agent is not initialised again.
    @Test func aSendToADormantSessionRunningOnTheHostIsAnAttach() async throws {
        let transport = RunningRemote()
        let e = try await env(makeTransport: { _ in transport })
        defer { withExtendedLifetime(e.support) {} }
        e.session.hasConversation = true
        // The scopes it launched with (not today's) stay, as an attach keeps them.
        e.ws.remoteLaunchScopes[e.session.id] = [.plugin("launched-with")]
        await e.ws.send("hello", to: e.session.id)
        #expect(e.ws.remoteLaunchScopes[e.session.id] == [.plugin("launched-with")], "the launch froze today's scopes over the session's own")
        let sent = await transport.sent
        #expect(!sent.contains { if case .control(_, .initialize) = $0 { true } else { false } }, "an attached session was initialised again")
        #expect(sent.contains { if case .user = $0 { true } else { false } }, "the message did not reach the session")
        let notices = e.session.transcript.blocks.compactMap { b -> String? in if case .notice(_, .history, let text) = b { text } else { nil } }
        #expect(!notices.isEmpty, "the chat was not reloaded from the transcript")
        let echoes = e.session.transcript.blocks.filter { if case .user(_, "hello", _, _) = $0 { true } else { false } }
        #expect(echoes.count == 1, "the typed message shows \(echoes.count) times")
    }

    /// C6 minor: a launch that finds the session running keeps the scopes it launched with even when today's settings give none.
    @Test func anAttachingLaunchKeepsTheSessionsScopesWhenTodaysAreEmpty() async throws {
        let transport = RunningRemote()
        let e = try await env(makeTransport: { _ in transport })
        defer { withExtendedLifetime(e.support) {} }
        e.session.hasConversation = true
        var off = AlloySettings(); off.shareKnowledge = false
        try e.ws.updateSettings(off, persist: false)
        #expect(e.ws.toolScopes(for: e.session).isEmpty, "the premise: today's settings give no scopes")
        e.ws.remoteLaunchScopes[e.session.id] = [.shared]
        await e.ws.send("hello", to: e.session.id)
        #expect(e.ws.remoteLaunchScopes[e.session.id] == [.shared], "the launch dropped the session's own scopes")
    }

    /// C9: "Reopen here" withdraws the cards of prompts the host no longer waits on (another Mac answered them).
    @Test func reopeningHereWithdrawsPromptsTheOtherMacAnswered() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let latch = Latch()
        latch.open()
        await e.ws.attachRemoteSession(e.session.id, transport: HeldRemote(latch: latch))
        func ask(_ id: String) {
            e.session.handle(.message(.controlRequest(ControlRequest(requestID: id, kind: .canUseTool(
                toolName: "Write", input: .object([:]), description: "", toolUseID: nil, suggestions: [])))))
        }
        ask("answered-elsewhere"); ask("still-waiting")
        func state(_ id: String) -> PermissionBlock.State? {
            for case .permission(let p) in e.session.transcript.blocks where p.requestID == id { return p.state }
            return nil
        }
        #expect(state("answered-elsewhere") == .pending && state("still-waiting") == .pending)
        await e.ws.reconcileRemotePrompts { _ in ["still-waiting"] }
        #expect(state("answered-elsewhere") == .cancelled && state("still-waiting") == .pending)
        // A host that could not be asked leaves every card as it is.
        ask("later")
        await e.ws.reconcileRemotePrompts { _ in nil }
        #expect(state("later") == .pending)
    }

    /// C5: a realpath that failed answers the spelled path; that is not a learned root, and must not keep the real one (which
    /// `project.attach` answered) from being taken. An edit under the real root is then recorded.
    @Test func aFailedRealpathIsNotALearnedRootAndTheAttachedOneIsTaken() async throws {
        let base = TempFiles.url("alloy-realroot")
        let project = base.appendingPathComponent("p"), support = TempDir("alloy-realroot-support")
        defer { withExtendedLifetime(support) {} }
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let attached = AttachedRoot()
        var host = GatedHost(gate: { _ in })
        host.realpath = { $0 }  // every lookup fails quietly: the spelled path comes back
        host.attachedRoot = { attached.value }
        let ws = Workspace(projectRoot: project.resolvingSymlinksInPath(), appSupport: support.url, settings: AlloySettings(), host: host,
                           locate: { _ in URL(fileURLWithPath: "/srv/bin/claude") }, makeTransport: { _ in ScriptedTransport() },
                           home: base.appendingPathComponent("home"))
        await ws.learnRemoteRealRoot()
        #expect(ws.remoteRealRoot == nil && ws.ledger.realRoots.isEmpty, "a failed lookup was taken for the real root")
        attached.value = "/srv/real/place"
        await ws.learnRemoteRealRoot()
        #expect(ws.remoteRealRoot == "/srv/real/place" && ws.ledger.realRoots == ["/srv/real/place"])
        let recs = ws.ledger.record(.write(filePath: "/srv/real/place/a.txt", isCreate: true, content: "x\n", originalFile: nil, hunks: []),
                                    author: .user, toolUseID: nil, date: Date())
        #expect(recs.count == 1 && ws.ledger.files["a.txt"] != nil, "an edit under the real root was dropped")
    }

    /// A message sent while a session is being attached (it is starting, so it queues) is delivered once the attach is done, in order, and
    /// its bubble survives the chat being rebuilt from the transcript.
    @Test func aMessageSentWhileTheAttachRunsIsDeliveredAfterIt() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        e.session.hasConversation = true
        let latch = Latch()
        let transport = HeldRemote(latch: latch)
        let attach = Task { await e.ws.attachRemoteSession(e.session.id, transport: transport) }
        await waitUntil("start() entered") { latch.arrived == 1 }
        await e.ws.send("first", to: e.session.id)
        await e.ws.send("second", to: e.session.id)
        latch.open()
        await attach.value
        let texts = await transport.sent.compactMap { m -> String? in
            if case .user(let content, _, _) = m { return "\(content)" } else { return nil }
        }
        #expect(texts.count == 2 && texts[0].contains("first") && texts[1].contains("second"), "\(texts)")
        for word in ["first", "second"] {
            let bubbles = e.session.transcript.blocks.filter { if case .user(_, let text, _, _) = $0 { text == word } else { false } }
            #expect(bubbles.count == 1, "\(word) shows \(bubbles.count) times")
        }
    }

    /// C2 minor 2: a message queued during an attach whose start fails is let go of with a notice (it is never stranded silently).
    @Test func aMessageQueuedDuringAFailedAttachIsNotStrandedSilently() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        e.session.hasConversation = true
        let latch = Latch()
        let attach = Task { await e.ws.attachRemoteSession(e.session.id, transport: FailingRemote(latch: latch)) }
        await waitUntil("start() entered") { latch.arrived == 1 }
        await e.ws.send("lost?", to: e.session.id)
        latch.open()
        await attach.value
        #expect(e.session.status == .dormant)
        let notices = e.session.transcript.blocks.compactMap { b -> String? in if case .notice(_, .error, let text) = b { text } else { nil } }
        #expect(notices.contains { $0.hasPrefix("Message not sent") }, "no notice for the message the failed attach left: \(notices)")
        // Nothing waits any more: the next send wakes the session afresh and shows its own bubble once.
        e.ws.reshowQueuedMessages(of: e.session)
        let bubbles = e.session.transcript.blocks.filter { if case .user(_, "lost?", _, _) = $0 { true } else { false } }
        #expect(bubbles.count == 1, "the dropped message shows \(bubbles.count) times")
    }

    /// C2 minor 3: re-showing the queued messages skips a bubble the chat already shows.
    @Test func reshowingQueuedMessagesSkipsABubbleTheChatShows() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        e.session.hasConversation = true
        let latch = Latch()
        let attach = Task { await e.ws.attachRemoteSession(e.session.id, transport: HeldRemote(latch: latch)) }
        await waitUntil("start() entered") { latch.arrived == 1 }
        await e.ws.send("queued one", to: e.session.id)
        e.ws.reshowQueuedMessages(of: e.session)
        let bubbles = e.session.transcript.blocks.filter { if case .user(_, "queued one", _, _) = $0 { true } else { false } }
        #expect(bubbles.count == 1, "the bubble shows \(bubbles.count) times")
        latch.open()
        await attach.value
    }

    /// C2 minor 3 (the lost half): a send whose bubble went into a chat that is rebuilt while the send builds its context still shows its
    /// bubble, once, when it is delivered directly.
    @Test func aSendStraddlingAChatRebuildKeepsItsBubble() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let latch = Latch()
        latch.open()
        let transport = HeldRemote(latch: latch)
        await e.ws.attachRemoteSession(e.session.id, transport: transport)
        #expect(e.session.status == .idle)
        await e.ws.acquireContext(e.session.id)  // holds the send between its bubble and its delivery
        let send = Task { await e.ws.send("straddler", to: e.session.id) }
        await waitUntil("the bubble") { e.session.transcript.blocks.contains { if case .user(_, "straddler", _, _) = $0 { true } else { false } } }
        e.session.transcript = Transcript(projectRoot: e.ws.projectRoot)  // the chat is rebuilt meanwhile
        e.ws.releaseContext(e.session.id)
        await send.value
        let bubbles = e.session.transcript.blocks.filter { if case .user(_, "straddler", _, _) = $0 { true } else { false } }
        #expect(bubbles.count == 1, "the bubble shows \(bubbles.count) times")
        let sent = await transport.sent.contains { if case .user = $0 { true } else { false } }
        #expect(sent, "the message was not delivered")
    }

    /// C2 minor 4: a session that exits while the messages sent during its attach are being delivered says so.
    @Test func aSessionEndingMidDrainSaysTheMessageWasNotSent() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        e.session.hasConversation = true
        let started = Latch(), exitSeen = Latch()
        let transport = ExitsOnSend(started: started, exitSeen: exitSeen)
        let attach = Task { await e.ws.attachRemoteSession(e.session.id, transport: transport) }
        await waitUntil("start() entered") { started.arrived == 1 }
        await e.ws.send("first", to: e.session.id)
        await e.ws.send("second", to: e.session.id)
        started.open()
        await waitUntil("the exit was seen") { if case .exited = e.session.status { true } else { false } }
        exitSeen.open()
        await attach.value
        let notices = e.session.transcript.blocks.compactMap { b -> String? in if case .notice(_, .error, let text) = b { text } else { nil } }
        #expect(notices.contains("Message not sent: session ended"), "\(notices)")
    }

    /// C9: with every card withdrawn the session is no longer waiting on a permission, the withdrawn prompts' inputs are dropped, and this
    /// Mac's own `acp-fs-<n>` approval card is never the host's to withdraw.
    @Test func reconcilingRecomputesTheStatusAndKeepsThisMacsOwnCards() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let latch = Latch()
        latch.open()
        await e.ws.attachRemoteSession(e.session.id, transport: HeldRemote(latch: latch))
        func ask(_ id: String) {
            e.session.handle(.message(.controlRequest(ControlRequest(requestID: id, kind: .canUseTool(
                toolName: "Write", input: .object([:]), description: "", toolUseID: nil, suggestions: [])))))
        }
        func state(_ id: String) -> PermissionBlock.State? {
            for case .permission(let p) in e.session.transcript.blocks where p.requestID == id { return p.state }
            return nil
        }
        ask("gone")
        e.ws.promptInputs["gone"] = (session: e.session.id, input: .object([:]))
        e.session.status = .awaitingPermission
        await e.ws.reconcileRemotePrompts { _ in [] }
        #expect(state("gone") == .cancelled && e.ws.promptInputs["gone"] == nil)
        #expect(e.session.status == .working, "still shown as waiting on a permission: \(e.session.status)")
        ask("acp-fs-7")
        await e.ws.reconcileRemotePrompts { _ in [] }
        #expect(state("acp-fs-7") == .pending, "this Mac's own approval card was withdrawn")
    }

    /// C5, the watcher's lookup: `startWatching` asks the host for the real root too. A lookup that fails answers the spelled path, which
    /// must neither replace a root already learned nor stand in for one not yet learned.
    @Test func aFailedRealpathAtStartWatchingNeitherClobbersNorBlocksTheRealRoot() async throws {
        func workspace(_ host: GatedHost, _ base: URL, _ support: TempDir) throws -> Workspace {
            let project = base.appendingPathComponent("p")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            return Workspace(projectRoot: project.resolvingSymlinksInPath(), appSupport: support.url, settings: AlloySettings(), host: host,
                             locate: { _ in URL(fileURLWithPath: "/srv/bin/claude") }, makeTransport: { _ in ScriptedTransport() },
                             home: base.appendingPathComponent("home"))
        }
        func edit(_ ws: Workspace) -> Int {
            ws.ledger.record(.write(filePath: "/srv/real/place/a.txt", isCreate: true, content: "x\n", originalFile: nil, hunks: []),
                             author: .user, toolUseID: nil, date: Date()).count
        }
        let support = TempDir("alloy-realroot-watch")
        defer { withExtendedLifetime(support) {} }
        // 1. The root is learned from the attach; then the watcher's own lookup fails.
        let learned = AttachedRoot()
        var host = GatedHost(gate: { _ in })
        host.realpath = { $0 }
        host.attachedRoot = { learned.value }
        learned.value = "/srv/real/place"
        let ws = try workspace(host, TempFiles.url("alloy-realroot-watch-a"), support)
        await ws.learnRemoteRealRoot()
        #expect(ws.remoteRealRoot == "/srv/real/place")
        ws.startWatching()
        await ws.settle()
        ws.stopWatching()
        #expect(ws.remoteRealRoot == "/srv/real/place", "the watcher's failed lookup replaced the learned root: \(ws.remoteRealRoot ?? "nil")")
        #expect(edit(ws) == 1, "an edit under the real root was dropped")
        // 2. The attach has not answered when the watcher looks, and the lookup fails; the root is learned afterwards.
        let later = AttachedRoot()
        var host2 = GatedHost(gate: { _ in })
        host2.realpath = { $0 }
        host2.attachedRoot = { later.value }
        let ws2 = try workspace(host2, TempFiles.url("alloy-realroot-watch-b"), support)
        ws2.startWatching()
        await ws2.settle()
        ws2.stopWatching()
        #expect(ws2.remoteRealRoot == nil, "a failed lookup was taken for the real root")
        later.value = "/srv/real/place"
        await ws2.learnRemoteRealRoot()
        #expect(ws2.remoteRealRoot == "/srv/real/place" && edit(ws2) == 1, "the real root could not be learned after the failed lookup")
    }

    /// C4: one ACP tool call can change several files, one result each under the same tool-use id; the ones after the first are not
    /// replays and must be recorded as the session's.
    @Test func aMultiFileToolCallRecordsEveryFileOnARemoteProject() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let s = e.session
        func result(_ name: String) -> ProcessEvent {
            .message(.toolResult(ToolResultMessage(toolUseID: "tool-multi", isError: false, text: "ok",
                result: .write(filePath: e.ws.projectRoot.appendingPathComponent(name).path, isCreate: true, content: "\(name)\n", originalFile: nil, hunks: []))))
        }
        let (stream, continuation) = AsyncStream<ProcessEvent>.makeStream()
        let task = e.ws.consume(stream, of: s)
        continuation.yield(result("a.txt"))
        continuation.yield(result("b.txt"))
        continuation.yield(result("a.txt"))  // a replay of the first: skipped
        continuation.finish()
        await task.value
        #expect(e.ws.ledger.files["a.txt"]?.edits.map(\.author) == [.session(s.id)])
        #expect(e.ws.ledger.files["b.txt"]?.edits.map(\.author) == [.session(s.id)], "the second file of the tool call was not recorded")
    }

    /// M11: the scopes a session launched with are in its record, and a session found running after a restart takes them from there
    /// (not from the settings of the day).
    @Test func launchScopesSurviveInTheSessionRecord() async throws {
        let e = try await env()
        defer { withExtendedLifetime(e.support) {} }
        let s = e.session
        e.ws.remoteLaunchScopes[s.id] = [.shared, .plugin("p1")]
        e.ws.persistSessions()
        #expect(e.ws.records.first { $0.id == s.id }?.launchScopes == ["plugin:p1", "shared"])
        // A record from before has none; one with some round-trips.
        let old = try JSONDecoder().decode(SessionRecord.self, from: Data(#"{"id":"\#(s.id.uuidString)","name":"x","colorIndex":0}"#.utf8))
        #expect(old.launchScopes == nil)
        let again = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(e.ws.records.first { $0.id == s.id }!))
        #expect(again.launchScopes == ["plugin:p1", "shared"])
        // Restart: no recorded scopes in memory, settings have sharing off; the record's scopes are the session's.
        e.ws.remoteLaunchScopes.removeAll()
        var off = e.ws.settings
        off.shareKnowledge = false
        try e.ws.updateSettings(off)
        e.ws.restoreRemoteScopes(for: s)
        #expect(e.ws.remoteLaunchScopes[s.id] == [.shared, .plugin("p1")])
    }
}
