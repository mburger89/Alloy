import AlloyACP
import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing

/// Agent sessions in the daemon: a real daemon process (`DaemonHandle`, an isolated `ALLOY_HOST_HOME`), a fake `claude`
/// (`Support/fake-claude`) and the scripted ACP agent (`AlloyFakeACP`). Nothing here touches the real `~/.alloy`, `~/.claude`
/// or `~/Library/LaunchAgents`: the daemon's home, the launch files, the project and the fake agents' scratch are temp folders.

private let fakeACPPath: String = {
    let beside = TestProducts.directory
        .map { $0.appendingPathComponent("AlloyFakeACP").path }
    if let beside, FileManager.default.isExecutableFile(atPath: beside) { return beside }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/AlloyFakeACP").path
}()

private let noTools = AlloyToolsRequest(mcp: false, hooks: false)

/// The frames of one stream channel, decoded.
private final class Frames: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [StreamItem] = []
    private var task: Task<Void, Never>?
    let result: HostRPC.StreamAttachResult

    init(_ channel: MuxChannel, result: HostRPC.StreamAttachResult) {
        self.result = result
        task = Task { [weak self] in
            for await data in channel.binary {
                if let item = StreamFrame.decode(data) { self?.lock.withLock { self?.all.append(item) } }
            }
        }
    }

    deinit { task?.cancel() }

    var items: [StreamItem] { lock.withLock { all } }
    /// The events, each put together from its items (a long one arrives as continued chunks and a last data item).
    var events: [ProcessEvent] {
        var assembler = StreamItemAssembler()
        return items.compactMap { assembler.push($0) }.compactMap { try? WireCoding.decodeEvent($0) }
    }
    var end: StreamItem.End? {
        items.first { $0.kind == StreamItem.endKind }.flatMap { try? JSONDecoder().decode(StreamItem.End.self, from: $0.payload) }
    }
    /// The streamed text deltas, in order.
    var texts: [String] {
        events.compactMap { if case .message(.delta(.text(_, let t))) = $0 { t } else { nil } }
    }
    /// What the events were, in a short form.
    var shape: [String] {
        events.map { event in
            switch event {
            case .message(.systemInit): "init"
            case .message(.delta(.text(_, let t))): "text:\(t.prefix(20))"
            case .message(.result): "result"
            case .message(.toolResult): "toolresult"
            case .message(.controlRequest(let r)): "ask:\(r.requestID)"
            case .message(.controlCancel(let id)): "cancel:\(id)"
            case .message: "other"
            case .exited(let status, _): "exited:\(status)"
            }
        }
    }
    func close() { task?.cancel() }
}

private struct World {
    let daemon: DaemonHandle
    let client: TestClient
    let project: TempDir
    let scratch: TempDir
    let claude: URL
    /// The project's real root as the daemon names it (what its store key is made from).
    let realRoot: String
    private let clientClosed = Locked<Bool>(false)

    /// `env` makes the daemon's environment (the fake claude is steered by it) from the scratch folder.
    static func make(_ env: (TempDir) -> [String: String] = { _ in [:] }) async throws -> World {
        let scratch = TempDir("agent-scratch", resolveSymlinks: true)
        let claude = scratch.file("claude")
        let source = try #require(Bundle.module.url(forResource: "fake-claude", withExtension: nil, subdirectory: "Support"))
        try FileManager.default.copyItem(at: source, to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        // A login shell (the ACP agents' PATH comes from it) skips the user's own rc files.
        var environment = env(scratch)
        environment["ZDOTDIR"] = scratch.url.path
        let daemon = try DaemonHandle(extraEnv: environment)
        do {
            let client = try await daemon.connect()
            let project = TempDir("agent-project", resolveSymlinks: true)
            let attached = try await client.attach(project.url.path)
            return World(daemon: daemon, client: client, project: project, scratch: scratch, claude: claude, realRoot: try #require(attached.root))
        } catch { daemon.shutdown(); throw error }
    }

    /// Ends the main client's connection (the Mac goes away). `shutdown` does not close it a second time.
    func closeClient() async {
        guard !clientClosed.withLock({ let was = $0; $0 = true; return was }) else { return }
        await client.close()
    }

    func shutdown() async {
        if !clientClosed.withLock({ $0 }) {
            let _: HostRPC.StopSessionsResult? = try? await client.call(.hostStopSessions, HostRPC.Empty())
        }
        await closeClient()
        daemon.shutdown()
    }

    /// Detaches `client` from the stream (the daemon closes its channel and stops sending).
    func detach(_ started: HostRPC.AgentStartResult, using client: TestClient? = nil) async {
        let _: HostRPC.Empty? = try? await (client ?? self.client).call(.streamClose, HostRPC.StreamCloseParams(streamID: started.streamID))
    }

    var home: URL { daemon.home }
    func launchDirectory(_ id: UUID) -> URL { home.appendingPathComponent("Alloy/session-launch/\(id.uuidString.lowercased())") }

    func claudeBackend(_ id: UUID, tools: AlloyToolsRequest = noTools) -> HostRPC.AgentLaunch {
        .claude(LaunchConfiguration(executable: claude, projectDirectory: project.url, sessionID: id, resume: false), tools: tools)
    }

    func start(_ backend: HostRPC.AgentLaunch, id: UUID, using client: TestClient? = nil) async throws -> HostRPC.AgentStartResult {
        try await (client ?? self.client).call(.agentStart, HostRPC.AgentStartParams(root: project.url.path, sessionID: id, backend: backend))
    }

    func attachStream(_ started: HostRPC.AgentStartResult, after: UInt64?, using client: TestClient? = nil) async throws -> Frames {
        let c = client ?? self.client
        let result: HostRPC.StreamAttachResult = try await c.call(
            .streamAttach, HostRPC.StreamAttachParams(streamID: started.streamID, epoch: started.epoch, after: after))
        return Frames(await c.mux.open(result.channel), result: result)
    }

    func agentAttach(_ id: UUID, using client: TestClient? = nil) async throws -> HostRPC.AgentAttachResult {
        try await (client ?? self.client).call(.agentAttach, HostRPC.AgentSessionParams(sessionID: id))
    }

    func send(_ id: UUID, _ message: OutboundMessage) async throws {
        let _: HostRPC.Empty = try await client.call(.agentSend, HostRPC.AgentSendParams(sessionID: id, message: message))
    }

    func pendingIDs(_ id: UUID) async throws -> [String] {
        try await agentAttach(id).pending.compactMap { data -> String? in
            if case .message(.controlRequest(let r))? = try? WireCoding.decodeEvent(data) { r.requestID } else { nil }
        }
    }
}

private func mode(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1) & 0o7777
}

/// The files under `url`, relative, for failure messages.
private func tree(_ url: URL) -> String {
    let items = FileManager.default.enumerator(atPath: url.path)?.compactMap { $0 as? String } ?? []
    return items.filter { !$0.hasSuffix(".sock") }.sorted().joined(separator: ", ")
}

private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

@Suite(.serialized) struct HostAgentTests {
    // MARK: Claude

    @Test func claudeSessionStreamsFixtureEvents() async throws {
        let world = try await World.make { _ in ["FAKE_CLAUDE_EXIT": "1"] }
        do {
            let id = UUID()
            let started = try await world.start(world.claudeBackend(id), id: id)
            let frames = try await world.attachStream(started, after: 0)
            #expect(await eventually(15) { frames.end != nil })
            #expect(frames.shape == ["init", "text:hello", "result", "exited:0"])
            #expect(frames.end?.status == 0)
            let attached = try await world.agentAttach(id)
            #expect(attached.status == "exited" && attached.pending.isEmpty)
            #expect(attached.streamID == started.streamID && attached.epoch == started.epoch)
            frames.close()
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    /// Line 80: starting a session again replaces its ended one, but the ended one's stream is not dropped: a client that never read its
    /// end item still gets the real exit status.
    @Test func restartingAnEndedSessionKeepsItsOldEndItem() async throws {
        let world = try await World.make { _ in ["FAKE_CLAUDE_EXIT": "1"] }
        do {
            let id = UUID()
            let first = try await world.start(world.claudeBackend(id), id: id)
            #expect(await eventually(15) { ((try? await world.agentAttach(id))?.status) == "exited" })
            let second = try await world.start(world.claudeBackend(id), id: id)
            #expect(second.streamID != first.streamID)
            let old = try await world.attachStream(first, after: 0)
            #expect(await eventually(15) { old.end != nil }, "the old stream was dropped before its end item was read")
            #expect(old.end?.status == 0 && old.shape.last == "exited:0", "\(old.shape)")
            old.close()
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func sessionKeepsRunningWhileDetachedAndReplays() async throws {
        let world = try await World.make()
        do {
            let id = UUID()
            let started = try await world.start(world.claudeBackend(id), id: id)
            let first = try await world.attachStream(started, after: 0)
            #expect(await eventually(15) { first.shape == ["init", "text:hello", "result"] })
            // The Mac goes away: its connection ends. The agent keeps running with nobody attached.
            let clientID = world.client.id
            await world.closeClient()
            first.close()
            let second = try await world.daemon.connect(id: clientID)
            _ = try await second.attach(world.project.url.path)
            let list: [HostRPC.AgentInfo] = try await second.call(.agentList, HostRPC.AgentListParams(root: world.project.url.path))
            #expect(list == [HostRPC.AgentInfo(sessionID: id, streamID: started.streamID, epoch: started.epoch, running: true)])
            let attached = try await world.agentAttach(id, using: second)
            #expect(attached.status == "running" && attached.streamID == started.streamID)
            // Work done while detached is in the replay.
            let _: HostRPC.Empty = try await second.call(
                .agentSend, HostRPC.AgentSendParams(sessionID: id, message: .user(content: [.text("while-away")], uuid: UUID(), priority: nil)))
            let replay = try await world.attachStream(started, after: 3, using: second)
            #expect(await eventually(15) { replay.texts == ["echo:while-away"] })
            #expect(replay.items.first?.seq == 4)
            // And live from now on.
            let _: HostRPC.Empty = try await second.call(
                .agentSend, HostRPC.AgentSendParams(sessionID: id, message: .user(content: [.text("again")], uuid: UUID(), priority: nil)))
            #expect(await eventually(15) { replay.texts == ["echo:while-away", "echo:again"] })
            replay.close()
            let _: HostRPC.StopSessionsResult = try await second.call(.hostStopSessions, HostRPC.Empty())
            await second.close()
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func pendingPromptSurvivesDetachAndRing() async throws {
        let flood = 1200  // 1200 deltas of 30,000 characters: more than the 32 MiB ring holds
        let world = try await World.make { s in
            ["FAKE_CLAUDE_PROMPT": "1", "FAKE_CLAUDE_FLOOD": "\(flood)", "FAKE_CLAUDE_GATE": s.file("go").path,
             "FAKE_CLAUDE_DONE": s.file("done").path]
        }
        do {
            let id = UUID()
            let started = try await world.start(world.claudeBackend(id), id: id)
            let first = try await world.attachStream(started, after: 0)
            #expect(await eventually(15) { first.shape == ["init", "text:hello", "result", "ask:req-1", "ask:req-2"] })
            // Detach, then let the agent flood the ring.
            await world.detach(started)
            first.close()
            try Data().write(to: world.scratch.file("go"))
            #expect(await eventually(60) { FileManager.default.fileExists(atPath: world.scratch.file("done").path) })
            // The last seq the daemon holds: 5 events, the flood, its end marker.
            let total = UInt64(5 + flood + 1)
            #expect(await eventually(30) {
                guard let probe = try? await world.attachStream(started, after: nil) else { return false }
                defer { probe.close() }
                await world.detach(started)
                return probe.result.lastSeq == total
            })
            // The ring overflowed: the prompts are gone from it...
            let replay = try await world.attachStream(started, after: 0)
            #expect(replay.result.gap && replay.result.oldest > 5)
            await world.detach(started)  // not the 32 MiB it would replay
            replay.close()
            // ...and still pending, in order.
            #expect(try await world.pendingIDs(id) == ["req-1", "req-2"])
            // Answering continues the session.
            let live = try await world.attachStream(started, after: total)
            try await world.send(id, .allow(requestID: "req-1", updatedInput: .object([:])))
            #expect(await eventually(15) { live.texts == ["continued"] })
            #expect(try await world.pendingIDs(id) == ["req-2"])
            live.close()
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func largeToolResultRoundTripsAsOneEvent() async throws {
        let size = 3 << 20
        let world = try await World.make { _ in ["FAKE_CLAUDE_BIG": "\(size)"] }
        do {
            let id = UUID()
            let started = try await world.start(world.claudeBackend(id), id: id)
            let frames = try await world.attachStream(started, after: 0)
            // The fake exits only when stopped: wait for the big result, then stop it.
            #expect(await eventually(30) { frames.shape.contains("toolresult") })
            let _: HostRPC.Empty = try await world.client.call(.agentStop, HostRPC.AgentSessionParams(sessionID: id))
            #expect(await eventually(15) { frames.end != nil })
            // One event, whole.
            let results = frames.events.compactMap { event -> Int? in
                if case .message(.toolResult(let r)) = event { r.text.count } else { nil }
            }
            #expect(results == [size])
            // On the wire: continued chunks (kind 3), each within a mux frame, then a data item (kind 0) that completes them.
            let chunks = frames.items.filter { $0.kind == StreamItem.continuedKind }
            #expect(chunks.count >= 3)
            let last = try #require(chunks.last)
            let completing = try #require(frames.items.first { $0.seq == last.seq + 1 })
            #expect(completing.kind == StreamItem.dataKind)
            #expect(chunks.map(\.seq) == Array(chunks[0].seq ... last.seq))
            #expect((chunks + [completing]).allSatisfy { $0.payload.count + StreamFrame.headerSize <= Handshake.Windows.otherDefault / 2 })
            frames.close()
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func answeredPromptLeavesPending() async throws {
        let world = try await World.make { _ in ["FAKE_CLAUDE_PROMPT": "1"] }
        do {
            let id = UUID()
            let started = try await world.start(world.claudeBackend(id), id: id)
            #expect(await eventually(15) { (try? await world.pendingIDs(id)) == ["req-1", "req-2"] })
            // An answer removes its prompt...
            try await world.send(id, .allow(requestID: "req-1", updatedInput: .object([:])))
            #expect(try await world.pendingIDs(id) == ["req-2"])
            // ...so does the agent cancelling one (here it cancels req-2 when asked)...
            let frames = try await world.attachStream(started, after: 0)
            try await world.send(id, .user(content: [.text("cancel")], uuid: UUID(), priority: nil))
            #expect(await eventually(15) { frames.shape.contains("cancel:req-2") })
            #expect(try await world.pendingIDs(id).isEmpty)
            frames.close()
            // ...and an answer to a prompt that is not pending changes nothing.
            try await world.send(id, .deny(requestID: "req-9", message: "no"))
            #expect(try await world.pendingIDs(id).isEmpty)
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func duplicateAnswerReachesTheAgentOnce() async throws {
        let world = try await World.make { s in ["FAKE_CLAUDE_PROMPT": "1", "FAKE_CLAUDE_LOG": s.file("stdin").path] }
        do {
            let id = UUID()
            let started = try await world.start(world.claudeBackend(id), id: id)
            #expect(await eventually(15) { (try? await world.pendingIDs(id)) == ["req-1", "req-2"] })
            let frames = try await world.attachStream(started, after: 0)
            try await world.send(id, .allow(requestID: "req-1", updatedInput: .object([:])))
            try await world.send(id, .allow(requestID: "req-1", updatedInput: .object([:])))  // a retry, or a second Mac
            try await world.send(id, .user(content: [.text("ping")], uuid: UUID(), priority: nil))
            #expect(await eventually(15) { frames.texts.contains("echo:ping") })
            let lines = text(world.scratch.file("stdin")).split(separator: "\n")
            #expect(lines.filter { $0.contains("\"behavior\":\"allow\"") }.count == 1)
            #expect(try await world.pendingIDs(id) == ["req-2"])
            frames.close()
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func promptsPastTheCapAreDeniedAndNotKept() async throws {
        let cap = HostAgentSession.maxPendingPrompts
        #expect(cap == 256)
        let world = try await World.make { s in
            ["FAKE_CLAUDE_PROMPT": "1", "FAKE_CLAUDE_PROMPTS": "\(cap + 2)", "FAKE_CLAUDE_LOG": s.file("stdin").path]
        }
        do {
            let id = UUID()
            _ = try await world.start(world.claudeBackend(id), id: id)
            func denials() -> [Substring] { text(world.scratch.file("stdin")).split(separator: "\n").filter { $0.contains("\"behavior\":\"deny\"") } }
            #expect(await eventually(30) { denials().count == 2 })
            #expect(denials().allSatisfy { $0.contains(HostAgentSession.tooManyPromptsMessage) })
            let pending = try await world.pendingIDs(id)
            #expect(pending.count == cap && pending.first == "req-1" && pending.last == "req-\(cap)")
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func claudeRunsWithTheHostsLoginPATHNotTheClients() async throws {
        let world = try await World.make { s in ["FAKE_CLAUDE_DUMP": s.file("dump").path] }
        do {
            let id = UUID()
            var launch = LaunchConfiguration(executable: world.claude, projectDirectory: world.project.url, sessionID: id, resume: false)
            launch.loginPATH = "/client/only/bin"
            _ = try await world.start(.claude(launch, tools: noTools), id: id)
            #expect(await eventually(15) { text(world.scratch.file("dump")).contains("\nPATH=") })
            let path = text(world.scratch.file("dump")).split(separator: "\n").first { $0.hasPrefix("PATH=") }.map(String.init) ?? ""
            #expect(!path.contains("/client/only/bin") && !path.isEmpty)
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func denyAndExitClearPending() async throws {
        let world = try await World.make { _ in ["FAKE_CLAUDE_PROMPT": "1"] }
        do {
            let id = UUID()
            let started = try await world.start(world.claudeBackend(id), id: id)
            #expect(await eventually(15) { (try? await world.pendingIDs(id)) == ["req-1", "req-2"] })
            try await world.send(id, .deny(requestID: "req-1", message: "no"))
            #expect(try await world.pendingIDs(id) == ["req-2"])
            // The agent ends with a prompt open: nothing waits on it any more.
            let _: HostRPC.Empty = try await world.client.call(.agentStop, HostRPC.AgentSessionParams(sessionID: id))
            let attached = try await world.agentAttach(id)
            #expect(attached.status == "exited" && attached.pending.isEmpty)
            #expect(attached.streamID == started.streamID)
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    // MARK: Launch files

    @Test func launchFilesAre0600In0700AndTokenNotInArgvOrEnv() async throws {
        let world = try await World.make { s in ["FAKE_CLAUDE_DUMP": s.file("dump").path, "FAKE_CLAUDE_ARGS": s.file("args").path] }
        do {
            let id = UUID()
            let tools = AlloyToolsRequest(mcp: true, hooks: true, guidance: "Use the notes tool.")
            _ = try await world.start(world.claudeBackend(id, tools: tools), id: id)
            #expect(await eventually(15) { text(world.scratch.file("dump")).contains("pid=") && !text(world.scratch.file("args")).isEmpty })
            let dir = world.launchDirectory(id)
            #expect(mode(dir) == 0o700)
            for name in ["token", "mcp.json", "settings.json"] { #expect(mode(dir.appendingPathComponent(name)) == 0o600) }
            let token = text(dir.appendingPathComponent("token")).trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(token.count == 64 && token.allSatisfy(\.isHexDigit))
            // The token is in neither document.
            let mcp = text(dir.appendingPathComponent("mcp.json")), settings = text(dir.appendingPathComponent("settings.json"))
            #expect(!mcp.contains(token) && !settings.contains(token))
            let server = try #require(try JSONDecoder().decode(JSONValue.self, from: Data(mcp.utf8))["mcpServers"]?["alloy"])
            #expect(server["type"]?.stringValue == "stdio")
            let command = try #require(server["command"]?.stringValue)
            #expect(URL(fileURLWithPath: command).resolvingSymlinksInPath() == hostBinary().resolvingSymlinksInPath())
            #expect(server["args"]?.arrayValue?.compactMap(\.stringValue) == ["mcp", "--session", id.uuidString.lowercased()])
            let hook = try #require(try JSONDecoder().decode(JSONValue.self, from: Data(settings.utf8))["hooks"]?["PreToolUse"]?.arrayValue?.first)
            #expect(hook["matcher"]?.stringValue == Hooks.matcher)
            #expect(hook["hooks"]?.arrayValue?.first?["type"]?.stringValue == "command")
            #expect(hook["hooks"]?.arrayValue?.first?["command"]?.stringValue
                == "\(HostLaunchFiles.shellWord(command)) hook --session \(id.uuidString.lowercased())")
            #expect(hook["hooks"]?.arrayValue?.first?["timeout"]?.intValue == 3)
            // The child's command line (as `ps` shows it) names the files and has no token; neither has its environment.
            let dump = text(world.scratch.file("dump"))
            let pid = try #require(dump.split(separator: "\n").first.flatMap { Int32($0.dropFirst("pid=".count)) })
            let ps = try psCommand(pid)
            #expect(ps.contains("--settings \(dir.path)/settings.json") && ps.contains("--mcp-config \(dir.path)/mcp.json"))
            #expect(ps.contains("--append-system-prompt Use the notes tool."))
            #expect(!ps.contains(token) && !dump.contains(token) && !text(world.scratch.file("args")).contains(token))
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func launchFilesRemovedOnExit() async throws {
        let world = try await World.make { _ in ["FAKE_CLAUDE_EXIT": "1"] }
        do {
            let id = UUID()
            let started = try await world.start(world.claudeBackend(id, tools: AlloyToolsRequest(mcp: true, hooks: true)), id: id)
            let frames = try await world.attachStream(started, after: 0)
            #expect(await eventually(15) { frames.end != nil })
            #expect(await eventually(5) { !FileManager.default.fileExists(atPath: world.launchDirectory(id).path) })
            frames.close()
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
        // A session that is stopped removes them too. Its agent must keep running until it is stopped: the one above exits at
        // once (FAKE_CLAUDE_EXIT), and its files are then gone before the first check can see them.
        let staying = try await World.make()
        do {
            let other = UUID()
            _ = try await staying.start(staying.claudeBackend(other, tools: AlloyToolsRequest(mcp: true, hooks: false)), id: other)
            #expect(FileManager.default.fileExists(atPath: staying.launchDirectory(other).path))
            let _: HostRPC.Empty = try await staying.client.call(.agentStop, HostRPC.AgentSessionParams(sessionID: other))
            #expect(await eventually(5) { !FileManager.default.fileExists(atPath: staying.launchDirectory(other).path) })
        } catch { await staying.shutdown(); throw error }
        await staying.shutdown()
    }

    /// Stop Server (`alloy-host stop`) and SIGTERM end the agents the daemon runs and take their launch files (and their token) off the disk.
    @Test func stoppingTheDaemonEndsAgentsAndRemovesLaunchFiles() async throws {
        for how in ["stop", "sigterm"] {
            let world = try await World.make { s in ["FAKE_CLAUDE_DUMP": s.file("dump").path] }
            do {
                let id = UUID()
                _ = try await world.start(world.claudeBackend(id, tools: AlloyToolsRequest(mcp: true, hooks: true)), id: id)
                #expect(await eventually(15) { text(world.scratch.file("dump")).contains("pid=") }, Comment(rawValue: how))
                let pid = try #require(text(world.scratch.file("dump")).split(separator: "\n").first.flatMap { Int32($0.dropFirst("pid=".count)) })
                #expect(kill(pid, 0) == 0 && FileManager.default.fileExists(atPath: world.launchDirectory(id).path))
                if how == "stop" { _ = try world.daemon.fixture.run(["stop"]) } else { kill(world.daemon.pid, SIGTERM) }
                #expect(world.daemon.waitExit() != nil, Comment(rawValue: how))
                #expect(await eventually(10) { kill(pid, 0) != 0 }, Comment(rawValue: "\(how): the agent is gone"))
                let launch = world.home.appendingPathComponent("Alloy/session-launch")
                #expect(((try? FileManager.default.contentsOfDirectory(atPath: launch.path)) ?? []).isEmpty, Comment(rawValue: "\(how): launch files remain: \(tree(world.home))"))
            } catch { await world.shutdown(); throw error }
            await world.shutdown()
        }
    }

    @Test func staleLaunchFilesAreSweptAtDaemonStart() async throws {
        let first = try DaemonHandle()
        let stale = first.home.appendingPathComponent("Alloy/session-launch/\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try "left by a crashed run".write(to: stale.appendingPathComponent("token"), atomically: true, encoding: .utf8)
        first.shutdown()
        let second = try DaemonHandle(sharing: first)
        defer { second.shutdown() }
        let client = try await second.connect()  // the daemon listens only after its sweep
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        await client.close()
    }

    // MARK: ACP

    @Test func acpSessionRunsOnServerAndWritesHistoryInServerStore() async throws {
        let world = try await World.make()
        do {
            let id = UUID()
            let log = world.scratch.file("acp.log").path
            let steps = [
                #"{"expect":"initialize"}"#,
                #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":true}},"authMethods":[]}}}"#,
                #"{"expect":"session/new"}"#,
                #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"sessionId":"s1","modes":{"currentModeId":"build","availableModes":[{"id":"build","name":"Build"}]}}}}"#,
                #"{"expect":"session/prompt"}"#,
                #"{"send":{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","messageId":"a","content":{"type":"text","text":"Hello from the server"}}}}}"#,
                #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"stopReason":"end_turn"}}}"#,
                #"{"sleep":60000}"#,
            ]
            let scriptURL = world.scratch.file("script.jsonl")
            try steps.joined(separator: "\n").write(to: scriptURL, atomically: true, encoding: .utf8)
            let launch = RemoteACPLaunch(
                agentID: "fake", executable: fakeACPPath, arguments: [], projectDirectory: world.project.url.path, sessionID: id,
                env: ["FAKE_ACP_SCRIPT": scriptURL.path, "FAKE_ACP_LOG": log])
            let started = try await world.start(.acp(launch, tools: AlloyToolsRequest(mcp: true, hooks: false)), id: id)
            let frames = try await world.attachStream(started, after: 0)
            #expect(await eventually(20) { frames.events.contains { if case .message(.systemInit) = $0 { true } else { false } } })
            try await world.send(id, .user(content: [.text("hi")], uuid: UUID(), priority: nil))
            #expect(await eventually(20) { frames.texts.joined().contains("Hello from the server") })
            #expect(await eventually(20) { frames.events.contains { if case .message(.result) = $0 { true } else { false } } })
            // The history is in the server's own store, under the project's key.
            let key = ProjectStoreKey.of(root: world.realRoot)
            let history = world.home.appendingPathComponent("projects/\(key)/acp-history/\(id.uuidString.lowercased()).jsonl")
            #expect(await eventually(10) { text(history).contains("Hello from the server") },
                    "history at \(history.path); the daemon's home holds \(tree(world.home))")
            #expect(mode(history) == 0o600)
            // The agent was offered the stdio MCP server of the daemon, with no token in the request.
            let token = text(world.launchDirectory(id).appendingPathComponent("token")).trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(token.count == 64)
            let newSession = try #require(text(URL(fileURLWithPath: log)).split(separator: "\n").first { $0.contains("session\\/new") })
            #expect(newSession.contains("\"mcp\",\"--session\",\"\(id.uuidString.lowercased())\""))
            #expect(!newSession.contains(token))
            #expect(!text(URL(fileURLWithPath: log)).contains(token))
            // Stopping ends the stream with the agent's exit.
            let _: HostRPC.Empty = try await world.client.call(.agentStop, HostRPC.AgentSessionParams(sessionID: id))
            #expect(await eventually(15) { frames.end != nil })
            #expect(await eventually(5) { !FileManager.default.fileExists(atPath: world.launchDirectory(id).path) })
            frames.close()
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    // MARK: Sessions

    @Test func stopSessionsEndsPtysAndAgents() async throws {
        let world = try await World.make()
        do {
            let ids = [UUID(), UUID()]
            var frames: [Frames] = []
            for id in ids {
                let started = try await world.start(world.claudeBackend(id), id: id)
                frames.append(try await world.attachStream(started, after: 0))
            }
            // A real shell on a real pty (`sleep` keeps it running).
            let pty: HostRPC.PtyStartResult = try await world.client.call(.ptyStart, HostRPC.PtyStartParams(
                root: world.project.url.path, paneID: UUID(), executable: "/bin/sh", argv: ["sh", "-c", "sleep 60"],
                cwd: world.project.url.path, envOverrides: [:], cols: 80, rows: 24, scrollbackLines: 100))
            let ptyFrames = try await world.attachStream(HostRPC.AgentStartResult(streamID: pty.streamID, epoch: pty.epoch), after: 0)
            let before: HostRPC.SessionsResult = try await world.client.call(.hostSessions, HostRPC.Empty())
            #expect(before.count == 3)
            let stopped: HostRPC.StopSessionsResult = try await world.client.call(.hostStopSessions, HostRPC.Empty())
            #expect(stopped.stopped == 3)
            let after: HostRPC.SessionsResult = try await world.client.call(.hostSessions, HostRPC.Empty())
            #expect(after.count < 1)
            for f in frames { #expect(await eventually(15) { f.end != nil && f.shape.last?.hasPrefix("exited:") == true }) }
            #expect(await eventually(15) { ptyFrames.end != nil })
            for id in ids { #expect(try await world.agentAttach(id).status == "exited") }
            // Nothing is left to stop.
            let again: HostRPC.StopSessionsResult = try await world.client.call(.hostStopSessions, HostRPC.Empty())
            #expect(again.stopped == 0)
            frames.forEach { $0.close() }
            ptyFrames.close()
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    /// D1: the agent service forgets a session as soon as its stream leaves the registry (it no longer waits for the next `agent.*` RPC).
    @Test func agentServiceIsPrunedWhenItsStreamIsDropped() async throws {
        let markers = TempDir("agent-prune")
        let previous = Idle.markerOverride
        Idle.markerOverride = markers.file("idle")
        defer { Idle.markerOverride = previous }
        let registry = StreamRegistry()
        let service = AgentService(projects: Projects(), streams: registry)
        let stream = registry.create(kind: .agent, root: "/p", ringCap: 1 << 20)
        let session = HostAgentSession(sessionID: UUID(), stream: stream, transport: StubTransport()) {}
        service.adopt(session)
        #expect(service.sessionCount == 1)
        stream.end(status: 0, detail: "")
        registry.dropEnded()
        #expect(service.sessionCount == 0)
    }

    /// The ACP session, its transport and its file service refer to one another (the transport keeps its configuration, whose file
    /// service names the session for approvals). That ring must not keep an ended session alive past the service's prune.
    @Test func anEndedACPSessionIsDeallocated() async throws {
        let markers = TempDir("acp-dealloc")
        let previous = Idle.markerOverride
        Idle.markerOverride = markers.file("idle")
        defer { Idle.markerOverride = previous }
        let registry = StreamRegistry()
        let service = AgentService(projects: Projects(storeRoot: markers.file("store").path), streams: registry)
        final class Weak: @unchecked Sendable { weak var session: HostAgentSession?; weak var files: HostACPFiles? }
        let refs = Weak()
        do {
            let projects = Projects(storeRoot: markers.file("store").path)
            let files = HostACPFiles(sessionID: UUID(), root: markers.url.path, projects: projects, log: WhileAwayLog(directory: markers.file("away")))
            var configuration = ACPLaunchConfiguration(agent: AgentDefinition(id: "fake", name: "Fake", command: "/nonexistent"),
                                                       executable: URL(fileURLWithPath: "/nonexistent"), projectDirectory: markers.url,
                                                       sessionID: UUID())
            configuration.fileService = files
            let transport = ACPTransport(configuration: configuration)
            let stream = registry.create(kind: .agent, root: markers.url.path, ringCap: 1 << 20)
            let session = HostAgentSession(sessionID: UUID(), stream: stream, transport: transport) {}
            files.bind(session: session)
            service.adopt(session)
            refs.session = session
            refs.files = files
            stream.end(status: 0, detail: "")
        }
        registry.dropEnded()  // idle entry
        #expect(service.sessionCount == 0)
        #expect(await eventually { refs.session == nil && refs.files == nil }, "an ended ACP session is still alive")
    }

    /// `agent.stop` for a session the daemon has never heard of is `unknownStream`, not a quiet OK.
    @Test func stoppingAnUnknownSessionIsUnknownStream() async throws {
        let world = try await World.make { s in ["FAKE_CLAUDE_DUMP": s.file("dump").path] }
        do {
            do {
                let _: HostRPC.Empty = try await world.client.call(.agentStop, HostRPC.AgentSessionParams(sessionID: UUID()))
                Issue.record("agent.stop of an unknown session answered OK")
            } catch {
                #expect((error as? HostRPCRemoteError)?.code == HostRPC.ErrorCode.unknownStream.rawValue, "\(error)")
            }
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    /// `stop` arriving while the transport is still starting (when there is nothing to stop yet) must end the session once it started.
    @Test func stopDuringStartEndsTheSession() async throws {
        let markers = TempDir("agent-idle")
        let previous = Idle.markerOverride
        Idle.markerOverride = markers.file("idle")
        defer { Idle.markerOverride = previous }
        let transport = StubTransport()
        let stream = StreamRegistry().create(kind: .agent, root: "/p", ringCap: 1 << 20)
        let session = HostAgentSession(sessionID: UUID(), stream: stream, transport: transport) {}
        // `stop` waits for the start, so it is sent from its own task, while the start is held.
        let stopper = Locked<Task<Void, Never>?>(nil)
        session.beforeTransportStart = { [weak session] in
            stopper.withLock { $0 = Task { await session?.stop() } }
            try? await Task.sleep(for: .milliseconds(200))
        }
        try await session.start()
        await stopper.withLock { $0 }?.value
        #expect(await eventually(10) { !session.isRunning && stream.hasEnded })
        #expect(await transport.stopped)
    }

    /// `agent.stop` arriving while the agent is still starting must not reply until the agent is gone (the start is held before its
    /// process launches; the stop waits for the start, which then ends what it launched).
    @Test func stopDuringStartWaitsForTheAgentToEnd() async throws {
        let world = try await World.make { s in ["FAKE_CLAUDE_DUMP": s.file("dump").path, "ALLOY_HOST_HOLD_AGENT_START": s.file("release").path] }
        do {
            let id = UUID()
            let starting = Task { try await world.start(world.claudeBackend(id), id: id) }
            let root = world.project.url.path
            #expect(await eventually(10) {
                ((try? await world.client.call(.agentList, HostRPC.AgentListParams(root: root))) as [HostRPC.AgentInfo]?)?.count == 1
            })
            let stopReturned = Locked(false)
            let stopping = Task {
                let _: HostRPC.Empty = try await world.client.call(.agentStop, HostRPC.AgentSessionParams(sessionID: id))
                stopReturned.withLock { $0 = true }
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(!stopReturned.withLock { $0 }, "agent.stop replied while the agent was still starting")
            FileManager.default.createFile(atPath: world.scratch.file("release").path, contents: Data())
            try await stopping.value
            _ = try? await starting.value
            // The fake may be killed before it writes its pid: look for any process of this world's own fake claude instead.
            #expect(runningProcesses(of: world.claude).isEmpty, "the agent process outlived agent.stop")
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    /// `stop` (the daemon's) while an agent is still starting waits for that start and ends what it launched: no agent process
    /// outlives the daemon and no launch directory is left.
    @Test func daemonStopDuringAgentStartLeavesNoProcess() async throws {
        let world = try await World.make { s in ["FAKE_CLAUDE_DUMP": s.file("dump").path, "ALLOY_HOST_HOLD_AGENT_START": s.file("release").path] }
        do {
            let id = UUID()
            let starting = Task { try await world.start(world.claudeBackend(id, tools: AlloyToolsRequest(mcp: true, hooks: true)), id: id) }
            let root = world.project.url.path
            #expect(await eventually(10) {
                ((try? await world.client.call(.agentList, HostRPC.AgentListParams(root: root))) as [HostRPC.AgentInfo]?)?.count == 1
            })
            let fixture = world.daemon.fixture
            let stopper = Task.detached { _ = try? fixture.run(["stop"]) }
            try await Task.sleep(for: .milliseconds(500))
            #expect(kill(world.daemon.pid, 0) == 0, "the daemon exited while an agent was still starting")
            FileManager.default.createFile(atPath: world.scratch.file("release").path, contents: Data())
            #expect(world.daemon.waitExit() != nil)
            await stopper.value
            _ = try? await starting.value
            #expect(runningProcesses(of: world.claude).isEmpty, "the agent outlived the daemon")
            let launch = world.home.appendingPathComponent("Alloy/session-launch")
            #expect(((try? FileManager.default.contentsOfDirectory(atPath: launch.path)) ?? []).isEmpty, Comment(rawValue: "launch files remain: \(tree(world.home))"))
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    /// `stop` (the daemon's) while a start is still preparing (launch files written, no session object yet) cancels the start: no agent
    /// process is launched and no launch directory is left.
    @Test func daemonStopDuringAgentPreparationLeavesNothing() async throws {
        let world = try await World.make { s in ["FAKE_CLAUDE_DUMP": s.file("dump").path, "ALLOY_HOST_HOLD_AGENT_PREP": s.file("release").path] }
        do {
            let id = UUID()
            let starting = Task { try await world.start(world.claudeBackend(id, tools: AlloyToolsRequest(mcp: true, hooks: true)), id: id) }
            // The preparation has written the launch files and waits.
            #expect(await eventually(10) { FileManager.default.fileExists(atPath: world.launchDirectory(id).path) })
            let fixture = world.daemon.fixture
            let stopper = Task.detached { _ = try? fixture.run(["stop"]) }
            try await Task.sleep(for: .milliseconds(500))
            #expect(kill(world.daemon.pid, 0) == 0, "the daemon exited while an agent start was still preparing")
            FileManager.default.createFile(atPath: world.scratch.file("release").path, contents: Data())
            #expect(world.daemon.waitExit() != nil)
            await stopper.value
            let outcome = await starting.result
            if case .success = outcome { Issue.record("the start succeeded although the daemon was stopping") }
            #expect(runningProcesses(of: world.claude).isEmpty, "an agent was launched")
            let launch = world.home.appendingPathComponent("Alloy/session-launch")
            #expect(((try? FileManager.default.contentsOfDirectory(atPath: launch.path)) ?? []).isEmpty, Comment(rawValue: "launch files remain: \(tree(world.home))"))
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    /// `agent.stop` while the start is still preparing replies only once the preparation is undone, and nothing is launched.
    @Test func agentStopDuringPreparationCancelsTheStart() async throws {
        let world = try await World.make { s in ["FAKE_CLAUDE_DUMP": s.file("dump").path, "ALLOY_HOST_HOLD_AGENT_PREP": s.file("release").path] }
        do {
            let id = UUID()
            let starting = Task { try await world.start(world.claudeBackend(id, tools: AlloyToolsRequest(mcp: true, hooks: true)), id: id) }
            #expect(await eventually(10) { FileManager.default.fileExists(atPath: world.launchDirectory(id).path) })
            let stopReturned = Locked(false)
            let stopping = Task {
                let _: HostRPC.Empty = try await world.client.call(.agentStop, HostRPC.AgentSessionParams(sessionID: id))
                stopReturned.withLock { $0 = true }
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(!stopReturned.withLock { $0 }, "agent.stop replied while the start was still preparing")
            FileManager.default.createFile(atPath: world.scratch.file("release").path, contents: Data())
            try await stopping.value
            if case .success = await starting.result { Issue.record("the start succeeded although it was stopped") }
            #expect(!FileManager.default.fileExists(atPath: world.launchDirectory(id).path), "launch files remain")
            #expect(runningProcesses(of: world.claude).isEmpty, "an agent was launched")
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    /// `agent.stop` that found a start still preparing, then lost the race to the start's admission (its session registered and its
    /// agent launched), must stop that agent: it replies only when the agent is gone.
    @Test func agentStopThatLosesTheRaceToAdmissionStopsTheAgent() async throws {
        let world = try await World.make { s in
            ["FAKE_CLAUDE_DUMP": s.file("dump").path, "ALLOY_HOST_HOLD_AGENT_PREP": s.file("prep").path,
             "ALLOY_HOST_HOLD_AGENT_STOP_CHECK": s.file("check").path, "ALLOY_HOST_HOLD_AGENT_ADMITTED": s.file("admitted").path]
        }
        do {
            let id = UUID()
            let starting = Task { try await world.start(world.claudeBackend(id, tools: AlloyToolsRequest(mcp: true, hooks: true)), id: id) }
            #expect(await eventually(10) { FileManager.default.fileExists(atPath: world.launchDirectory(id).path) })  // held in its preparation
            let stopping = Task {
                let _: HostRPC.Empty = try await world.client.call(.agentStop, HostRPC.AgentSessionParams(sessionID: id))
            }
            // The stop found the gate and waits at its hook.
            #expect(await eventually(10) { FileManager.default.fileExists(atPath: world.scratch.file("check.reached").path) }, "the stop never reached its hook")
            FileManager.default.createFile(atPath: world.scratch.file("prep").path, contents: Data())  // the start is admitted
            #expect(await eventually(10) { !runningProcesses(of: world.claude).isEmpty }, "the agent never launched")
            #expect(await eventually(10) { FileManager.default.fileExists(atPath: world.scratch.file("admitted.reached").path) }, "the start was never admitted")
            // The start is admitted but held (its gate is still in place), and the stop goes on now: it must reach the agent itself, with
            // the start still held.
            FileManager.default.createFile(atPath: world.scratch.file("check").path, contents: Data())
            #expect(await eventually(10) { runningProcesses(of: world.claude).isEmpty }, "the stop did not reach the agent while the start was held")
            FileManager.default.createFile(atPath: world.scratch.file("admitted").path, contents: Data())
            try await stopping.value
            #expect(runningProcesses(of: world.claude).isEmpty, "agent.stop replied OK while the agent kept running")
            _ = try? await starting.value
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    /// `agent.stop` that found a start still preparing, whose start was undone before the stop looked again (another stop, here
    /// `host.stopSessions`, cancelled it): there is nothing left to stop, so the stop is answered OK, not `unknownStream`.
    @Test func agentStopOfAStartUndoneMeanwhileIsOK() async throws {
        let world = try await World.make { s in
            ["FAKE_CLAUDE_DUMP": s.file("dump").path, "ALLOY_HOST_HOLD_AGENT_PREP": s.file("prep").path,
             "ALLOY_HOST_HOLD_AGENT_STOP_CHECK": s.file("check").path]
        }
        do {
            let id = UUID()
            let starting = Task { try await world.start(world.claudeBackend(id, tools: AlloyToolsRequest(mcp: true, hooks: true)), id: id) }
            #expect(await eventually(10) { FileManager.default.fileExists(atPath: world.launchDirectory(id).path) })  // held in its preparation
            let stopping = Task { () -> Int? in
                do { let _: HostRPC.Empty = try await world.client.call(.agentStop, HostRPC.AgentSessionParams(sessionID: id)); return nil } catch {
                    return (error as? JSONRPCError)?.code ?? -1
                }
            }
            #expect(await eventually(10) { FileManager.default.fileExists(atPath: world.scratch.file("check.reached").path) }, "the stop never reached its hook")
            // Another stop ends the start (cancelled before it is admitted, or stopped once it is): either way it is undone and forgotten.
            // It waits for the start, which is held until `prep` is made.
            let others = Task { () -> HostRPC.StopSessionsResult? in try? await world.client.call(.hostStopSessions, HostRPC.Empty()) }
            FileManager.default.createFile(atPath: world.scratch.file("prep").path, contents: Data())
            _ = try? await starting.value
            _ = await others.value
            FileManager.default.createFile(atPath: world.scratch.file("check").path, contents: Data())
            let failure = await stopping.value
            #expect(failure == nil, "the stop of an undone start answered \(String(describing: failure))")
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func startIsRefusedUnlessTheCallerOwnsTheRoot() async throws {
        let world = try await World.make()
        do {
            let other = try await world.daemon.connect(id: UUID(), name: "Other Mac")
            let id = UUID()
            // Nobody owns this folder: not attached.
            let stray = TempDir("agent-stray", resolveSymlinks: true)
            let strayBackend = HostRPC.AgentLaunch.claude(
                LaunchConfiguration(executable: world.claude, projectDirectory: stray.url, sessionID: id, resume: false), tools: noTools)
            let notAttached = await world.client.errorCode(.agentStart, HostRPC.AgentStartParams(root: stray.url.path, sessionID: id, backend: strayBackend))
            #expect(notAttached == HostRPC.ErrorCode.notAttached.rawValue)
            // A working directory outside the project is refused too.
            let outside = HostRPC.AgentLaunch.claude(
                LaunchConfiguration(executable: world.claude, projectDirectory: stray.url, sessionID: id, resume: false), tools: noTools)
            #expect(await world.client.errorCode(.agentStart, HostRPC.AgentStartParams(root: world.project.url.path, sessionID: id, backend: outside)) == -32602)
            // The owner starts one; then another Mac takes the root over.
            _ = try await world.start(world.claudeBackend(id), id: id)
            _ = try await other.attach(world.project.url.path)
            let other2 = UUID()
            #expect(await world.client.errorCode(.agentStart, HostRPC.AgentStartParams(root: world.project.url.path, sessionID: other2, backend: world.claudeBackend(other2)))
                == HostRPC.ErrorCode.takenOver.rawValue)
            // The first Mac can neither drive nor stop the session any more; the new owner can.
            #expect(await world.client.errorCode(.agentSend, HostRPC.AgentSendParams(sessionID: id, message: .user(content: [.text("x")], uuid: UUID(), priority: nil)))
                == HostRPC.ErrorCode.takenOver.rawValue)
            #expect(await world.client.errorCode(.agentStop, HostRPC.AgentSessionParams(sessionID: id)) == HostRPC.ErrorCode.takenOver.rawValue)
            #expect(try await world.agentAttach(id, using: other).status == "running")
            await other.close()
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func startingARunningSessionAgainReturnsIt() async throws {
        let world = try await World.make()
        do {
            let id = UUID()
            let first = try await world.start(world.claudeBackend(id), id: id)
            let second = try await world.start(world.claudeBackend(id), id: id)
            #expect(first == second)
            let list: [HostRPC.AgentInfo] = try await world.client.call(.agentList, HostRPC.AgentListParams(root: world.project.url.path))
            #expect(list.count == 1)
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    // MARK: Wire and builders

    @Test func secretBackedEnvIsNeverSent() throws {
        let definition = AgentDefinition(
            id: "kimi", name: "Kimi", command: "kimi", env: [EnvVar(name: "KIMI_REGION", value: "eu"), EnvVar(name: "LANG", value: "C")],
            secretNames: ["KIMI_API_KEY"])
        // What the app resolved: plain variables, a Keychain secret, and a variable the Keychain holds that the definition
        // does not name (found through the store's own list of names).
        let env = ["KIMI_REGION": "eu", "LANG": "C", "KIMI_API_KEY": "sk-secret-1", "OTHER_TOKEN": "sk-secret-2", "FAKE_ACP_SCRIPT": "/x"]
        var configuration = ACPLaunchConfiguration(
            agent: definition, executable: URL.hostPath("/usr/bin/kimi"), arguments: ["acp"], projectDirectory: URL.hostPath("/p", isDirectory: true),
            sessionID: UUID(), acpSessionID: "abc", resume: .resume, env: env, systemPrompt: "guide", autoAllowAlloyTools: true)
        configuration.autoAllowThemeTools = true
        configuration.promptWithoutTools = "write the file"
        configuration.toolsUnavailableNotice = "no tools"
        let launch = RemoteACPLaunch(configuration)
        #expect(launch.env == ["KIMI_REGION": "eu", "LANG": "C"])
        let wire = String(decoding: try JSONEncoder().encode(launch), as: UTF8.self)
        #expect(!wire.contains("sk-secret") && !wire.contains("KIMI_API_KEY") && !wire.contains("OTHER_TOKEN"))
        // The rest of the configuration travels.
        #expect(launch.agentID == "kimi" && launch.executable == "/usr/bin/kimi" && launch.arguments == ["acp"])
        #expect(launch.projectDirectory == "/p" && launch.acpSessionID == "abc" && launch.resume == .resume)
        #expect(launch.systemPrompt == "guide" && launch.autoAllowAlloyTools && launch.autoAllowThemeTools)
        #expect(launch.promptWithoutTools == "write the file" && launch.toolsUnavailableNotice == "no tools")
        // And what the host builds back from it has the same plain env and no MCP server (the host adds its own).
        let rebuilt = launch.configuration()
        #expect(rebuilt.env == launch.env && rebuilt.mcp == nil && rebuilt.fileService == nil && rebuilt.history == nil)
        #expect(rebuilt.executable.path == "/usr/bin/kimi" && rebuilt.autoAllowThemeTools)
        #expect(try JSONDecoder().decode(RemoteACPLaunch.self, from: JSONEncoder().encode(launch)) == launch)
    }

    @Test func agentLaunchRoundTrips() throws {
        let claude = HostRPC.AgentLaunch.claude(
            LaunchConfiguration(executable: URL.hostPath("/bin/claude"), projectDirectory: URL.hostPath("/p"), sessionID: UUID(), resume: false),
            tools: AlloyToolsRequest(mcp: true, hooks: false, guidance: "g"))
        let acp = HostRPC.AgentLaunch.acp(RemoteACPLaunch(agentID: "a", executable: "/bin/a", arguments: ["x"], projectDirectory: "/p", sessionID: UUID()),
                                          tools: AlloyToolsRequest(mcp: false, hooks: false))
        for launch in [claude, acp] {
            #expect(try JSONDecoder().decode(HostRPC.AgentLaunch.self, from: JSONEncoder().encode(launch)) == launch)
        }
        // A newer client's extra fields and a missing `tools` are tolerated.
        let json = #"{"type":"acp","launch":{"agentID":"a","executable":"/a","projectDirectory":"/p","sessionID":"\#(UUID().uuidString)","later":1}}"#
        guard case .acp(let launch, let tools) = try JSONDecoder().decode(HostRPC.AgentLaunch.self, from: Data(json.utf8)) else { Issue.record("not acp"); return }
        #expect(launch.arguments.isEmpty && launch.env.isEmpty && !tools.mcp && !tools.hooks)
    }

    // MARK: Features

    @Test func helloFeaturesAndLoginShellDefaultWhenAbsent() throws {
        let old = #"{"home":"/h","storeRoot":"/s","os":"macOS","arch":"arm64","version":"0123456789abcdef","agentsAvailable":true}"#
        let hello = try JSONDecoder().decode(HostRPC.HelloResult.self, from: Data(old.utf8))
        #expect(hello.features.isEmpty && hello.loginShell == nil)
        let full = HostRPC.HelloResult(home: "/h", storeRoot: "/s", os: "macOS", arch: "arm64", version: "v", agentsAvailable: true,
                                       features: ["agents"], loginShell: "/bin/zsh")
        #expect(try JSONDecoder().decode(HostRPC.HelloResult.self, from: JSONEncoder().encode(full)) == full)
    }

    /// NB4: `agent.whileAway` pages past `after`; an older client that sends no cursor still gets the first page, and paging clears nothing.
    @Test func whileAwayPagesWithACursorAndAnOldClientGetsTheFirstPage() async throws {
        let world = try await World.make { _ in ["ALLOY_HOST_TEST_HOOKS": "1", "ALLOY_HOST_TEST_WHILE_AWAY_PAGE": "1"] }
        do {
            let log = WhileAwayLog(directory: world.home.appendingPathComponent("projects")
                .appendingPathComponent(ProjectStoreKey.of(root: world.realRoot)))
            for name in ["a.txt", "b.txt", "c.txt"] {
                try log.append(WhileAwayEntry(sessionID: UUID(), path: name, date: Date(), beforeSHA256: nil, afterSHA256: WhileAwayEntry.hash(name)))
            }
            let root = world.project.url.path
            // An older client: `root` alone.
            let old: HostRPC.WhileAwayResult = try await world.client.call(.agentWhileAway, HostRPC.AgentListParams(root: root))
            #expect(old.entries.map(\.path) == ["a.txt"])
            var taken: [String] = []
            for _ in 0 ..< 10 {  // bounded: a daemon that ignored the cursor would serve its first page forever
                let page: HostRPC.WhileAwayResult = try await world.client.call(.agentWhileAway, HostRPC.WhileAwayParams(root: root, after: taken.count))
                if page.entries.isEmpty { break }
                taken += page.entries.map(\.path)
            }
            #expect(taken == ["a.txt", "b.txt", "c.txt"])
            #expect(log.entries().count == 3, "paging cleared nothing")
            let _: HostRPC.Empty = try await world.client.call(.agentWhileAwayClear, HostRPC.WhileAwayClearParams(root: root, through: taken.count))
            #expect(log.entries().isEmpty)
        } catch { await world.shutdown(); throw error }
        await world.shutdown()
    }

    @Test func featuresOmitAgentsWithoutGUISession() async throws {
        #expect(HostInfoService.features(agentsAvailable: false) == ["pty"])
        #expect(HostInfoService.features(agentsAvailable: true) == ["pty", "agents", "whileAwayCursor"])
        // A daemon the test started itself runs outside launchd; a Linux server has no GUI session to need, so agents are on.
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let client = try await daemon.connect(hello: false)
        let hello = try await client.hello()
        #if os(Linux)
        #expect(hello.agentsAvailable && hello.features.contains("agents") && hello.features.contains("pty"))
        #else
        #expect(!hello.agentsAvailable && !hello.features.contains("agents") && hello.features.contains("pty"))
        #endif
        await client.close()
    }
}

/// A transport that does nothing until started; `stopAndWait` before then has nothing to stop (like a process not yet launched).
private actor StubTransport: SessionTransport {
    private var continuation: AsyncStream<ProcessEvent>.Continuation?
    private(set) var stopped = false
    func start() async throws -> AsyncStream<ProcessEvent> {
        let (events, continuation) = AsyncStream<ProcessEvent>.makeStream()
        self.continuation = continuation
        return events
    }
    func send(_ message: OutboundMessage) async throws {}
    func terminate() async {}
    func stopAndWait(timeout: Duration) async {
        guard let continuation else { return }
        stopped = true
        continuation.yield(.exited(status: 143, stderrTail: ""))
        continuation.finish()
    }
}

/// The PIDs of processes whose command line names `executable` (a path unique to one test world).
private func runningProcesses(of executable: URL) -> [String] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-f", executable.path]
    let pipe = Pipe()
    p.standardOutput = pipe
    do { try p.run() } catch { Issue.record("could not run pgrep: \(error)"); return ["pgrep-failed"] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    // pgrep: 0 = matched, 1 = none matched; anything else is an error and must not read as "none".
    guard p.terminationStatus == 0 || p.terminationStatus == 1 else { Issue.record("pgrep failed: \(p.terminationStatus)"); return ["pgrep-failed"] }
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
}

private func psCommand(_ pid: Int32) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-ww", "-o", "command=", "-p", "\(pid)"]
    let pipe = Pipe()
    p.standardOutput = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}
