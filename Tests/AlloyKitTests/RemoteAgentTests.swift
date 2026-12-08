@testable import AlloyCore
@testable import AlloyKit
@testable import AlloyRemote
import AlloyRPC
import AlloyTestSupport
import Darwin
import Foundation
import MetalUITesting
import Testing

/// Agent sessions in a remote window, end to end: the real daemon behind the fake ssh (`RemoteWindowRig(agents: true)`), a fake
/// `claude` (`AlloyRemoteTests/Support/fake-claude`) and the scripted ACP agent (`AlloyFakeACP`) that the daemon runs on "the
/// server" (this Mac, in temp folders). Nothing here starts an agent or a shell as this Mac's own, or touches the real `~/.claude`,
/// `~/.alloy` or `~/.ssh`.

private let fakeACPPath: String = {
    let beside = Bundle.allBundles.first { $0.bundleURL.pathExtension == "xctest" }
        .map { $0.bundleURL.deletingLastPathComponent().appendingPathComponent("AlloyFakeACP").path }
    if let beside, FileManager.default.isExecutableFile(atPath: beside) { return beside }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/AlloyFakeACP").path
}()

/// Counts every ask of the secret store.
private final class SpyStore: AgentSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] { lock.withLock { _calls } }
    private func hit(_ what: String) { lock.withLock { _calls.append(what) } }
    func set(_ value: String, agent: String, variable: String) throws { hit("set") }
    func get(agent: String, variable: String) throws -> String? { hit("get"); return "hunter2" }
    func delete(agent: String, variable: String) throws { hit("delete") }
    func deleteAll(agent: String) throws { hit("deleteAll") }
    func names(agent: String) throws -> [String] { hit("names"); return ["API_TOKEN"] }
}

/// Where the fake agents leave their traces (in the rig's server-side scratch folder).
private struct Traces {
    let dir: TempDir
    init(_ rig: RemoteWindowRig) { dir = rig.agentScratch }
    var dump: URL { dir.file("dump") }
    var args: URL { dir.file("args") }
    var log: URL { dir.file("log") }
    var gate: URL { dir.file("gate") }
    var done: URL { dir.file("done") }
    var promptGate: URL { dir.file("prompt-gate") }
    var prompted: URL { dir.file("prompted") }
    var acpLog: URL { dir.file("acp-log") }
    var acpScript: URL { dir.file("acp-script") }
    var sayGate: URL { dir.file("say-gate") }
    var editGate: URL { dir.file("edit-gate") }
    var edited: URL { dir.file("edited") }
    var said: URL { dir.file("said") }
    var claudeEnv: [String: String] { ["FAKE_CLAUDE_DUMP": dump.path, "FAKE_CLAUDE_ARGS": args.path, "FAKE_CLAUDE_LOG": log.path,
                                       "FAKE_CLAUDE_ASSISTANT": "1"] }
}

private func read(_ url: URL) -> String {
    // JSON escapes slashes ("session\/prompt"); tests look for the plain words.
    ((try? String(contentsOf: url, encoding: .utf8)) ?? "").replacingOccurrences(of: "\\/", with: "/")
}

/// The text of the assistant messages the chat shows, in order.
@MainActor private func texts(_ s: Session) -> [String] {
    s.transcript.blocks.compactMap { if case .assistantText(_, let text) = $0 { text } else { nil } }
}

@MainActor private func permissions(_ s: Session) -> [String] {
    s.transcript.blocks.compactMap { if case .permission(let p) = $0 { p.requestID } else { nil } }
}

/// The pid the fake `claude` wrote to its dump file.
private func fakePID(_ traces: Traces) -> pid_t? {
    read(traces.dump).split(separator: "\n").first.flatMap { $0.hasPrefix("pid=") ? pid_t($0.dropFirst(4)) : nil }
}

private final class Box<T>: @unchecked Sendable { var value: T? }
private typealias HeldBox = Box<HeldLaunch>

/// The path as the CLI names a project (symlinks resolved, `/private` kept), asked of this Mac's disk: the server's.
private func realPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// `fakePID`, waiting for the fake agent to have written its dump.
private func awaitPID(_ traces: Traces) async throws -> pid_t {
    for _ in 0 ..< 200 {
        if let pid = fakePID(traces) { return pid }
        try await Task.sleep(for: .milliseconds(25))
    }
    throw CancellationError()
}

private func parent(of pid: pid_t) -> pid_t? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-o", "ppid=", "-p", "\(pid)"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return pid_t(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

/// Writes what the CLI itself would have recorded of a session (the daemon's `claude` here is a fake that writes nothing): the
/// assistant messages, as `TranscriptFile` reads them, where the workspace looks for them.
@MainActor private func writeTranscript(_ rig: RemoteWindowRig, session: Session, messages: [(id: String, text: String)]) async throws {
    // Where the CLI keeps it: under the server user's own HOME (the fixture's), not the daemon's folder.
    let url = TranscriptFile.url(cliSessionID: session.cliSessionID, realProjectPath: realPath(rig.project.url.path), home: rig.ssh.fakeHome.url)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let lines = messages.map {
        #"{"type":"assistant","uuid":"\#(UUID().uuidString.lowercased())","message":{"id":"\#($0.id)","role":"assistant","content":[{"type":"text","text":"\#($0.text)"}]},"timestamp":"2026-12-01T10:00:00.000Z"}"#
    }
    try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
}

private func acpHandshake(_ extra: [String]) -> String {
    ([
        #"{"expect":"initialize"}"#,
        #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":true}},"authMethods":[]}}}"#,
        #"{"expect":"session/new"}"#,
        #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"sessionId":"s1","modes":{"currentModeId":"build","availableModes":[{"id":"build","name":"Build"}]}}}}"#,
    ] + extra).joined(separator: "\n")
}

/// A remote session whose `start()` is held after the host started it: the agent runs on the server while the launch waits.
private final class HeldLaunch: DetachingTransport, @unchecked Sendable {
    let inner: RemoteSessionTransport
    private let lock = NSLock()
    private var _started = false, released = false
    private var waiter: CheckedContinuation<Void, Never>?
    init(_ inner: RemoteSessionTransport) { self.inner = inner }
    var started: Bool { lock.withLock { _started } }
    func release() {
        let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in released = true; defer { waiter = nil }; return waiter }
        w?.resume()
    }
    func start() async throws -> AsyncStream<ProcessEvent> {
        let stream = try await inner.start()
        lock.withLock { _started = true }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let go = lock.withLock { () -> Bool in if released { return true }; waiter = c; return false }
            if go { c.resume() }
        }
        return stream
    }
    func send(_ message: OutboundMessage) async throws { try await inner.send(message) }
    func terminate() async { await inner.terminate() }
    func detach() async { await inner.detach() }
    func stopAndWait(timeout: Duration) async { await inner.stopAndWait(timeout: timeout) }
}

@MainActor
@Suite(.serialized) struct RemoteAgentTests {
    private func acpDefinition(_ traces: Traces, secrets: [String] = []) -> AgentDefinition {
        AgentDefinition(id: "fake-acp", name: "Fake ACP", command: fakeACPPath,
                        env: [EnvVar(name: "FAKE_ACP_SCRIPT", value: traces.acpScript.path), EnvVar(name: "FAKE_ACP_LOG", value: traces.acpLog.path)],
                        secretNames: secrets)
    }

    // MARK: Running on the server

    @Test func remoteClaudeSessionRunsOnServer() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("the session ran its first turn") { s.status == .idle && texts(s) == ["alpha"] }
        await ws.send("hello server", to: s.id)
        await rig.until("the answer") { texts(s).contains("echo:hello server") }
        // The agent is a child of the daemon, not of this app, and got what was typed.
        let pid = try await awaitPID(traces)
        #expect(parent(of: pid) == rig.ssh.daemonPID)
        #expect(read(traces.log).contains("hello server"))
        // Its launch files are the server's own (under the daemon's home), never this Mac's support folder.
        let args = read(traces.args)
        #expect(args.contains("--mcp-config") && args.contains("--settings"))
        #expect(args.contains(rig.ssh.daemonHome.url.path))
        #expect(!args.contains(rig.support.url.path))
        await rig.close()
    }

    /// C7: `agent.start` succeeded but the stream attach after it failed (the link dropped between the two calls): the launch is not
    /// reported failed while the agent runs; the attach is tried again and the session goes on.
    @Test func aLaunchWhoseFirstAttachFailsStillRuns() async throws {
        RemoteSessionTransport.attachFaults = 1
        RemoteSessionTransport.attachRetryPause = .milliseconds(50)
        defer { RemoteSessionTransport.attachFaults = 0; RemoteSessionTransport.attachRetryPause = .seconds(1) }
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("the session ran its first turn") { s.status == .idle && texts(s) == ["alpha"] }
        #expect(RemoteSessionTransport.attachFaults == 0, "the fault was never used")
        await rig.close()
    }

    /// C7: a retried attach that finds the stream gone from the host ends the session (an exit is shown) instead of retrying for ever.
    @Test func aRetriedAttachThatFindsTheStreamGoneEndsTheSession() async throws {
        RemoteSessionTransport.attachFaults = 100
        RemoteSessionTransport.attachFaultsAreGone = true
        RemoteSessionTransport.attachRetryPause = .milliseconds(50)
        defer { RemoteSessionTransport.attachFaults = 0; RemoteSessionTransport.attachFaultsAreGone = false; RemoteSessionTransport.attachRetryPause = .seconds(1) }
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("the session ended") { if case .exited = s.status { true } else { false } }
        await rig.close()
    }

    /// C3: the user's Stop ends the session on the host and lets go of its stream: it must not stay registered (re-attaching on every
    /// reconnect and holding a ring nobody acknowledges).
    @Test func stoppingARemoteSessionClosesItsStream() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let host = try #require(rig.remote.connection.host)
        let s = await ws.newSession(name: "Ada")
        await rig.until("the session ran its first turn") { s.status == .idle && texts(s) == ["alpha"] }
        #expect(host.openStreams().contains { $0.kind == .agent })
        await ws.stop(s.id)
        #expect(!host.openStreams().contains { $0.kind == .agent }, "the stopped session's stream stayed registered")
        // The user's Stop shows "Stopped" (the host's exit, published before it answered the stop, is not shown as an exit) and the chat
        // holds no "exited" notice.
        if case .exited(_, let message) = s.status { #expect(message == "Stopped", "shown as: \(message)") } else { Issue.record("not stopped: \(s.status)") }
        let exits = s.transcript.blocks.compactMap { b -> String? in if case .notice(_, .exited, let text) = b { text } else { nil } }
        #expect(exits.isEmpty, "\(exits)")
        await rig.close()
    }

    /// The daemon launches the Claude CLI with the project's real root, so its Write `file_path` comes back as `/private/var/...` while
    /// the window names the project as `/var/...`: the remote ledger (which compares lexically) must still record it, once, as the session's.
    @Test func remoteClaudeWriteUnderSymlinkedRootReachesTheLedger() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        let target = realPath(rig.project.url.path) + "/made.txt"
        #expect(target != rig.project.url.path + "/made.txt", "the rig's root must be a symlinked spelling")
        rig.fakeClaude(traces.claudeEnv.merging(["FAKE_CLAUDE_WRITE": target]) { $1 })
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("the ledger holds the write") { ws.ledger.files["made.txt"]?.edits.count == 1 }
        #expect(ws.ledger.files["made.txt"]?.edits.map(\.author) == [.session(s.id)])
        #expect(ws.ledger.files.count == 1)
        await rig.close()
    }

    /// C1: while the window is read-only because the link is coming back (not because another Mac took over), a request of the daemon
    /// is answered as a link failure, so the daemon writes the file itself and the while-away import records it. Any other answer
    /// would be taken as this Mac's own decision, and the agent's write would fail.
    @Test func aForwardedRequestWhileReconnectingIsALinkFailure() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let ws = try #require(rig.workspace)
        let host = try #require(rig.remote.connection.host)
        let body = Data(#"{"params":{"sessionID":"\#(UUID().uuidString)","path":"a.txt","content":"x\n"}}"#.utf8)
        func answer() async -> Int? {
            let response = await host.serveClientRequest(RawRequest(id: .number(1), method: "acp.fs.write", body: body))
            if case .failure(let error) = response.result { return error.code }
            return nil
        }
        // The link really goes down, so the window is read-only for the reason a reconnect gives. (Setting `.offline` by hand on a live,
        // owned link would race the window's own ping of the host, which brings it back online as soon as the host answers.)
        try rig.killLink()
        await rig.until("reconnecting") {
            rig.connection.state != .connected && ws.remoteAvailability == .offline(reason: Workspace.reconnectingReason(to: rig.alias))
        }
        #expect(await answer() == HostRPC.ErrorCode.clientUnavailable.rawValue)
        // Another Mac's takeover is a different matter: it keeps its own refusal.
        ws.setRemoteAvailability(.takenOver(by: "Other"))
        let taken = await answer()
        #expect(taken != HostRPC.ErrorCode.clientUnavailable.rawValue)
        ws.setRemoteAvailability(.online)
        await rig.close()
    }

    @Test func remoteACPSessionRunsOnServer() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.agentDefinitions = [acpDefinition(traces)]
        let target = realPath(rig.project.url.path) + "/out.txt"
        try acpHandshake([
            #"{"expect":"session/prompt"}"#,
            #"{"send":{"jsonrpc":"2.0","id":77,"method":"fs/write_text_file","params":{"sessionId":"s1","path":"\#(target)","content":"from the agent\n"}}}"#,
            #"{"expectResponse":77}"#,
            #"{"send":{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","messageId":"a","content":{"type":"text","text":"Done writing"}}}}}"#,
            #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"stopReason":"end_turn"}}}"#,
            #"{"sleep":60000}"#,
        ]).write(to: traces.acpScript, atomically: true, encoding: .utf8)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Acp", backend: .acp(agentID: "fake-acp"))
        await rig.until("the agent is up") { s.status == .idle }
        await ws.send("write it", to: s.id)
        // The agent's write came to this Mac as a request of the daemon (`acp.fs.write`), which applied it on the server's disk.
        await rig.until("the file") { read(URL(fileURLWithPath: target)) == "from the agent\n" }
        // It was forwarded and applied here (not written by the daemon on its own: its while-away log is empty).
        await rig.until("the forwarded write is noted") { ws.whileAwayKeys.forwarded.count == 1 }
        // The project root is reached through a symlink (the rig's `/var/...` is `/private/var/...`), and the write came in by its real
        // path: the ledger still holds exactly one edit of `out.txt`, the session's.
        await rig.until("the ledger holds the write") { ws.ledger.files["out.txt"]?.edits.count == 1 }
        #expect(ws.ledger.files["out.txt"]?.edits.map(\.author) == [.session(s.id)])
        #expect(ws.ledger.files.count == 1)
        let logs = (try? FileManager.default.contentsOfDirectory(at: rig.ssh.daemonHome.url.appendingPathComponent("projects"), includingPropertiesForKeys: nil)) ?? []
        #expect(logs.allSatisfy { read($0.appendingPathComponent("while-away.jsonl")).isEmpty })
        await rig.until("the turn ended") { texts(s).contains { $0.contains("Done writing") } && s.status == .idle }
        #expect(read(traces.acpLog).contains("session/prompt"), "the agent ran where the log is (the server)")
        await rig.close()
    }

    // MARK: Nothing from this Mac

    @Test func remoteLaunchNeverReadsLaptopKeychain() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        let spy = SpyStore()
        rig.secrets = spy
        rig.agentDefinitions = [acpDefinition(traces, secrets: ["API_TOKEN"])]
        try acpHandshake([#"{"sleep":60000}"#]).write(to: traces.acpScript, atomically: true, encoding: .utf8)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let claude = await ws.newSession(name: "Ada")
        let acp = await ws.newSession(name: "Acp", backend: .acp(agentID: "fake-acp"))
        await rig.until("both started") { claude.status == .idle && acp.status == .idle }
        await ws.settle()
        #expect(spy.calls.isEmpty, "the Keychain was asked: \(spy.calls)")
        await rig.close()
    }

    @Test func remoteLaunchWritesNoLaptopLaunchFiles() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("running") { s.status == .idle }
        // This Mac has no launch files and no MCP token for the session...
        #expect(!FileManager.default.fileExists(atPath: ws.sessionLaunchFiles.root.path))
        #expect(ws.mcpTokens.isEmpty)
        // ...the server made its own, in a 0700 folder, files 0600.
        let launch = rig.ssh.daemonHome.url.appendingPathComponent("Alloy/session-launch/\(s.id.uuidString.lowercased())")
        #expect(FileManager.default.fileExists(atPath: launch.appendingPathComponent("mcp.json").path))
        let folderMode = ((try? FileManager.default.attributesOfItem(atPath: launch.path)[.posixPermissions] as? Int) ?? 0) & 0o777
        #expect(folderMode == 0o700)
        await rig.close()
    }

    // MARK: Detach, reattach

    @Test func quitDetachesAndReopenShowsRunningSession() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        var ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle && texts(s) == ["alpha"] }
        await ws.settle()
        let pid = try await awaitPID(traces)
        try await writeTranscript(rig, session: s, messages: [("msg_alpha", "alpha")])
        // Quit: the window detaches. The agent lives on.
        await rig.closeWindow()
        #expect(kill(pid, 0) == 0, "the agent survived the quit")
        try await rig.reopen(liveTerminal: false)
        ws = try #require(rig.workspace)
        let again = try #require(ws.sessions.first { $0.id == s.id })
        // Running, not dormant; its earlier chat is shown once; and it answers.
        #expect(again.status == .idle)
        await rig.until("the earlier chat") { texts(again) == ["alpha"] }
        await ws.send("welcome back", to: again.id)
        await rig.until("answered") { texts(again).contains("echo:welcome back") }
        #expect(texts(again) == ["alpha", "echo:welcome back"])
        #expect(read(traces.log).contains("welcome back"))
        #expect(fakePID(traces) == pid && kill(pid, 0) == 0, "the same process answered")
        // Stopping the session is what ends it.
        await ws.stop(again.id)
        for _ in 0 ..< 100 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(kill(pid, 0) != 0, "an explicit stop ends the agent")
        await rig.close()
    }

    /// Review Focus 3: a permission prompt the agent raises while no Mac is attached is there when the window comes back, once.
    @Test func promptRaisedWhileAwayShowsOnReattach() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        var env = traces.claudeEnv
        env["FAKE_CLAUDE_PROMPT"] = "1"
        env["FAKE_CLAUDE_PROMPT_GATE"] = traces.promptGate.path
        env["FAKE_CLAUDE_PROMPTED"] = traces.prompted.path
        rig.fakeClaude(env)
        try await rig.open()
        var ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle }
        await ws.settle()
        await rig.closeWindow()
        // Raised with nobody attached.
        try Data().write(to: traces.promptGate)
        await rig.until("the agent asked") { FileManager.default.fileExists(atPath: traces.prompted.path) }
        try await rig.reopen(liveTerminal: false)
        ws = try #require(rig.workspace)
        let again = try #require(ws.sessions.first { $0.id == s.id })
        await rig.until("both prompts") { permissions(again).count >= 2 }
        try await Task.sleep(for: .milliseconds(300))
        rig.tick()
        #expect(permissions(again) == ["req-1", "req-2"], "each prompt once, in order")
        #expect(again.status == .awaitingPermission)
        // Answering one reaches the agent.
        await ws.answerPermission(session: again.id, requestID: "req-1", allow: true)
        await rig.until("the agent heard the allow") { read(traces.log).contains("\"behavior\":\"allow\"") }
        await ws.answerPermission(session: again.id, requestID: "req-2", allow: false)
        // The chat goes on: the agent's answers show, and the session leaves "awaiting permission".
        await rig.until("the agent went on") { texts(again).contains("continued") && texts(again).contains("denied") && again.status != .awaitingPermission }
        #expect(again.status != .awaitingPermission)
        await rig.close()
    }

    /// Review Focus 2: a gap (the host's ring no longer reaches back) reloads the transcript, then goes on live; no message is
    /// shown twice and none is lost.
    @Test func agentGapReloadsTranscriptThenLiveWithoutDuplicates() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        var env = traces.claudeEnv
        env["FAKE_CLAUDE_FLOOD"] = "12"          // 12 deltas of 30,000 characters
        env["FAKE_CLAUDE_GATE"] = traces.gate.path
        env["FAKE_CLAUDE_DONE"] = traces.done.path
        rig.fakeClaude(env)
        rig.ssh.set("ALLOY_HOST_AGENT_RING_CAP", "262144")   // the ring holds less than the flood
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle && texts(s) == ["alpha"] }
        await ws.settle()
        // The link drops; the agent floods and says "beta" while this Mac is gone, past what the ring keeps.
        try rig.killLink()
        await rig.until("reconnecting") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        try Data().write(to: traces.gate)
        await rig.until("the flood is over") { FileManager.default.fileExists(atPath: traces.done.path) }
        // What the CLI recorded meanwhile (alpha and beta, whole).
        try await writeTranscript(rig, session: s, messages: [("msg_alpha", "alpha"), ("msg_beta", "beta")])
        rig.connection.retryNow()
        await rig.until("reconnected") { rig.connection.state == .connected && ws.remoteAvailability == .online }
        await rig.until("the reloaded chat") { texts(s) == ["alpha", "beta"] }
        try await Task.sleep(for: .milliseconds(500))
        rig.tick()
        #expect(texts(s) == ["alpha", "beta"], "reloaded once: nothing doubled, nothing missing")
        // And it is live again from there.
        await ws.send("again", to: s.id)
        await rig.until("live") { texts(s).contains("echo:again") }
        #expect(texts(s) == ["alpha", "beta", "echo:again"])
        await rig.close()
    }

    /// C10/I1: after a gap the daemon goes live right after the note; the first live item is delivered, even when it is a whole single-item
    /// event (a permission prompt), not discarded as the tail of a message the reader never saw.
    @Test func theFirstLiveEventAfterAnAgentGapIsDelivered() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        var env = traces.claudeEnv
        env["FAKE_CLAUDE_FLOOD"] = "12"
        env["FAKE_CLAUDE_GATE"] = traces.gate.path
        env["FAKE_CLAUDE_DONE"] = traces.done.path
        rig.fakeClaude(env)
        rig.ssh.set("ALLOY_HOST_AGENT_RING_CAP", "262144")
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle && texts(s) == ["alpha"] }
        await ws.settle()
        try rig.killLink()
        await rig.until("reconnecting") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        try Data().write(to: traces.gate)
        await rig.until("the flood is over") { FileManager.default.fileExists(atPath: traces.done.path) }
        try await writeTranscript(rig, session: s, messages: [("msg_alpha", "alpha"), ("msg_beta", "beta")])
        rig.connection.retryNow()
        await rig.until("reconnected") { rig.connection.state == .connected && ws.remoteAvailability == .online }
        await rig.until("the reloaded chat") { texts(s) == ["alpha", "beta"] }
        // The agent's next event is one whole item: a permission prompt. It is the first thing after the gap note.
        await ws.send("ask", to: s.id)
        await rig.until("the prompt shows") { permissions(s).contains("req-ask") }
        await rig.close()
    }

    /// Review Focus 5: a second Mac that opens the project takes a running session over; the first Mac only detaches.
    @Test func takeoverMovesALiveSessionToTheNewMac() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let first = try #require(rig.workspace)
        let s = await first.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle }
        await first.settle()
        let pid = try await awaitPID(traces)
        let other = try await rig.openOtherMac()
        let moved = try #require(other.workspace.sessions.first { $0.id == s.id })
        await rig.until("the first Mac knows") { first.remoteAvailability == .takenOver(by: "Other Mac") }
        // The session is running on the second Mac, and answers there.
        #expect(moved.status == .idle)
        await other.workspace.send("from the other Mac", to: moved.id)
        await rig.until("answered there") { texts(moved).contains("echo:from the other Mac") }
        #expect(!texts(s).contains("echo:from the other Mac"), "the first Mac no longer follows it")
        // The first Mac going away is a detach: the agent stays.
        await rig.closeWindow()
        #expect(kill(pid, 0) == 0, "the first Mac's close did not end the session")
        await other.workspace.send("still here", to: moved.id)
        await rig.until("still answering") { texts(moved).contains("echo:still here") }
        await other.workspace.stop(moved.id)
        for _ in 0 ..< 100 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(kill(pid, 0) != 0)
        await rig.closeOther(other)
        try? FileManager.default.removeItem(at: other.support.url)
    }

    /// C13: Mac A starts a session, Mac B takes the project, Mac B starts another, Mac A "Reopen here": A shows B's session running
    /// (its chat, answering) like a window-open attach, and does not attach its own twice.
    @Test func reopenHereAttachesTheSessionsTheOtherMacStarted() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let first = try #require(rig.workspace)
        // The window's own first session (made at open, dormant) is not part of this story.
        await first.closeSession(try #require(first.sessions.first).id)
        let ada = await first.newSession(name: "Ada")
        await rig.until("Ada's first turn") { ada.status == .idle && texts(ada) == ["alpha"] }
        await first.settle()
        let other = try await rig.openOtherMac()
        await rig.until("the first Mac knows") { first.remoteAvailability == .takenOver(by: "Other Mac") }
        let bea = await other.workspace.newSession(name: "Bea")
        await rig.until("Bea's first turn") { bea.status == .idle && texts(bea) == ["alpha"] }
        await other.workspace.settle()
        try await writeTranscript(rig, session: bea, messages: [("msg_beta", "alpha")])

        await rig.remote.reopenHere()
        #expect(first.remoteAvailability == .online)
        // B's session shows here, running, with its chat; Ada is still the one session of hers.
        await rig.until("Bea shows running here") { first.sessions.first { $0.id == bea.id }?.status == .idle }
        let mine = try #require(first.sessions.first { $0.id == bea.id })
        await rig.until("Bea's chat") { texts(mine) == ["alpha"] }
        #expect(first.sessions.count == 2)
        // Ada, this Mac's own, still runs on its one stream: it answers once (a second attach would show the reply twice).
        #expect(ada.status == .idle)
        await first.send("hello ada", to: ada.id)
        await rig.until("Ada answers") { texts(ada).contains("echo:hello ada") }
        await first.settle()
        #expect(texts(ada).filter { $0 == "echo:hello ada" }.count == 1)
        await first.send("from here", to: mine.id)
        await rig.until("Bea answers here") { texts(mine).contains("echo:from here") }
        await rig.closeOther(other)
        try? FileManager.default.removeItem(at: other.support.url)
        await rig.close()
    }

    // MARK: While away

    @Test func whileAwayEditsLandInLedgerOnReattach() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.agentDefinitions = [acpDefinition(traces)]
        let target = rig.project.url.appendingPathComponent("away.txt").path
        try acpHandshake([
            #"{"expect":"session/prompt"}"#,
            #"{"sleep":2500}"#,
            #"{"send":{"jsonrpc":"2.0","id":88,"method":"fs/write_text_file","params":{"sessionId":"s1","path":"\#(target)","content":"written while away\n"}}}"#,
            #"{"expectResponse":88}"#,
            #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"stopReason":"end_turn"}}}"#,
            #"{"sleep":60000}"#,
        ]).write(to: traces.acpScript, atomically: true, encoding: .utf8)
        try await rig.open()
        var ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Acp", backend: .acp(agentID: "fake-acp"))
        await rig.until("up") { s.status == .idle }
        await ws.send("go", to: s.id)
        await rig.until("the agent has the prompt") { read(traces.acpLog).contains("session/prompt") }
        await ws.settle()
        await rig.closeWindow()
        // The write happens with nobody attached: the daemon makes it and logs it.
        await rig.until("the write") { read(URL(fileURLWithPath: target)) == "written while away\n" }
        func awayLog() -> URL? {
            let dirs = (try? FileManager.default.contentsOfDirectory(at: rig.ssh.daemonHome.url.appendingPathComponent("projects"), includingPropertiesForKeys: nil)) ?? []
            return dirs.map { $0.appendingPathComponent("while-away.jsonl") }.first { read($0).contains("away.txt") }
        }
        await rig.until("the daemon logged it") { awayLog() != nil }
        let log = try #require(awayLog())
        // M5: the watches start right after the import (the window calls `remoteAfterImport` there), before the sessions attach.
        let atWatchStart = Box<[String]>()
        try await rig.reopen(make: { host in
            let made = rig.makeAgentWorkspace(host, support: rig.support.url)
            made.remoteAfterImport = { [weak made] in
                guard let made else { return }
                let imported = made.ledger.files["away.txt"]?.edits.map(\.author) == [.session(s.id)]
                let status = made.sessions.first { $0.id == s.id }?.status
                atWatchStart.value = [imported ? "imported" : "not imported", status == .dormant ? "not attached yet" : "attached"]
            }
            return made
        }, liveTerminal: false)
        ws = try #require(rig.workspace)
        #expect(atWatchStart.value == ["imported", "not attached yet"], "watches start after the import and before the attach: \(String(describing: atWatchStart.value))")
        // `reopen` returned: the import ran inside the restore, so the write is already the session's in the ledger.
        #expect(ws.ledger.files["away.txt"]?.edits.map(\.author) == [.session(s.id)])
        #expect(ws.changedFiles.contains { $0.path == "away.txt" })
        #expect(read(log).isEmpty, "the log was cleared once imported")
        await rig.close()
    }

    /// U6: the window-open while-away import may not hold the open for long: past its deadline the window opens and attaches the running
    /// sessions, and what the import has not taken in stays on the host.
    @Test func theWindowOpenImportIsCutOffAtItsDeadline() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle && texts(s) == ["alpha"] }
        await ws.settle()
        try await writeTranscript(rig, session: s, messages: [("msg_alpha", "alpha")])
        await rig.closeWindow()
        // The import is held (its gate waits for the test); the window must not wait for it past the deadline.
        let release = Box<Bool>()
        let started = ContinuousClock.now
        try await rig.reopen(liveTerminal: false, importGate: {
            // A safety bound for a window that never gives up on the import; the deadline is what ends the wait.
            for _ in 0 ..< 600 where release.value != true { try? await Task.sleep(for: .milliseconds(25)) }
        }, configure: { $0.openImportDeadline = .milliseconds(300) })
        let opened = ContinuousClock.now - started
        defer { release.value = true }
        #expect(opened < .seconds(10), "the open waited for the held import (\(opened))")
        let again = try #require(rig.workspace.sessions.first { $0.id == s.id })
        await rig.until("the running session attached") { again.status == .idle }
        release.value = true
        await rig.close()
    }

    /// U6: an `agent.list` that could not be asked at window open is asked again when the link is back, and the running session attaches then.
    @Test func aFailedAgentListAtOpenIsRetriedOnReattach() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle && texts(s) == ["alpha"] }
        await ws.settle()
        try await writeTranscript(rig, session: s, messages: [("msg_alpha", "alpha")])
        await rig.closeWindow()
        try await rig.reopen(liveTerminal: false, configure: { $0.failNextAgentLists = 1 })
        let again = try #require(rig.workspace.sessions.first { $0.id == s.id })
        #expect(again.status == .dormant, "the list failed, so nothing attached at open")
        // The link drops and comes back: the reattach asks again.
        try rig.killLink()
        await rig.until("backing off") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        rig.clock.advance(by: 60)
        await rig.until("running after the reattach") { again.status == .idle }
        await rig.until("its chat") { texts(again) == ["alpha"] }
        await rig.close()
    }

    /// I1: the other Mac's link drops, its agent edits a file with nobody attached, and "Reopen here" takes the project back: the import of
    /// that while-away entry lands before the outside re-sync looks at the file, so the edit is the session's, not an outside edit.
    @Test func reopenHereImportsTheWhileAwayEditBeforeTheOutsideResync() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        let target = try claudeEditRig(rig, traces)
        try await rig.open()
        let first = try #require(rig.workspace)
        // This Mac has the file open, so the re-sync looks at its stamp when the project comes back.
        await first.open("edited.txt")
        // And the ledger tracks it (an earlier edit of this Mac's), so a file that changed meanwhile is an outside edit unless imported first.
        _ = try #require(first.document("edited.txt")).buffer.replace(0..<0, with: "mine\n")
        try await first.save("edited.txt")
        await first.settle()
        let before = first.ledger.files["edited.txt"]?.edits.count ?? 0
        #expect(before == 1)
        let other = try await rig.openOtherMac()
        await rig.until("the first Mac knows") { first.remoteAvailability == .takenOver(by: "Other Mac") }
        let bea = await other.workspace.newSession(name: "Bea")
        await rig.until("Bea idle") { bea.status == .idle }
        await other.workspace.settle()
        // The other Mac's link drops (it was the last ssh started); the agent edits with nobody attached.
        try rig.killLink()
        try Data().write(to: traces.editGate)
        await rig.until("the edit") { FileManager.default.fileExists(atPath: traces.edited.path) }
        await rig.until("the daemon logged it") { !awayEntries(rig, naming: "edited.txt").isEmpty }

        let outsideBefore = first.outsideEditsRecorded
        await rig.remote.reopenHere()
        await rig.until("online") { first.remoteAvailability == .online }
        await first.settle()
        #expect(first.outsideEditsRecorded == outsideBefore, "the outside re-sync recorded the agent's write as an outside edit before the import")
        #expect(read(target) == "edited by claude\n")
        let edits = first.ledger.files["edited.txt"]?.edits ?? []
        #expect(edits.suffix(from: before).map(\.author) == [.session(bea.id)], "the edit was not the session's: \(edits.map(\.author))")
        await rig.closeOther(other)
        try? FileManager.default.removeItem(at: other.support.url)
        await rig.close()
    }

    /// NB1: what a held "Reopen here" does when the window goes away again before the import is done. The release must not run the outside
    /// re-sync of a window that is read-only again (the link dropped, or another Mac took the project): it stays suspended until the next
    /// `.online` runs a whole re-sync.
    @MainActor private func heldReopen(_ rig: RemoteWindowRig, interruptWith interrupt: @MainActor (Workspace, RemoteWindowRig, (window: RemoteWindow, workspace: Workspace, support: TempDir), pid_t) async throws -> Void) async throws {
        let first = try #require(rig.workspace)
        let pidA = try #require(rig.ssh.lastSSHPID)
        let other = try await rig.openOtherMac()
        await rig.until("the first Mac knows") { first.remoteAvailability == .takenOver(by: "Other Mac") }
        let release = Box<Bool>()
        rig.remote.importGate = { for _ in 0 ..< 600 where release.value != true { try? await Task.sleep(for: .milliseconds(25)) } }
        let reopen = Task { await rig.remote.reopenHere() }
        await rig.until("the re-sync is held") { first.remoteState.resyncParked != nil }
        try await interrupt(first, rig, other, pidA)
        release.value = true
        await reopen.value
        await first.settle()
        #expect(first.remoteState.suspended, "the release ran the outside re-sync of a window that is read-only again")
        #expect(first.remoteReadOnlyReason != nil)
        #expect(first.autosave.paused, "autosave was resumed under a dead link or a takeover")
        #expect(!first.remoteState.holdOutside && first.remoteState.resyncParked == nil)
        await rig.closeOther(other)
        try? FileManager.default.removeItem(at: other.support.url)
    }

    @Test func aLinkDropDuringTheHeldReopenImportKeepsTheWindowReadOnly() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        rig.fakeClaude(Traces(rig).claudeEnv)
        try await rig.open()
        try await heldReopen(rig) { _, rig, _, pidA in
            kill(pidA, SIGKILL)
            await rig.until("backing off") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        }
        await rig.close()
    }

    @Test func aTakeoverDuringTheHeldReopenImportKeepsTheWindowReadOnly() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        rig.fakeClaude(Traces(rig).claudeEnv)
        try await rig.open()
        try await heldReopen(rig) { first, rig, other, _ in
            await other.window.reopenHere()  // the other Mac takes the project back
            await rig.until("taken over again") { first.remoteAvailability == .takenOver(by: "Other Mac") }
        }
        await rig.close()
    }

    /// The hold ends on the import's deadline path too: the window is not left parked.
    @Test func aReopenImportCutOffAtItsDeadlineReleasesTheHold() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        rig.fakeClaude(Traces(rig).claudeEnv)
        try await rig.open()
        let first = try #require(rig.workspace)
        let other = try await rig.openOtherMac()
        await rig.until("the first Mac knows") { first.remoteAvailability == .takenOver(by: "Other Mac") }
        let release = Box<Bool>()
        defer { release.value = true }
        rig.remote.openImportDeadline = .milliseconds(300)
        rig.remote.importGate = { for _ in 0 ..< 600 where release.value != true { try? await Task.sleep(for: .milliseconds(25)) } }
        await rig.remote.reopenHere()
        #expect(!first.remoteState.holdOutside, "the hold outlived the reopen")
        await rig.until("the re-sync ran") { !first.remoteState.suspended && first.remoteState.resyncParked == nil }
        release.value = true
        await rig.closeOther(other)
        try? FileManager.default.removeItem(at: other.support.url)
        await rig.close()
    }

    /// M2: the session the attach could not show (the store had not loaded while the link was coming back) attaches once the `.online`
    /// re-sync has loaded the store.
    @Test func aSessionTheStoreHadNotShownAttachesWhenTheStoreLoadsAfterTheReconnect() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let ws0 = try #require(rig.workspace)
        let s = await ws0.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle && texts(s) == ["alpha"] }
        await ws0.settle()
        try await writeTranscript(rig, session: s, messages: [("msg_alpha", "alpha")])
        await rig.closeWindow()
        // The window opens; its first `agent.list` fails, so the attach is owed.
        try await rig.reopen(liveTerminal: false, configure: { $0.failNextAgentLists = 1 })
        let first = try #require(rig.workspace)
        // The session is unknown to the window and its store is not loaded (as after a takeover), while the link drops and comes back.
        first.forgetSessionForTest(s.id)
        try rig.killLink()
        await rig.until("backing off") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        first.reloadStoreAfterTakeover()
        rig.clock.advance(by: 60)
        await rig.until("the session is back and running") { first.sessions.first { $0.id == s.id }?.status == .idle }
        await rig.until("its chat") { first.sessions.first { $0.id == s.id }.map { texts($0) == ["alpha"] } ?? false }
        await rig.close()
    }

    /// NB2: the host's while-away log is cleared only once the ledger holds what the import recorded and has been written: with the ledger
    /// write held, the entries stay on the host.
    @Test func theWhileAwayLogIsClearedOnlyAfterTheLedgerIsWritten() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        _ = try claudeEditRig(rig, traces)
        try await rig.open()
        let first = try #require(rig.workspace)
        let other = try await rig.openOtherMac()
        await rig.until("the first Mac knows") { first.remoteAvailability == .takenOver(by: "Other Mac") }
        let bea = await other.workspace.newSession(name: "Bea")
        await rig.until("Bea idle") { bea.status == .idle }
        await other.workspace.settle()
        try rig.killLink()
        try Data().write(to: traces.editGate)
        await rig.until("the edit") { FileManager.default.fileExists(atPath: traces.edited.path) }
        await rig.until("the daemon logged it") { !awayEntries(rig, naming: "edited.txt").isEmpty }

        let release = Box<Bool>(), arrived = Box<Bool>()
        first.ledgerWriteGate = { arrived.value = true; for _ in 0 ..< 600 where release.value != true { try? await Task.sleep(for: .milliseconds(25)) } }
        let reopen = Task { await rig.remote.reopenHere() }
        await rig.until("the ledger write is held, or the log was cleared") { arrived.value == true || awayEntries(rig, naming: "edited.txt").isEmpty }
        #expect(arrived.value == true, "the log was cleared without the ledger having been written")
        #expect(!awayEntries(rig, naming: "edited.txt").isEmpty, "the host forgot the entries while the ledger write was held")
        release.value = true
        await reopen.value
        await rig.until("cleared once written") { awayEntries(rig, naming: "edited.txt").isEmpty }
        #expect(first.ledger.files["edited.txt"]?.edits.map(\.author).last == .session(bea.id))
        await rig.closeOther(other)
        try? FileManager.default.removeItem(at: other.support.url)
        await rig.close()
    }

    // MARK: NB4: every page, cleared once the ledger is written

    /// Every line of the daemon's while-away logs.
    private func awayLines(_ rig: RemoteWindowRig) -> [String] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: rig.ssh.daemonHome.url.appendingPathComponent("projects"), includingPropertiesForKeys: nil)) ?? []
        return dirs.flatMap { read($0.appendingPathComponent("while-away.jsonl")).split(separator: "\n").map(String.init) }
    }

    /// An ACP session whose agent, once the returned gate file exists, writes `writes` (file, text) in order and ends its turn. The window
    /// is open and the prompt has reached the agent.
    @MainActor private func acpWriter(_ rig: RemoteWindowRig, _ traces: Traces, writes: [(String, String)]) async throws -> (Workspace, Session, URL) {
        let gate = traces.dir.file("acp-write-gate")
        rig.agentDefinitions = [acpDefinition(traces)]
        let root = realPath(rig.project.url.path)
        var steps = [#"{"expect":"session/prompt"}"#, #"{"waitFile":"\#(gate.path)"}"#]
        for (i, (file, text)) in writes.enumerated() {
            let content = text.replacingOccurrences(of: "\n", with: "\\n")
            steps.append(#"{"send":{"jsonrpc":"2.0","id":\#(900 + i),"method":"fs/write_text_file","params":{"sessionId":"s1","path":"\#(root)/\#(file)","content":"\#(content)"}}}"#)
            steps.append(#"{"expectResponse":\#(900 + i)}"#)
        }
        steps += [#"{"send":{"jsonrpc":"2.0","id":"$id","result":{"stopReason":"end_turn"}}}"#, #"{"sleep":60000}"#]
        try acpHandshake(steps).write(to: traces.acpScript, atomically: true, encoding: .utf8)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Acp", backend: .acp(agentID: "fake-acp"))
        await rig.until("up") { s.status == .idle }
        await ws.send("go", to: s.id)
        await rig.until("the agent has the prompt") { read(traces.acpLog).contains("session/prompt") }
        await ws.settle()
        return (ws, s, gate)
    }

    /// Drops the link, runs `body` while it is down, and brings it back (connected and online).
    @MainActor private func whileLinkDown(_ rig: RemoteWindowRig, _ ws: Workspace, _ body: () async throws -> Void) async throws {
        try rig.killLink()
        await rig.until("reconnecting") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        try await body()
        rig.connection.retryNow()
        await rig.until("reconnected") { rig.connection.state == .connected && ws.remoteAvailability == .online }
    }

    /// NB4: a reconnect takes in every page of the while-away log before the window is online (each write is the session's, none an outside
    /// edit), and once the `.online` re-sync has written the store the host's log is cleared.
    @Test func aReconnectTakesInEveryPageAndClearsTheLogOnceOnline() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        rig.ssh.set("ALLOY_HOST_TEST_HOOKS", "1")
        rig.ssh.set("ALLOY_HOST_TEST_WHILE_AWAY_PAGE", "1")  // one entry a page
        let traces = Traces(rig)
        let files = ["a.txt", "b.txt", "c.txt"]
        for file in files { try "old\n".write(to: rig.project.file(file), atomically: true, encoding: .utf8) }
        let (ws, s, gate) = try await acpWriter(rig, traces, writes: files.map { ($0, "from \($0)\n") })
        // Open here and tracked by the ledger (an edit of this Mac's), so the `.online` re-sync looks at each file's stamp: a write not
        // imported before it is an outside edit.
        for file in files {
            await ws.open(file)
            _ = try #require(ws.document(file)).buffer.replace(0 ..< 0, with: "mine\n")
            try await ws.save(file)
        }
        await ws.settle()
        let outsideBefore = ws.outsideEditsRecorded
        try await whileLinkDown(rig, ws) {
            try Data().write(to: gate)
            await rig.until("the daemon logged the writes") { awayLines(rig).count == files.count }
        }
        await rig.until("the log is cleared once online") { awayLines(rig).isEmpty }
        await ws.settle()
        for file in files {
            #expect(ws.ledger.files[file]?.edits.map(\.author) == [.user, .session(s.id)], "\(file): \(ws.ledger.files[file]?.edits.map(\.author) ?? [])")
            let snap = ws.document(file)?.buffer.snapshot()
            #expect(snap.map { String(decoding: $0.utf8(in: 0 ..< $0.utf8Count), as: UTF8.self) } == "from \(file)\n", "the open buffer did not follow")
        }
        #expect(ws.outsideEditsRecorded == outsideBefore, "a write past the first page was recorded as an outside edit")
        await rig.close()
    }

    /// NB4: an ACP agent writes one file twice while the link is down; the reconnect imports both, but the clear never reaches the host. A
    /// later window open imports the same log again: nothing is recorded twice and the ledger is not moved back.
    @Test func aWindowOpenAfterAReconnectWhoseClearFailedRecordsNothingTwice() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        let (ws, s, gate) = try await acpWriter(rig, traces, writes: [("twice.txt", "one\n"), ("twice.txt", "two\n")])
        rig.remote.failNextWhileAwayClears = 1
        try await whileLinkDown(rig, ws) {
            try Data().write(to: gate)
            await rig.until("the daemon logged the writes") { awayLines(rig).count == 2 }
        }
        await rig.until("the reconnect's clear was tried") { rig.remote.failNextWhileAwayClears == 0 }
        await ws.settle()
        #expect(ws.ledger.files["twice.txt"]?.edits.map(\.author) == [.session(s.id), .session(s.id)])
        #expect(awayLines(rig).count == 2, "the failed clear left the log on the host")
        await rig.closeWindow()
        try await rig.reopen(liveTerminal: false)
        let again = try #require(rig.workspace)
        await again.settle()
        let edits = again.ledger.files["twice.txt"]?.edits.map(\.author) ?? []
        #expect(edits == [.session(s.id), .session(s.id)], "recorded again: \(edits)")
        #expect(again.ledger.files["twice.txt"]?.text.text == "two\n")
        await rig.until("cleared by the window open") { awayLines(rig).isEmpty }
        await rig.close()
    }

    /// NB2 on the reconnect path: with the ledger write held, the reconnect's import leaves the log on the host; it is cleared once written.
    /// Each clear is probed at the moment it is sent: the ledger on the server must already hold the entry's edit then (a clear that
    /// outran the held write fails it whatever the timing).
    @Test func aReconnectClearsTheLogOnlyAfterTheLedgerIsWritten() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        let (ws, s, gate) = try await acpWriter(rig, traces, writes: [("held.txt", "held\n")])
        let release = Box<Bool>(), arrived = Box<Bool>()
        defer { release.value = true }
        var ledgerHadTheEditAtEachClear: [Bool] = []
        rig.remote.beforeWhileAwayClear = { _ in
            let written = (try? Data(contentsOf: ws.storeDirectory.appendingPathComponent("ledger.json"))).map { String(decoding: $0, as: UTF8.self).contains("held.txt") } ?? false
            ledgerHadTheEditAtEachClear.append(written)
        }
        try await whileLinkDown(rig, ws) {
            try Data().write(to: gate)
            await rig.until("the daemon logged the write") { awayLines(rig).count == 1 }
            ws.ledgerWriteGate = { arrived.value = true; for _ in 0 ..< 600 where release.value != true { try? await Task.sleep(for: .milliseconds(25)) } }
        }
        await rig.until("the ledger write is held, or the log was cleared") { arrived.value == true || awayLines(rig).isEmpty }
        #expect(arrived.value == true, "the log was cleared without the ledger having been written")
        #expect(awayLines(rig).count == 1, "the host forgot the entry while the ledger write was held")
        release.value = true
        await rig.until("cleared once written") { awayLines(rig).isEmpty }
        await ws.settle()
        #expect(!ledgerHadTheEditAtEachClear.isEmpty && ledgerHadTheEditAtEachClear.allSatisfy { $0 },
                "a clear was sent before the ledger on the server held the edit: \(ledgerHadTheEditAtEachClear)")
        #expect(ws.ledger.files["held.txt"]?.edits.map(\.author) == [.session(s.id)])
        await rig.close()
    }

    /// A reconnect lands on a daemon without the cursor while the window stays open (an older Mac's build restarted the daemon): the
    /// window asks at each fetch, so it pages by clearing and never clears entries it did not fetch.
    @Test func aDaemonThatLosesTheCursorWhileTheWindowIsOpenIsPagedByClearing() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        rig.ssh.set("ALLOY_HOST_TEST_HOOKS", "1")
        rig.ssh.set("ALLOY_HOST_TEST_WHILE_AWAY_PAGE", "1")  // one entry a page
        let traces = Traces(rig)
        let files = ["a.txt", "b.txt", "c.txt"]
        let (_, _, gate) = try await acpWriter(rig, traces, writes: files.map { ($0, "from \($0)\n") })
        await rig.closeWindow()
        try Data().write(to: gate)
        await rig.until("the daemon logged the writes") { awayLines(rig).count == files.count }
        // The window is open (its pager made) when the daemon's features change: the first import's gate is that moment.
        try await rig.reopen(liveTerminal: false, importGate: { rig.connection.host?.overrideWhileAwayCursor(false) })
        await rig.until("the log is cleared") { awayLines(rig).isEmpty }
        #expect(rig.remote.whileAwayClears == [1, 1, 1], "a cursor was sent to a daemon without it: \(rig.remote.whileAwayClears)")
        await rig.close()
    }

    /// A daemon without "whileAwayCursor" (it still honours `after` here, which would hide a client that sent it: the clears give it
    /// away): the window pages by clearing, one page per pass, and imports every entry.
    @Test func aDaemonWithoutTheCursorIsPagedByClearing() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        rig.ssh.set("ALLOY_HOST_TEST_HOOKS", "1")
        rig.ssh.set("ALLOY_HOST_TEST_FEATURES", "pty,agents")
        rig.ssh.set("ALLOY_HOST_TEST_WHILE_AWAY_PAGE", "1")
        let traces = Traces(rig)
        let files = ["a.txt", "b.txt", "c.txt"]
        let (_, s, gate) = try await acpWriter(rig, traces, writes: files.map { ($0, "from \($0)\n") })
        await rig.closeWindow()
        try Data().write(to: gate)
        await rig.until("the daemon logged the writes") { awayLines(rig).count == files.count }
        try await rig.reopen(liveTerminal: false)
        #expect(rig.connection.host?.supportsWhileAwayCursor == false)
        await rig.until("the log is cleared") { awayLines(rig).isEmpty }
        let ws = try #require(rig.workspace)
        await ws.settle()
        #expect(rig.remote.whileAwayClears == [1, 1, 1], "\(rig.remote.whileAwayClears)")
        for file in files { #expect(ws.ledger.files[file]?.edits.map(\.author) == [.session(s.id)], "\(file)") }
        await rig.close()
    }

    /// NB2 on the window-open path: the same, for the import that runs when the window opens.
    @Test func aWindowOpenClearsTheLogOnlyAfterTheLedgerIsWritten() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        let (_, s, gate) = try await acpWriter(rig, traces, writes: [("opened.txt", "opened\n")])
        await rig.closeWindow()
        try Data().write(to: gate)
        await rig.until("the daemon logged the write") { awayLines(rig).count == 1 }
        let release = Box<Bool>(), arrived = Box<Bool>()
        defer { release.value = true }
        let reopen = Task { @MainActor in
            try await rig.reopen(make: { host in
                let made = rig.makeAgentWorkspace(host, support: rig.support.url)
                made.ledgerWriteGate = { arrived.value = true; for _ in 0 ..< 600 where release.value != true { try? await Task.sleep(for: .milliseconds(25)) } }
                return made
            }, liveTerminal: false)
        }
        await rig.until("the ledger write is held, or the log was cleared") { arrived.value == true || awayLines(rig).isEmpty }
        #expect(arrived.value == true, "the log was cleared without the ledger having been written")
        #expect(awayLines(rig).count == 1, "the host forgot the entry while the ledger write was held")
        release.value = true
        try await reopen.value
        await rig.until("cleared once written") { awayLines(rig).isEmpty }
        let ws = try #require(rig.workspace)
        await ws.settle()
        #expect(ws.ledger.files["opened.txt"]?.edits.map(\.author) == [.session(s.id)])
        await rig.close()
    }

    // MARK: NB6: the log is cleared only after a write that happened; NB5: no attach during the held reopen import

    /// Runs the owed-clear scenario: an ACP agent writes `file` while the link is down, and `hold` (run with the link down, before the
    /// reconnect) makes the ledger unwritable in some way. The reconnect's passes must not clear the log; once `unhold` has run, the owed
    /// pass tries again (A3: when a ledger batch ends or a ledger write succeeds, `retrigger` being what makes the write succeed; no
    /// reconnect), writes the ledger and clears it, and the write is the session's, once.
    @MainActor private func owedClear(_ rig: RemoteWindowRig, _ traces: Traces, file: String,
                                      hold: @MainActor (Workspace) async -> Void, unhold: @MainActor (Workspace) async -> Void,
                                      retrigger: @MainActor (Workspace) async throws -> Void = { _ in }) async throws {
        let (ws, s, gate) = try await acpWriter(rig, traces, writes: [(file, "written\n")])
        // A ledger write that succeeded before: a pass must not take that one for its own.
        try "x\n".write(to: rig.project.file("earlier.txt"), atomically: true, encoding: .utf8)
        await ws.open("earlier.txt")
        _ = try #require(ws.document("earlier.txt")).buffer.replace(0 ..< 0, with: "mine\n")
        try await ws.save("earlier.txt")
        await ws.settle()
        #expect(ws.ledger.files["earlier.txt"] != nil)
        let answers = ws.persistBeforeClearAnswers.count
        try await whileLinkDown(rig, ws) {
            try Data().write(to: gate)
            await rig.until("the daemon logged the write") { awayLines(rig).count == 1 }
            await hold(ws)
        }
        // Two passes: the reconnect's (read-only, before `.online`) and the owed one after the re-sync.
        await rig.until("the owed pass asked for the ledger write") { ws.persistBeforeClearAnswers.count >= answers + 2 }
        #expect(ws.persistBeforeClearAnswers.dropFirst(answers) == [false, false], "\(ws.persistBeforeClearAnswers.dropFirst(answers))")
        #expect(awayLines(rig).count == 1, "the host forgot the entry though its ledger was not written")
        await unhold(ws)
        try await retrigger(ws)
        await rig.until("cleared by the next pass that wrote the ledger") { awayLines(rig).isEmpty }
        await ws.settle()
        #expect(ws.persistBeforeClearAnswers.last == true)
        #expect(ws.ledger.files[file]?.edits.map(\.author) == [.session(s.id)])
    }

    /// NB6 (a): a ledger batch open across the owed pass (a project-wide replace awaiting the disk) defers the write; `settle` does not wait
    /// for it, so the pass must not take the deferral for a write.
    @Test func anOpenLedgerBatchKeepsTheLogUntilALaterPassWritesTheLedger() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let release = Box<Bool>(), inBatch = Box<Bool>()
        defer { release.value = true }
        var batch: Task<Void, Never>?
        try await owedClear(rig, Traces(rig), file: "batched.txt", hold: { ws in
            batch = Task { @MainActor in
                await ws.withLedgerBatch { inBatch.value = true; for _ in 0 ..< 600 where release.value != true { try? await Task.sleep(for: .milliseconds(25)) } }
            }
            await rig.until("the batch is open") { inBatch.value == true }
        }, unhold: { _ in
            release.value = true
            await batch?.value
        })
        await rig.close()
    }

    /// NB6 (b): a ledger write that fails for a reason other than the link (a full disk) is not a write.
    @Test func aFailedLedgerWriteKeepsTheLogUntilALaterPassWritesTheLedger() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        try await owedClear(rig, Traces(rig), file: "failed.txt", hold: { $0.failLedgerWrites = true }, unhold: { $0.failLedgerWrites = false },
                            retrigger: { ws in
                                // The next ledger write that succeeds (an edit of this Mac's) is the moment the log can go.
                                _ = try #require(ws.document("earlier.txt")).buffer.replace(0 ..< 0, with: "again\n")
                                try await ws.save("earlier.txt")
                            })
        await rig.close()
    }

    /// A8: a ledger file the store could not read (left as it is, blocked from every write) means the while-away log is never cleared: the
    /// window says so once, naming the file and what it does to the log, and the owed passes stop re-fetching the log; once the file is
    /// dealt with, the next pass clears.
    @Test func aLedgerFileThatCouldNotBeReadKeepsTheLogAndSaysSo() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let (ws, s, gate) = try await acpWriter(rig, Traces(rig), writes: [("blocked.txt", "blocked\n")])
        ws.blockedStoreFiles.insert(ws.ledgerURL)  // as a ledger.json that could not be read
        let notices = { ws.errors.filter { $0.contains("ledger.json") && $0.contains("while-away") } }
        try await whileLinkDown(rig, ws) {
            try Data().write(to: gate)
            await rig.until("the daemon logged the write") { awayLines(rig).count == 1 }
        }
        await rig.until("the reconnect's pass asked for the ledger write") { !ws.persistBeforeClearAnswers.isEmpty }
        await ws.settle()
        #expect(notices().count == 1, "the window should name the problem once: \(ws.errors)")
        #expect(awayLines(rig).count == 1, "the host's log was cleared though the ledger cannot be written")
        // Another reconnect: its pass takes the log again but says nothing more; no owed pass follows either (it could never write).
        try await whileLinkDown(rig, ws) {}
        await rig.until("the second reconnect's pass asked") { ws.persistBeforeClearAnswers.count >= 2 }
        await ws.settle()
        #expect(notices().count == 1, "said again: \(notices())")
        #expect(ws.persistBeforeClearAnswers == [false, false], "an owed pass fetched the log for nothing: \(ws.persistBeforeClearAnswers)")
        #expect(awayLines(rig).count == 1)
        // The file is dealt with (moved aside): the next pass writes the ledger and clears.
        ws.blockedStoreFiles.remove(ws.ledgerURL)
        try await whileLinkDown(rig, ws) {}
        await rig.until("cleared") { awayLines(rig).isEmpty }
        await ws.settle()
        #expect(ws.ledger.files["blocked.txt"]?.edits.map(\.author) == [.session(s.id)])
        await rig.close()
    }

    /// NB5: "Reopen here" loads the store in its held re-sync; the store-load hook must not attach the sessions then (an attach owed since
    /// the window opened), while the while-away import is held: the order is import, watches, attach.
    @Test func theStoreLoadOfAHeldReopenAttachesNothingBeforeTheImport() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        rig.fakeClaude(Traces(rig).claudeEnv)
        rig.remote.failNextAgentLists = 1  // the attach at open fails, so one is owed
        try await rig.open()
        let first = try #require(rig.workspace)
        await rig.until("the attach at open was tried") { rig.remote.attachRuns == 1 }
        let other = try await rig.openOtherMac()
        await rig.until("the first Mac knows") { first.remoteAvailability == .takenOver(by: "Other Mac") }
        let release = Box<Bool>()
        defer { release.value = true }
        rig.remote.importGate = { for _ in 0 ..< 600 where release.value != true { try? await Task.sleep(for: .milliseconds(25)) } }
        let reopen = Task { await rig.remote.reopenHere() }
        await rig.until("the re-sync loaded the store and is held") { first.remoteState.resyncParked != nil && first.remoteStoreLoaded }
        await first.settle()
        #expect(rig.remote.attachRuns == 1, "the sessions were attached while the while-away import was held")
        release.value = true
        await reopen.value
        #expect(rig.remote.attachRuns == 2, "the reopen attaches once, after its import")
        await rig.closeOther(other)
        try? FileManager.default.removeItem(at: other.support.url)
        await rig.close()
    }

    // MARK: Claude edits made while away

    /// The server-side files of a fake Claude session that edits `edited.txt` (existing, "before") when `traces.editGate` appears.
    private func claudeEditRig(_ rig: RemoteWindowRig, _ traces: Traces) throws -> URL {
        let target = rig.project.url.appendingPathComponent("edited.txt")
        try "before\n".write(to: target, atomically: true, encoding: .utf8)
        var env = traces.claudeEnv
        env["FAKE_CLAUDE_EDIT"] = realPath(target.path)
        env["FAKE_CLAUDE_EDIT_GATE"] = traces.editGate.path
        env["FAKE_CLAUDE_EDITED"] = traces.edited.path
        env["FAKE_CLAUDE_EDIT_ORIGINAL"] = "before\\n"
        rig.fakeClaude(env)
        return target
    }

    /// The while-away entries the daemon logged that name `file`.
    private func awayEntries(_ rig: RemoteWindowRig, naming file: String) -> [String] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: rig.ssh.daemonHome.url.appendingPathComponent("projects"), includingPropertiesForKeys: nil)) ?? []
        return dirs.flatMap { read($0.appendingPathComponent("while-away.jsonl")).split(separator: "\n").map(String.init) }.filter { $0.contains(file) }
    }

    /// Runs the away scenario: a Claude session goes idle, the window closes, the session edits `edited.txt` (hooks and all) with nobody
    /// attached, and the window opens again. Returns the reopened workspace and the session.
    @MainActor private func editWhileAway(_ rig: RemoteWindowRig, _ traces: Traces) async throws -> (Workspace, Session) {
        try await rig.open()
        var ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle }
        await ws.settle()
        await rig.closeWindow()
        try Data().write(to: traces.editGate)
        await rig.until("the edit") { FileManager.default.fileExists(atPath: traces.edited.path) }
        await rig.until("the daemon logged it") { !awayEntries(rig, naming: "edited.txt").isEmpty }
        try await rig.reopen(liveTerminal: false)
        ws = try #require(rig.workspace)
        let again = try #require(ws.sessions.first { $0.id == s.id })
        await rig.until("running again") { again.status == .idle }
        await ws.settle()
        return (ws, again)
    }

    /// Runs the link-down scenario: a Claude session goes idle, the link drops, the session edits `edited.txt` (hooks and all) with the
    /// Mac gone, and the link comes back. Returns the workspace and the session after the reconnect (its import and its stream replay done).
    @MainActor private func editWhileLinkDown(_ rig: RemoteWindowRig, _ traces: Traces) async throws -> (Workspace, Session) {
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle }
        await ws.settle()
        try rig.killLink()
        await rig.until("reconnecting") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        try Data().write(to: traces.editGate)
        await rig.until("the edit") { FileManager.default.fileExists(atPath: traces.edited.path) }
        await rig.until("the daemon logged it") { !awayEntries(rig, naming: "edited.txt").isEmpty }
        rig.connection.retryNow()
        await rig.until("reconnected") { rig.connection.state == .connected && ws.remoteAvailability == .online }
        await ws.settle()
        return (ws, s)
    }

    /// (a) A Claude edit made on the server while the link was down is recorded, once the Mac is back, as that session's edit.
    @Test func aClaudeEditMadeWhileTheLinkWasDownIsTheSessionsNotOutside() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        let target = try claudeEditRig(rig, traces)
        let (ws, s) = try await editWhileLinkDown(rig, traces)
        #expect(read(target) == "edited by claude\n")
        let edits = ws.ledger.files["edited.txt"]?.edits ?? []
        #expect(edits.map(\.author) == [.session(s.id)], "the edit was not the session's: \(edits.map(\.author))")
        #expect(ws.ledger.files["edited.txt"]?.text.text == "edited by claude\n")
        await rig.close()
    }

    /// The same when the window was closed (the app quit) and opened again: the stream attaches live, so only the while-away entry
    /// can say whose edit it was.
    @Test func aClaudeEditMadeWhileTheWindowWasClosedIsTheSessionsNotOutside() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        let target = try claudeEditRig(rig, traces)
        let (ws, s) = try await editWhileAway(rig, traces)
        #expect(read(target) == "edited by claude\n")
        let edits = ws.ledger.files["edited.txt"]?.edits ?? []
        #expect(edits.map(\.author) == [.session(s.id)], "the edit was not the session's: \(edits.map(\.author))")
        await rig.close()
    }

    /// (b) The same edit also arrives as the replayed tool result (the ring replays what the Mac missed): it is in the ledger once, and
    /// the chat's tool block points at that edit.
    @Test func aClaudeEditWhileAwayAndItsReplayedResultAreRecordedOnce() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        _ = try claudeEditRig(rig, traces)
        let (ws, s) = try await editWhileLinkDown(rig, traces)
        func block() -> ToolBlock? { for case .tool(let t) in s.transcript.blocks where t.toolUseID == "toolu_edit" { return t }; return nil }
        await rig.until("the replayed result reached the chat") { block() != nil }
        await ws.settle()
        let edits = ws.ledger.files["edited.txt"]?.edits ?? []
        #expect(edits.count == 1 && edits.first?.author == .session(s.id), "recorded \(edits.count) times: \(edits.map(\.author))")
        #expect(block()?.editIDs == edits.map(\.id), "the tool block does not point at the one edit")
        await rig.close()
    }

    /// (c) An edit made while a Mac is attached is not a while-away entry (the live tool result is its record).
    @Test func aClaudeEditMadeWhileAttachedMakesNoWhileAwayEntry() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        let target = try claudeEditRig(rig, traces)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle }
        try Data().write(to: traces.editGate)
        await rig.until("the edit") { FileManager.default.fileExists(atPath: traces.edited.path) }
        await rig.until("the live result") { ws.ledger.files["edited.txt"]?.edits.isEmpty == false }
        await ws.settle()
        #expect(read(target) == "edited by claude\n")
        #expect(ws.ledger.files["edited.txt"]?.edits.map(\.author) == [.session(s.id)])
        // The hooks have all answered by now (the fake waits for each); nothing was logged.
        #expect(awayEntries(rig, naming: "edited.txt").isEmpty, "an attached edit was logged as a while-away entry")
        await rig.close()
    }

    // MARK: End to end (Plan 3)

    private func screenText(_ store: TerminalPanelStore, _ pane: UUID) async -> String {
        guard let session = store.manager?.session(for: pane) else { return "" }
        return await session.withEmulator { e in (e.firstRow..<(e.firstRow + 60)).compactMap { e.rowText($0) }.joined(separator: "\n") }
    }

    private func screenUntil(_ rig: RemoteWindowRig, _ store: TerminalPanelStore, _ pane: UUID, _ what: String,
                             _ condition: (String) -> Bool) async -> String {
        var text = ""
        for _ in 0..<600 {
            text = await screenText(store, pane)
            if condition(text) { return text }
            rig.tick(1)
            try? await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("timed out waiting for \(what); screen: \(text)")
        return text
    }

    private func numberAfter(_ marker: String, in text: String) -> Int32? {
        guard let range = text.range(of: marker, options: .backwards) else { return nil }
        return Int32(text[range.upperBound...].prefix { $0.isNumber })
    }

    /// One remote window with a terminal and an ACP session: the agent writes a file and then waits on a prompt; the link is killed
    /// meanwhile; after the reconnect the prompt is answered and the agent finishes; quit and reopen find the session and the same
    /// shell; Stop Server Sessions ends everything and the daemon reaches idle.
    @Test func terminalAndAgentSurviveLinkLossQuitAndStop() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.agentDefinitions = [acpDefinition(traces)]
        let realRoot = realPath(rig.project.url.path)
        let first = realRoot + "/before.txt", second = realRoot + "/after.txt"
        try acpHandshake([
            #"{"expect":"session/prompt"}"#,
            #"{"send":{"jsonrpc":"2.0","id":77,"method":"fs/write_text_file","params":{"sessionId":"s1","path":"\#(first)","content":"first\n"}}}"#,
            #"{"expectResponse":77}"#,
            #"{"send":{"jsonrpc":"2.0","id":5,"method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1","title":"Write after.txt","kind":"edit","status":"pending"},"options":[{"optionId":"yes","name":"Yes","kind":"allow_once"},{"optionId":"no","name":"No","kind":"reject_once"}]}}}"#,
            #"{"expectResponse":5}"#,
            #"{"send":{"jsonrpc":"2.0","id":78,"method":"fs/write_text_file","params":{"sessionId":"s1","path":"\#(second)","content":"second\n"}}}"#,
            #"{"expectResponse":78}"#,
            #"{"send":{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","messageId":"a","content":{"type":"text","text":"All done"}}}}}"#,
            #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"stopReason":"end_turn"}}}"#,
            #"{"sleep":120000}"#,
        ]).write(to: traces.acpScript, atomically: true, encoding: .utf8)
        try await rig.open(liveTerminal: true)
        var ws = try #require(rig.workspace)

        // A terminal on the server.
        ws.setMode(.code); rig.tick()
        if !ws.terminalLayout.visible { ws.toggleTerminal() }
        rig.tick()
        var store = try #require(ws.terminalHooksOwner as? TerminalPanelStore)
        var pane = try #require(ws.terminalLayout.active?.focusedPane)
        var manager = try #require(store.manager)
        await rig.until("shell session") { manager.session(for: pane) != nil }
        manager.write(pane, Array("echo SHELL=$$= BEFORE-$((20+1))\n".utf8))
        var text = await screenUntil(rig, store, pane, "shell pid") { self.numberAfter("SHELL=", in: $0) != nil && $0.contains("BEFORE-21") }
        let shell = try #require(numberAfter("SHELL=", in: text))
        // Only the process this test saw: by the end the pid may belong to another (the start time must still match).
        let shellStart = ChildProcessWatch.info(shell)?.start
        defer { if let shellStart, ChildProcessWatch.info(shell)?.start == shellStart { kill(shell, SIGKILL) } }

        // The agent writes, then waits on a prompt.
        let s = await ws.newSession(name: "Acp", backend: .acp(agentID: "fake-acp"))
        await rig.until("the agent is up") { s.status == .idle }
        await ws.send("do it", to: s.id)
        await rig.until("first write and the prompt") { read(URL(fileURLWithPath: first)) == "first\n" && permissions(s).count == 1 }
        let requestID = try #require(permissions(s).first)

        // The link dies while the prompt is open; the shell keeps printing.
        // The shell prints only once a marker file exists, which is written after the window is seen offline: so the output really
        // is produced while this Mac is detached. The link is cut once the shell has the typed line (its echo is on the screen).
        manager.write(pane, Array("until [ -e g1 ];do sleep .05;done;echo DURING-$((30+3))\n".utf8))
        _ = await screenUntil(rig, store, pane, "the typed line") { $0.filter { !$0.isWhitespace }.contains("echoDURING-$((30+3))") }
        try rig.killLink()
        let reason = Workspace.reconnectingReason(to: rig.alias)
        await rig.until("offline") { ws.remoteAvailability == .offline(reason: reason) && rig.clock.sleeping > 0 }
        FileManager.default.createFile(atPath: rig.project.url.appendingPathComponent("g1").path, contents: Data())
        rig.connection.retryNow()
        await rig.until("online") { ws.remoteAvailability == .online }

        // Back: the prompt is still there, once; answering reaches the agent, which writes the second file.
        await rig.until("prompt kept") { permissions(s) == [requestID] }
        await ws.answerPermission(session: s.id, requestID: requestID, allow: true)
        await rig.until("the second write") { read(URL(fileURLWithPath: second)) == "second\n" }
        await rig.until("turn ended") { texts(s).contains { $0.contains("All done") } && s.status == .idle }
        await rig.until("the ledger holds both writes") {
            ws.ledger.files["before.txt"]?.edits.count == 1 && ws.ledger.files["after.txt"]?.edits.count == 1
        }
        #expect(ws.ledger.files["before.txt"]?.edits.map(\.author) == [.session(s.id)])
        #expect(ws.ledger.files["after.txt"]?.edits.map(\.author) == [.session(s.id)])
        // The terminal's scrollback holds what was printed while away, once, and takes input again.
        text = await screenUntil(rig, store, pane, "output after the drop") { $0.contains("DURING-33") }
        #expect(text.components(separatedBy: "DURING-33").count == 2)
        #expect(text.components(separatedBy: "BEFORE-21").count == 2)

        // Quit and reopen: the session and the same shell are there.
        await ws.settle()
        await rig.closeWindow()
        #expect(kill(shell, 0) == 0, "the shell survived the quit")
        try await rig.reopen(liveTerminal: true)
        ws = try #require(rig.workspace)
        let again = try #require(ws.sessions.first { $0.id == s.id })
        #expect(again.status != .dormant)
        ws.setMode(.code); rig.tick()
        if !ws.terminalLayout.visible { ws.toggleTerminal() }
        rig.tick()
        store = try #require(ws.terminalHooksOwner as? TerminalPanelStore)
        pane = try #require(ws.terminalLayout.active?.focusedPane)
        manager = try #require(store.manager)
        await rig.until("shell session again") { manager.session(for: pane) != nil }
        manager.write(pane, Array("echo AGAIN=$$=\n".utf8))
        text = await screenUntil(rig, store, pane, "same shell") { $0.contains("AGAIN=\(shell)=") }
        #expect(text.contains("DURING-33"), "the scrollback came back")

        // Stop Server Sessions: the shell and the agent end, and the daemon goes idle.
        await rig.remote.stopSessions()
        let host = try #require(rig.connection.host)
        for _ in 0..<200 where kill(shell, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(kill(shell, 0) != 0, "the shell ended")
        #expect(try await host.sessionCount() == 0)
        // Idle means no work and no client: the window lets go, as closing it does.
        await rig.closeWindow()
        let home = rig.ssh.daemonHome.url
        func idle() -> Bool {
            let dirs = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
            return dirs.contains { FileManager.default.fileExists(atPath: home.appendingPathComponent("\($0)/idle").path) }
        }
        for _ in 0..<200 where !idle() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(idle(), "the daemon marked itself idle")
        await rig.close()
    }

    // MARK: Shutdown, stop, history (fix round 1)

    /// R22: quitting while a launch is between the host's start and its own bookkeeping only detaches; the agent runs on.
    @Test func quitDuringLaunchDetaches() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        let held = HeldBox()
        try await rig.open(make: { host in
            let root = rig.root, claude = rig.claude
            let make = RemoteSessionTransport.claudeFactory(host: host, root: root)
            return Workspace(projectRoot: root, appSupport: rig.support.url, settings: AlloySettings(), host: host,
                             locate: { _ in claude ?? URL(fileURLWithPath: "/nonexistent") },
                             makeTransport: { c in
                                 guard let inner = make(c) as? RemoteSessionTransport else {
                                     preconditionFailure("claudeFactory builds a RemoteSessionTransport")
                                 }
                                 let t = HeldLaunch(inner)
                                 held.value = t
                                 return t
                             }, loginPATH: { nil })
        })
        let ws = try #require(rig.workspace)
        let launching = Task { _ = await ws.newSession(name: "Ada") }
        await rig.until("the host started the agent") { held.value?.started == true }
        let pid = try await awaitPID(traces)
        let quit = Task { await ws.stopAll() }
        await rig.until("shutting down") { ws.isShuttingDown }
        held.value?.release()
        await launching.value
        await quit.value
        try await Task.sleep(for: .milliseconds(500))
        #expect(kill(pid, 0) == 0, "the agent still runs on the server")
        await rig.remote.close()
    }

    /// The message the agent completes while the while-away import is still running is in neither the chat read at restore nor the
    /// live stream attached afterwards: the transcript is read again once attached, and the message shows once.
    @Test func completedMessageWhileTheImportRunsShowsOnce() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        var env = traces.claudeEnv
        env["FAKE_CLAUDE_SAY_GATE"] = traces.sayGate.path
        env["FAKE_CLAUDE_SAID"] = traces.said.path
        rig.fakeClaude(env)
        try await rig.open()
        let ws = try #require(rig.workspace)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle && texts(s) == ["alpha"] }
        await ws.settle()
        try await writeTranscript(rig, session: s, messages: [("msg_alpha", "alpha")])
        await rig.closeWindow()
        try await rig.reopen(liveTerminal: false, importGate: { [rig] in
            // The restore has selected the session and read its chat (alpha). Now the agent says "beta" and the CLI records it,
            // while this import is still going on.
            let window = rig.remote
            for _ in 0 ..< 200 {
                if let session = window.workspace?.sessions.first, texts(session) == ["alpha"] { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            try? Data().write(to: traces.sayGate)
            for _ in 0 ..< 200 where !FileManager.default.fileExists(atPath: traces.said.path) { try? await Task.sleep(for: .milliseconds(25)) }
            try? await writeTranscript(rig, session: s, messages: [("msg_alpha", "alpha"), ("msg_beta", "beta")])
        })
        let again = try #require(rig.workspace.sessions.first { $0.id == s.id })
        await rig.until("both messages") { texts(again) == ["alpha", "beta"] }
        try await Task.sleep(for: .milliseconds(300))
        #expect(texts(again) == ["alpha", "beta"], "beta once, alpha once")
        await rig.close()
    }

    /// R21: the server user's home is where `claude` keeps its transcripts, and what the host's `home` says; not the daemon's folder.
    @Test func transcriptsAndHomeAreTheUsersNotTheDaemons() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let host = try #require(rig.connection.host)
        let home = host.processes.home.path
        #expect(home == rig.ssh.fakeHome.url.path, "home is the user's HOME")
        #expect(!home.contains(".alloy/host") && !home.hasPrefix(rig.ssh.daemonHome.url.path))
        let url = TranscriptFile.url(cliSessionID: "abc", realProjectPath: "/srv/p", home: host.processes.home)
        #expect(url.path.hasPrefix(rig.ssh.fakeHome.url.path + "/.claude/projects/"))
        await rig.close()
    }

    /// M1: a chat shown for reading installs no filter on the stream: only an attach (or a gap reload) does.
    @Test func aPlainHistoryViewInstallsNoStreamFilter() async throws {
        let rig = try RemoteWindowRig(agents: true)
        defer { rig.ssh.shutdown() }
        let traces = Traces(rig)
        rig.fakeClaude(traces.claudeEnv)
        try await rig.open()
        let ws = try #require(rig.workspace)
        // The window's own first session (made at open, dormant) is not part of this story.
        await ws.closeSession(try #require(ws.sessions.first).id)
        let s = await ws.newSession(name: "Ada")
        await rig.until("first turn") { s.status == .idle && texts(s) == ["alpha"] }
        await ws.settle()
        try await writeTranscript(rig, session: s, messages: [("msg_alpha", "alpha")])
        // The agent ends (the user stops it); the window closes and opens again: the session is dormant, its chat is only viewed.
        await ws.stop(s.id)
        await rig.closeWindow()
        try await rig.reopen(liveTerminal: false)
        let again = try #require(rig.workspace.sessions.first { $0.id == s.id })
        #expect(again.status == .dormant)
        await rig.until("the chat is shown") { texts(again) == ["alpha"] }
        #expect(rig.workspace.remoteReplayFilters[s.id] == nil)
        await rig.close()
    }
}
