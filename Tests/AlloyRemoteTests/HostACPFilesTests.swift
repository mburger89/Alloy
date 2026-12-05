@testable import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing

/// An ACP agent's file access in the daemon (`HostACPFiles`): through the attached Mac's workspace, and from the server's own disk
/// while detached. In process: a real `Projects`, `HostConnection` (over a back-to-back mux pair), `HostAgentSession` and
/// `WhileAwayLog`, and a real `Workspace` as the Mac that answers `acp.fs.*`. Everything lives in temp folders.

private let fakeAgent = AgentDefinition(id: "fake", name: "Fake", command: "/abs/fake-agent", args: ["acp"])

private struct Envelope<P: Decodable>: Decodable { var params: P }

/// What the Mac's `acp.fs.write` handler does on its next request.
private enum WriteBehavior: Sendable {
    case apply
    /// Applies the write, then answers as a lost link would (the daemon cannot tell it was applied).
    case applyThenBusy
    /// Answers `clientBusy` (no room: nothing was done) this many times, then applies.
    case busy(Int)
    /// Answers as a Mac that is reconnecting does: it cannot serve now (`clientUnavailable`).
    case unavailable
    /// Does not apply it: answers with an error of the Mac's own.
    case refuse
    /// Never answers (until cancelled): the request stays in flight.
    case hold
}

/// Waits (a failure guard, not a delay) until `condition` holds on the main actor.
@MainActor
private func until(_ seconds: Double = 10, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@MainActor
private final class Rig {
    let dir = TempDir("away", resolveSymlinks: true)
    let store = TempDir("away-store", resolveSymlinks: true)
    /// Where the idle marker goes in these tests (never the real home); kept for the whole run.
    private static let markerDir = TempDir("away-idle")
    let root: URL
    let projects: Projects
    let pair: BlobPair
    let owner: HostConnection
    let registry = StreamRegistry()
    let ws: Workspace
    let laptopSession: Session
    let transport = ScriptedTransport()
    let agent: HostAgentSession
    let files: HostACPFiles
    let log: WhileAwayLog
    let writeBehavior = Locked<WriteBehavior>(.apply)
    let writeCalls = Locked(0)
    let readCalls = Locked(0)
    private var clientRPC: JSONRPCConnection?
    private var daemonRPC: JSONRPCConnection?
    /// The forwarded writes in flight on the Mac; `cancelForwarded` is what `RemoteHost` does on `$/cancelRequest`.
    private let forwarded = Locked<[Task<Void, any Error>]>([])
    /// The daemon's side of the Mac's link closes (the Mac is still the root's owner): a request now never leaves.
    func closeLinkToTheMac() async { await daemonRPC?.close() }
    func cancelForwarded() { forwarded.withLock { $0 }.forEach { $0.cancel() } }

    /// Runs `body` on a rig and tears the rig down (awaited) whether it throws or not.
    static func with(attached: Bool, timeout: Duration = .seconds(30), _ body: (Rig) async throws -> Void) async throws {
        let rig = try await make(attached: attached, timeout: timeout)
        do { try await body(rig) } catch { await rig.shutdown(); throw error }
        await rig.shutdown()
    }

    static func make(attached: Bool, timeout: Duration = .seconds(30)) async throws -> Rig {
        let rig = try await Rig(attached: attached, timeout: timeout)
        return rig
    }

    private init(attached: Bool, timeout: Duration) async throws {
        Idle.markerOverride = Self.markerDir.file("idle")
        root = dir.url.resolvingSymlinksInPath().appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let support = dir.url.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)

        // The Mac: a workspace with one ACP session.
        let transports = ScriptedTransports()
        let source = ScriptedChangeSource()
        ws = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(),
                       locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                       makeTransport: { _ in ScriptedTransport() }, makeACPTransport: { _ in transports.make() },
                       agentDefinitions: { [fakeAgent] },
                       agentDetector: AgentDetector(resolve: { _ in [:] }, isExecutable: { _ in true }, home: "/nohome",
                                                    helpRunner: { _ in nil }),
                       now: Date.init, home: dir.url.appendingPathComponent("home"),
                       autosaveClock: ManualClock(), changes: { _ in source })
        let s = await ws.newSession(name: "A", backend: .acp(agentID: "fake"))
        let t = try #require(transports.all.last)
        await t.emit(.systemInit(SystemInit(model: "", permissionMode: "", sessionID: "ses_1", tools: [], slashCommands: [])))
        while s.status != .idle { await Task.yield() }
        laptopSession = s

        // The daemon's side.
        pair = await BlobPair.make()
        projects = Projects(storeRoot: store.url.path, drainDeadline: .milliseconds(400))
        let identity = HostConnection.Identity(clientID: UUID(), clientName: "Mac")
        owner = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        owner.identity = identity
        let serverRPC = JSONRPCConnection(channel: await pair.b.open(Handshake.controlChannel))
        owner.bind(rpc: serverRPC, drain: {})
        daemonRPC = serverRPC
        await serverRPC.start()
        projects.connected(owner, identity)
        let rpc = JSONRPCConnection(channel: await pair.a.open(Handshake.controlChannel))
        clientRPC = rpc
        await rpc.start()
        if attached { _ = try await projects.attach(root: root.path, takeOver: true, identity: identity) }

        log = WhileAwayLog(directory: store.url.appendingPathComponent("log"))
        files = HostACPFiles(sessionID: s.id, root: root.path, projects: projects, log: log, timeout: timeout)
        let stream = registry.create(kind: .agent, root: root.path, ringCap: ReplayRing.agentCap)
        agent = HostAgentSession(sessionID: s.id, stream: stream, transport: transport, onEnd: {})
        files.bind(session: agent)
        try await agent.start()
        await install(rpc)
    }

    /// The Mac's handlers for `acp.fs.read` and `acp.fs.write`: the workspace's own (what `RemoteHost.handle` will call).
    private func install(_ rpc: JSONRPCConnection) async {
        let ws = ws, reads = readCalls, writes = writeCalls, behavior = writeBehavior, forwarded = forwarded
        await rpc.onRawRequest { request in
            do {
                switch HostRPC.ClientMethod(rawValue: request.method) {
                case .acpFsRead?:
                    reads.withLock { $0 += 1 }
                    let p = try JSONDecoder().decode(Envelope<HostRPC.AcpFsReadParams>.self, from: request.body).params
                    let text = try await ws.handleForwardedACPRead(session: p.sessionID, path: p.path, line: p.line, limit: p.limit)
                    return RawResponse(result: .success(try JSONEncoder().encode(HostRPC.AcpFsReadResult(content: text))))
                case .acpFsWrite?:
                    writes.withLock { $0 += 1 }
                    let p = try JSONDecoder().decode(Envelope<HostRPC.AcpFsWriteParams>.self, from: request.body).params
                    switch behavior.withLock({ $0 }) {
                    case .apply:
                        let work = Task { try await ws.handleForwardedACPWrite(session: p.sessionID, path: p.path, content: p.content) }
                        forwarded.withLock { $0.append(work) }
                        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                        return RawResponse(result: .success(Data("{}".utf8)))
                    case .applyThenBusy:
                        try await ws.handleForwardedACPWrite(session: p.sessionID, path: p.path, content: p.content)
                        return RawResponse(result: .failure(.connectionClosed))  // a link that dropped with the request in flight
                    case .busy(let times):
                        if times > 0 {
                            behavior.withLock { $0 = .busy(times - 1) }
                            return RawResponse(result: .failure(JSONRPCError(code: HostRPC.ErrorCode.clientBusy.rawValue, message: "busy")))
                        }
                        try await ws.handleForwardedACPWrite(session: p.sessionID, path: p.path, content: p.content)
                        return RawResponse(result: .success(Data("{}".utf8)))
                    case .unavailable:
                        return RawResponse(result: .failure(JSONRPCError(code: HostRPC.ErrorCode.clientUnavailable.rawValue, message: "reconnecting")))
                    case .refuse:
                        return RawResponse(result: .failure(JSONRPCError(code: -32000, message: "the Mac said no")))
                    case .hold:
                        // In `forwarded`, so a test that is done cancels it (`cancelForwarded`): it must not outlive the rig holding its workspace.
                        let work = Task { try await Task.sleep(for: .seconds(3600)) }
                        forwarded.withLock { $0.append(work) }
                        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                        return RawResponse(result: .success(Data("{}".utf8)))
                    }
                default:
                    return RawResponse(result: .failure(JSONRPCError(code: JSONRPCError.methodNotFoundCode, message: "no handler")))
                }
            } catch {
                return RawResponse(result: .failure(JSONRPCError(code: -32000, message: error.localizedDescription)))
            }
        }
    }

    /// The root as the file system names it (`/private/var/...`), which is what the daemon puts in a prompt.
    var realRoot: String { realpath(root.path, nil).map { String(cString: $0) } ?? root.path }

    func write(_ name: String, _ text: String) throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
    func read(_ name: String) -> String? { try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8) }
    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }
    func authors(_ name: String) -> [Author] { ws.ledger.files[name]?.edits.map(\.author) ?? [] }

    /// The laptop's pending permission card, if any.
    var laptopCard: PermissionBlock? {
        for case .permission(let p) in laptopSession.transcript.blocks where p.state == .pending { return p }
        return nil
    }

    func shutdown() async {
        await transport.exit(status: 0, stderr: "")  // a scripted transport ends only when told to
        await agent.stop()
        owner.closed()
        await clientRPC?.close()
    }
}

@MainActor @Suite(.serialized) struct HostACPFilesTests {
    @Test func attachedReadGoesThroughTheWorkspaceBuffer() async throws {
        try await Rig.with(attached: true) { rig in
            try rig.write("a.txt", "one\ntwo\n")
            await rig.ws.open("a.txt")
            let doc = try #require(rig.ws.document("a.txt"))
            _ = doc.buffer.replace(0..<3, with: "ONE")
            #expect(doc.isDirty)
            let text = try await rig.files.readTextFile(path: rig.root.appendingPathComponent("a.txt").path, line: nil, limit: nil)
            #expect(text == "ONE\ntwo\n", "the agent must see the unsaved buffer")
            #expect(try await rig.files.readTextFile(path: "a.txt", line: 2, limit: 1) == "two\n")
            #expect(rig.readCalls.withLock { $0 } == 2)
            #expect(rig.read("a.txt") == "one\ntwo\n", "the disk is untouched")
            #expect(rig.log.entries().isEmpty)
            // A refusal of the Mac's own is the agent's error, not a reason to read the server's disk.
            await #expect(throws: (any Error).self) { _ = try await rig.files.readTextFile(path: "../outside.txt", line: nil, limit: nil) }
        }
    }

    @Test func attachedProtectedWriteAsksOnTheLaptop() async throws {
        try await Rig.with(attached: true) { rig in
            let files = rig.files
            let task = Task { try await files.writeTextFile(path: ".env", content: "SECRET=2\n") }
            #expect(await until { rig.laptopCard != nil })
            let card = try #require(rig.laptopCard)
            #expect(!rig.exists(".env"), "written before the Mac approved")
            #expect(rig.agent.pending.isEmpty, "the Mac's own prompt is not one of the daemon's")
            await rig.ws.answerPermission(session: rig.laptopSession.id, requestID: card.requestID, allow: true)
            try await task.value
            #expect(rig.read(".env") == "SECRET=2\n")
            #expect(rig.authors(".env") == [.session(rig.laptopSession.id)])
            #expect(rig.log.entries().isEmpty, "an attached write is not a while-away write")
            #expect(rig.writeCalls.withLock { $0 } == 1)
        }
    }

    @Test func detachedWriteLandsOnDiskAndIsLogged() async throws {
        try await Rig.with(attached: false) { rig in
            try rig.write("a.txt", "old\n")
            try await rig.files.writeTextFile(path: "a.txt", content: "new\n")
            try await rig.files.writeTextFile(path: "deep/er/n.txt", content: "fresh\n")
            #expect(rig.read("a.txt") == "new\n")
            #expect(rig.read("deep/er/n.txt") == "fresh\n")
            #expect(rig.writeCalls.withLock { $0 } == 0, "nobody to ask")
            let entries = rig.log.entries()
            #expect(entries.count == 2)
            let first = try #require(entries.first)
            #expect(first.sessionID == rig.laptopSession.id && first.path == "a.txt")
            #expect(first.beforeSHA256 == WhileAwayEntry.hash("old\n") && first.afterSHA256 == WhileAwayEntry.hash("new\n"))
            #expect(first.before == "old\n" && first.after == "new\n")
            #expect(entries[1].path == "deep/er/n.txt" && entries[1].beforeSHA256 == nil && entries[1].before == nil && entries[1].after == "fresh\n")
            let attributes = try FileManager.default.attributesOfItem(atPath: rig.log.file.path)
            #expect((attributes[.posixPermissions] as? Int) == 0o600)
            // The Mac comes back and takes them in: each is the session's edit.
            rig.ws.importWhileAway(entries)
            await rig.ws.settle()
            #expect(rig.authors("a.txt") == [.session(rig.laptopSession.id)])
            #expect(rig.authors("deep/er/n.txt") == [.session(rig.laptopSession.id)])
        }
    }

    @Test func detachedReadServesTheDiskWithinTheLimit() async throws {
        try await Rig.with(attached: false) { rig in
            try rig.write("a.txt", "a\nb\nc\nd\n")
            #expect(try await rig.files.readTextFile(path: "a.txt", line: 2, limit: 2) == "b\nc\n")
            await #expect(throws: (any Error).self) { _ = try await rig.files.readTextFile(path: "missing.txt", line: nil, limit: nil) }
            let big = rig.root.appendingPathComponent("big.txt")
            FileManager.default.createFile(atPath: big.path, contents: nil)
            let handle = try FileHandle(forWritingTo: big)
            try handle.truncate(atOffset: UInt64(Workspace.acpReadLimit + 1))
            try handle.close()
            await #expect(throws: (any Error).self) { _ = try await rig.files.readTextFile(path: "big.txt", line: nil, limit: nil) }
            try rig.write("bin.dat", "x")
            try Data([0xFF, 0xFE, 0x00]).write(to: rig.root.appendingPathComponent("bin.dat"))
            await #expect(throws: (any Error).self) { _ = try await rig.files.readTextFile(path: "bin.dat", line: nil, limit: nil) }
        }
    }

    @Test func detachedProtectedWriteWaitsForApproval() async throws {
        try await Rig.with(attached: false) { rig in
            let files = rig.files
            let task = Task { try await files.writeTextFile(path: ".git/hooks/pre-commit", content: "#!/bin/sh\nexit 0\n") }
            #expect(await until { rig.agent.pending.count == 1 })
            #expect(!rig.exists(".git/hooks/pre-commit"), "written before anyone approved")
            // The prompt is the agent's kind of prompt: a controlRequest `canUseTool` named acp-fs-h1, which a Mac attaching later gets.
            let pending = try #require(rig.agent.pending.first)
            guard case .message(.controlRequest(let request)) = try WireCoding.decodeEvent(pending),
                  case .canUseTool(let tool, let input, _, _, _) = request.kind else { Issue.record("not a canUseTool request"); return }
            #expect(request.requestID == "acp-fs-h1" && tool == "Write")
            #expect(input["file_path"]?.stringValue == rig.realRoot + "/.git/hooks/pre-commit", "\(String(describing: input["file_path"])) vs \(rig.root.path)")
            #expect(input["content_preview"]?.stringValue == "#!/bin/sh\nexit 0\n")
            #expect(rig.log.entries().isEmpty)
            // Allow: the write lands, once, and the answer never reaches the agent (it did not ask).
            try await rig.agent.send(.allow(requestID: "acp-fs-h1", updatedInput: .object([:])))
            try await task.value
            #expect(rig.read(".git/hooks/pre-commit") == "#!/bin/sh\nexit 0\n")
            #expect(rig.log.entries().count == 1 && rig.agent.pending.isEmpty)
            try await rig.agent.send(.allow(requestID: "acp-fs-h1", updatedInput: .object([:])))  // a retry after a reconnect
            #expect(await rig.transport.sent.isEmpty, "an approval of the daemon's own question went to the agent")
            // Deny: nothing is written or logged.
            let denied = Task { try await files.writeTextFile(path: ".env", content: "SECRET=1\n") }
            #expect(await until { rig.agent.pending.count == 1 })
            try await rig.agent.send(.deny(requestID: "acp-fs-h2", message: "no"))
            await #expect(throws: (any Error).self) { try await denied.value }
            #expect(!rig.exists(".env") && rig.log.entries().count == 1)
        }
    }

    /// D4: the prompts a session holds are capped in bytes too (they all travel in one `agent.attach` reply): one that would pass the
    /// cap is denied at once and shows nothing, like one past the count.
    @Test func approvalsPastTheByteCapAreDenied() async throws {
        try await Rig.with(attached: false) { rig in
            let big = String(repeating: "x", count: HostAgentSession.maxPendingBytes / 2 + 1)
            func request(_ n: Int) -> ControlRequest {
                ControlRequest(requestID: "bytes-\(n)", kind: .canUseTool(toolName: "Write", input: .object(["content": .string(big)]),
                                                                        description: "", toolUseID: nil, suggestions: []))
            }
            let agent = rig.agent
            let first = Task { await agent.askApproval(request(1)) }
            #expect(await until { agent.pending.count == 1 })
            let started = ContinuousClock.now
            #expect(await agent.askApproval(request(2)) == false, "a prompt past the byte cap was admitted")
            #expect(started.duration(to: .now) < .seconds(5) && agent.pending.count == 1, "the denied prompt must not wait or show")
            try await agent.send(.deny(requestID: "bytes-1", message: "no"))
            #expect(await first.value == false)
        }
    }

    private func canUseTool(_ id: String, bytes: Int) -> ControlRequest {
        ControlRequest(requestID: id, kind: .canUseTool(toolName: "Write", input: .object(["content": .string(String(repeating: "x", count: bytes))]),
                                                        description: "", toolUseID: nil, suggestions: []))
    }

    /// A prompt whose encoded event is `total` bytes (the request content is padded to fit).
    private func canUseTool(_ id: String, totalBytes total: Int) throws -> ControlRequest {
        let base = canUseTool(id, bytes: 0)
        let size = try WireCoding.encode(ProcessEvent.message(.controlRequest(base))).count
        return canUseTool(id, bytes: total - size)
    }

    /// D4 wording: a prompt refused for the byte cap is told so (the waiting prompts are too large), not "too many". Both the agent's own
    /// prompts and the daemon's approval of a protected write say it.
    @Test func theByteCapDenialSaysThePromptsAreTooLarge() async throws {
        try await Rig.with(attached: false) { rig in
            // One waiting prompt that takes all but 50 bytes of the cap.
            await rig.transport.emit(.controlRequest(try canUseTool("big-1", totalBytes: HostAgentSession.maxPendingBytes - 50)))
            #expect(await until { rig.agent.pending.count == 1 })
            await rig.transport.emit(.controlRequest(canUseTool("small-2", bytes: 10)))
            var denial: OutboundMessage?
            for _ in 0 ..< 2000 where denial == nil {
                denial = await rig.transport.sent.first { if case .deny(let id, _) = $0 { id == "small-2" } else { false } }
                if denial == nil { try await Task.sleep(for: .milliseconds(5)) }
            }
            guard case .deny(_, let message)? = denial else { Issue.record("no denial reached the agent"); return }
            #expect(message == HostAgentSession.tooLargePromptsMessage, "told: \(message)")
            #expect(rig.agent.pending.count == 1)
            // The daemon's own approval of a protected write, refused for the same reason, fails with the same words.
            do {
                try await rig.files.writeTextFile(path: ".env", content: "A=1\n")
                Issue.record("the write was allowed")
            } catch {
                #expect(error.localizedDescription == HostAgentSession.tooLargePromptsMessage, "told: \(error.localizedDescription)")
            }
            #expect(!rig.exists(".env"))
        }
    }

    /// A prompt that is dropped while its asker waits (replaced by a refused ask under the same id, or cancelled by the agent) wakes
    /// the asker as denied: it does not wait for the session to end.
    @Test func aDroppedApprovalWakesItsWaiter() async throws {
        try await Rig.with(attached: false) { rig in
            let agent = rig.agent
            func ask(_ id: String) -> ControlRequest {
                ControlRequest(requestID: id, kind: .canUseTool(toolName: "Write", input: .object([:]), description: "", toolUseID: nil, suggestions: []))
            }
            // Replaced: the same id is asked again, and the second ask is refused (past the byte cap).
            let answered = Locked<[String: Bool]>([:])
            let first = Task { let r = await agent.askApproval(ask("dup")); answered.withLock { $0["dup"] = r } }
            #expect(await until { agent.pending.count == 1 })
            #expect(await agent.askApproval(canUseTool("dup", bytes: HostAgentSession.maxPendingBytes + 1)) == false)
            #expect(await eventually { answered.withLock { $0["dup"] } == false }, "the replaced waiter was never woken")
            _ = first
            // Cancelled by the agent's own cancel for that id.
            let second = Task { let r = await agent.askApproval(ask("gone")); answered.withLock { $0["gone"] = r } }
            #expect(await until { agent.pending.count == 1 })
            await rig.transport.emit(.controlCancel(requestID: "gone"))
            #expect(await eventually { answered.withLock { $0["gone"] } == false }, "the cancelled waiter was never woken")
            _ = second
        }
    }

    /// D4: a forwarded write larger than the Mac reads back is refused (nothing reaches the Mac, the disk or the log).
    @Test func aWriteLargerThanTheReadLimitIsRefused() async throws {
        try await Rig.with(attached: true) { rig in
            await #expect(throws: (any Error).self) {
                try await rig.files.writeTextFile(path: "big.txt", content: String(repeating: "a", count: Workspace.acpReadLimit + 1))
            }
            #expect(rig.writeCalls.withLock { $0 } == 0 && !rig.exists("big.txt") && rig.log.entries().isEmpty)
        }
    }

    @Test func protectedApprovalsCountTowardThePendingCap() async throws {
        try await Rig.with(attached: false) { rig in
            let files = rig.files
            var tasks: [Task<Bool, Never>] = []
            for i in 0 ..< HostAgentSession.maxPendingPrompts {
                tasks.append(Task {
                    do { try await files.writeTextFile(path: ".env.\(i)", content: "x"); return false } catch { return true }
                })
            }
            #expect(await until { rig.agent.pending.count == HostAgentSession.maxPendingPrompts })
            // One more is refused at once and shown to nobody.
            await #expect(throws: (any Error).self) { try await files.writeTextFile(path: ".env.over", content: "x") }
            #expect(rig.agent.pending.count == HostAgentSession.maxPendingPrompts && !rig.exists(".env.over"))
            // The session ending releases every waiter as denied.
            await rig.transport.exit(status: 0, stderr: "")
            for task in tasks { #expect(await task.value, "a pending write is denied when the session ends") }
            #expect(rig.log.entries().isEmpty)
        }
    }

    @Test func forwardFailureFallsBackOnceAndLedgerDedupes() async throws {
        try await Rig.with(attached: true) { rig in
            try rig.write("a.txt", "old\n")
            // The Mac applies the write, then its answer is lost: the daemon serves the request from its disk, once.
            rig.writeBehavior.withLock { $0 = .applyThenBusy }
            try await rig.files.writeTextFile(path: "a.txt", content: "new\n")
            #expect(rig.writeCalls.withLock { $0 } == 1, "the request was sent again")
            #expect(rig.read("a.txt") == "new\n")
            let entries = rig.log.entries()
            #expect(entries.count == 1, "one write, one entry")
            #expect(entries.first?.afterForward == true, "the Mac may have run it: its entry is matched against what the Mac applied")
            #expect(rig.authors("a.txt") == [.session(rig.laptopSession.id)], "the Mac recorded it when it applied it")
            // The Mac attaches again and imports the log: the write is not in its ledger twice.
            rig.ws.importWhileAway(entries)
            await rig.ws.settle()
            #expect(rig.authors("a.txt") == [.session(rig.laptopSession.id)], "recorded twice")
            rig.ws.importWhileAway(entries)
            await rig.ws.settle()
            #expect(rig.authors("a.txt") == [.session(rig.laptopSession.id)], "recorded twice on a second import")
            // Which failures are the link's, and which the Mac's decision.
            for error in [JSONRPCError.connectionClosed, .timedOut, .queueFull,
                          JSONRPCError(code: HostRPC.ErrorCode.clientBusy.rawValue, message: "busy"),
                          JSONRPCError(code: HostRPC.ErrorCode.clientUnavailable.rawValue, message: "reconnecting"),
                          JSONRPCError(code: JSONRPCError.methodNotFoundCode, message: "no handler")] {
                #expect(HostACPFiles.isLinkFailure(error), "\(error)")
            }
            #expect(!HostACPFiles.isLinkFailure(JSONRPCError(code: -32000, message: "denied")))
        }
    }

    /// D3: a Mac that is attached but at its request limit is asked again, not bypassed: the write reaches its ledger and the
    /// daemon's disk and while-away log stay out of it.
    @Test func aBusyMacIsRetriedInsteadOfBypassed() async throws {
        try await Rig.with(attached: true) { rig in
            rig.writeBehavior.withLock { $0 = .busy(3) }
            try await rig.files.writeTextFile(path: "a.txt", content: "new\n")
            #expect(rig.writeCalls.withLock { $0 } == 4, "three busy answers, then the Mac took it")
            #expect(rig.read("a.txt") == "new\n")
            #expect(rig.log.entries().isEmpty, "the daemon wrote around an attached Mac")
            #expect(rig.authors("a.txt") == [.session(rig.laptopSession.id)])
        }
    }

    /// D3: ... until the forward timeout; then the daemon serves it, once, as for any link failure.
    @Test func aMacBusyForTheWholeTimeoutIsServedFromTheDisk() async throws {
        try await Rig.with(attached: true, timeout: .milliseconds(400)) { rig in
            rig.writeBehavior.withLock { $0 = .busy(1_000_000) }
            try await rig.files.writeTextFile(path: "a.txt", content: "new\n")
            #expect(rig.writeCalls.withLock { $0 } > 1, "never retried")
            #expect(rig.read("a.txt") == "new\n")
            #expect(rig.log.entries().count == 1)
            #expect(rig.log.entries().first?.afterForward == nil, "a Mac that only said busy did not run the write")
        }
    }

    /// C1 (daemon half): a Mac that is reconnecting answers `clientUnavailable`; the daemon writes at once, logs it, and the
    /// Mac imports it when it is back.
    @Test func aReconnectingMacIsServedFromTheDiskAtOnce() async throws {
        try await Rig.with(attached: true) { rig in
            rig.writeBehavior.withLock { $0 = .unavailable }
            let started = ContinuousClock.now
            try await rig.files.writeTextFile(path: "a.txt", content: "new\n")
            #expect(started.duration(to: .now) < .seconds(5))
            #expect(rig.writeCalls.withLock { $0 } == 1, "a link failure is not retried")
            #expect(rig.read("a.txt") == "new\n")
            let entries = rig.log.entries()
            #expect(entries.count == 1 && entries[0].afterForward == nil, "a Mac that said it cannot serve now did not run the write")
        }
    }

    /// Line 158: a request that never left (the link to the Mac was closed before it was written) did nothing on the Mac: its while-away
    /// entry is not `afterForward`, so it can never consume a stale forwarded key and lose a genuine rewrite.
    @Test func aRequestThatNeverLeftIsNotAfterForward() async throws {
        try await Rig.with(attached: true) { rig in
            await rig.closeLinkToTheMac()
            try await rig.files.writeTextFile(path: "a.txt", content: "new\n")
            #expect(rig.writeCalls.withLock { $0 } == 0, "the Mac saw a request")
            #expect(rig.read("a.txt") == "new\n")
            let entries = rig.log.entries()
            #expect(entries.count == 1 && entries[0].afterForward == nil, "a write the Mac never saw was marked as maybe applied there")
        }
    }

    /// A request a takeover cancelled mid-flight may have run on the Mac that lost the root: when the request sent again then fails with
    /// an answer that says nothing of it, the daemon's own write is still `afterForward`.
    @Test func aRequestCancelledByATakeoverMayHaveRunWhateverTheRetryAnswers() async throws {
        try await Rig.with(attached: true) { rig in
            rig.writeBehavior.withLock { $0 = .hold }
            let files = rig.files
            let task = Task { try await files.writeTextFile(path: "a.txt", content: "new\n") }
            #expect(await until { rig.writeCalls.withLock { $0 } == 1 })  // the first request is in flight at the Mac
            rig.writeBehavior.withLock { $0 = .unavailable }  // the request sent again is refused as "cannot serve now"
            rig.owner.cancelClientRequests(root: rig.root.path)
            try await task.value
            rig.cancelForwarded()  // the held request on the Mac ends with the test
            let entries = rig.log.entries()
            #expect(rig.writeCalls.withLock { $0 } == 2, "the request was not sent again after the takeover cancelled it")
            #expect(entries.count == 1 && entries[0].afterForward == true, "the cancelled request may have run: \(entries.map(\.afterForward))")
        }
    }

    /// N1: a takeover cancel that comes before the request was queued for writing (it waited for room) says so, so the reroute does not
    /// count it as maybe run on the Mac that lost the root.
    @Test func aTakeoverCancelBeforeTheRequestWasQueuedSaysSo() async throws {
        let pair = await BlobPair.make()
        let connection = HostConnection(token: 9, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
        // No room for any message: the request waits to be queued.
        let rpc = JSONRPCConnection(channel: await pair.b.open(Handshake.controlChannel), maxQueuedMessages: 0)
        connection.bind(rpc: rpc, drain: {})
        let done = Locked(false)
        let task = Task { () -> JSONRPCError? in
            defer { done.withLock { $0 = true } }
            do {
                let _: HostRPC.Empty = try await connection.request(.acpFsWrite, HostRPC.AcpFsWriteParams(sessionID: UUID(), path: "a", content: "b"),
                                                                    timeout: .seconds(20), root: "/p")
                return nil
            } catch { return error as? JSONRPCError }
        }
        while !done.withLock({ $0 }) {  // cancels as soon as the request is registered
            connection.cancelClientRequests(root: "/p")
            await Task.yield()
        }
        let error = try #require(await task.value)
        #expect(HostConnection.isTakeoverCancel(error) && HostConnection.isUnsentTakeoverCancel(error), "\(error)")
        await rpc.close()
    }

    @Test func anAnswerOfTheMacsOwnIsNotRetriedOnTheDisk() async throws {
        try await Rig.with(attached: true) { rig in
            rig.writeBehavior.withLock { $0 = .refuse }
            await #expect(throws: (any Error).self) { try await rig.files.writeTextFile(path: "a.txt", content: "new\n") }
            #expect(!rig.exists("a.txt") && rig.log.entries().isEmpty && rig.writeCalls.withLock { $0 } == 1)
        }
    }

    @Test func aRequestThatTimesOutFallsBackToTheDisk() async throws {
        try await Rig.with(attached: true, timeout: .milliseconds(200)) { rig in
            // A protected write the Mac never answers (no one approves): after the timeout the daemon asks for itself.
            let files = rig.files
            let task = Task { try await files.writeTextFile(path: ".env", content: "S=1\n") }
            #expect(await until { rig.agent.pending.count == 1 && rig.laptopCard != nil })
            // Both cards are alive at once, under different ids (the daemon's carry an `h`), so an answer reaches only its own waiter.
            let stale = try #require(rig.laptopCard)
            #expect(stale.requestID == "acp-fs-1" && stale.requestID != "acp-fs-h1")
            try await rig.agent.send(.allow(requestID: "acp-fs-h1", updatedInput: .object([:])))
            try await task.value
            #expect(rig.read(".env") == "S=1\n" && rig.log.entries().count == 1 && rig.writeCalls.withLock { $0 } == 1)
            #expect(rig.laptopCard?.requestID == "acp-fs-1", "the daemon's answer must not resolve the Mac's waiter")
            await rig.ws.answerPermission(session: rig.laptopSession.id, requestID: "acp-fs-1", allow: false)
        }
    }

    @Test func aStaleApprovalAfterTheTimeoutWritesNothing() async throws {
        try await Rig.with(attached: true, timeout: .milliseconds(200)) { rig in
            let files = rig.files
            let first = Task { try await files.writeTextFile(path: ".env", content: "C1\n") }
            #expect(await until { rig.agent.pending.count == 1 && rig.laptopCard != nil })
            let stale = try #require(rig.laptopCard)
            // The daemon gave up on the forward and sent `$/cancelRequest`: the Mac's handler is cancelled and withdraws its card.
            rig.cancelForwarded()
            #expect(await until { rig.laptopCard == nil })
            try await rig.agent.send(.allow(requestID: "acp-fs-h1", updatedInput: .object([:])))
            try await first.value
            // The agent writes again (C2), approved on the daemon the same way.
            let second = Task { try await files.writeTextFile(path: ".env", content: "C2\n") }
            #expect(await until { rig.agent.pending.count == 1 })
            try await rig.agent.send(.allow(requestID: "acp-fs-h2", updatedInput: .object([:])))
            try await second.value
            // A late click on the stale card changes nothing.
            await rig.ws.answerPermission(session: rig.laptopSession.id, requestID: stale.requestID, allow: true)
            for _ in 0 ..< 50 { await Task.yield() }
            #expect(rig.read(".env") == "C2\n", "a stale approval wrote C1 over C2")
            #expect(rig.authors(".env").isEmpty, "the Mac's ledger holds a stale record")
            rig.cancelForwarded()
        }
    }

    @Test func pathEscapeRefusedDetached() async throws {
        try await Rig.with(attached: false) { rig in
            let outside = rig.dir.url.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try "secret\n".write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(at: rig.root.appendingPathComponent("link"), withDestinationURL: outside)
            for path in ["../x.txt", "../outside/y.txt", "link/z.txt", outside.appendingPathComponent("w.txt").path, "/etc/alloy-test-never"] {
                await #expect(throws: (any Error).self) { try await rig.files.writeTextFile(path: path, content: "bad") }
            }
            for path in ["../outside/secret.txt", "link/secret.txt", outside.appendingPathComponent("secret.txt").path] {
                await #expect(throws: (any Error).self) { _ = try await rig.files.readTextFile(path: path, line: nil, limit: nil) }
            }
            let fm = FileManager.default
            for name in ["x.txt", "y.txt", "z.txt", "w.txt"] {
                #expect(!fm.fileExists(atPath: outside.appendingPathComponent(name).path))
                #expect(!fm.fileExists(atPath: rig.dir.url.appendingPathComponent(name).path))
            }
            #expect(rig.log.entries().isEmpty && rig.agent.pending.isEmpty)
        }
    }

    @Test func whileAwayLogIsCappedAndKeepsHashes() async throws {
        let dir = TempDir("away-log", resolveSymlinks: true)
        let cap = 3500
        let log = WhileAwayLog(directory: dir.url.appendingPathComponent("s"), cap: cap)
        let session = UUID()
        func entry(_ i: Int) -> WhileAwayEntry {
            let before = String(repeating: "b\(i)", count: 200), after = String(repeating: "a\(i)", count: 200)
            return WhileAwayEntry(sessionID: session, path: "f\(i).txt", date: Date(timeIntervalSince1970: Double(i)),
                                  beforeSHA256: WhileAwayEntry.hash(before), afterSHA256: WhileAwayEntry.hash(after), before: before, after: after)
        }
        func fileSize() -> Int { ((try? FileManager.default.attributesOfItem(atPath: log.file.path)[.size]) as? Int) ?? 0 }
        for i in 0 ..< 4 { try log.append(entry(i)) }
        var entries = log.entries()
        #expect(entries.count == 4 && fileSize() <= cap)
        #expect(entries[0].before != nil && entries[0].after != nil, "an entry that fits keeps its texts")
        let last = try #require(entries.last)
        #expect(last.before == nil && last.after == nil, "past the cap the texts go")
        #expect(last.beforeSHA256 == entry(3).beforeSHA256 && last.afterSHA256 == entry(3).afterSHA256, "the hashes stay")
        // Many more: the file stays under the cap; what no longer fits is refused, never an older entry dropped (a position the
        // Mac read must stay a position).
        var refused = 0
        for i in 4 ..< 120 {
            do { try log.append(entry(i)) } catch is WhileAwayLog.Full { refused += 1 }
            #expect(fileSize() <= cap)
        }
        entries = log.entries()
        #expect(refused > 0 && entries.count == 120 - refused && fileSize() <= cap)
        #expect(entries.first?.path == "f0.txt" && entries.first?.before != nil, "the oldest entry is untouched")
        #expect(entries.dropFirst(4).allSatisfy { $0.before == nil && $0.after == nil && !$0.afterSHA256.isEmpty })
        // The Mac clears what it imported; the log has room again, and what is appended after stays after.
        try log.clear(through: 2)
        #expect(log.entries().map(\.path) == entries.dropFirst(2).map(\.path))
        try log.append(entry(500))
        #expect(log.entries().last?.path == "f500.txt" && log.entries().count == entries.count - 1)
        let attributes = try FileManager.default.attributesOfItem(atPath: log.file.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
    }

    @Test func textsLeaveRoomForHashes() async throws {
        let dir = TempDir("away-log3", resolveSymlinks: true)
        let log = WhileAwayLog(directory: dir.url.appendingPathComponent("s"), cap: 6000, reserve: 2000)
        func entry(_ i: Int) -> WhileAwayEntry {
            let before = String(repeating: "b\(i)", count: 200), after = String(repeating: "a\(i)", count: 200)
            return WhileAwayEntry(sessionID: UUID(), path: "f\(i).txt", date: Date(), beforeSHA256: WhileAwayEntry.hash(before),
                                  afterSHA256: WhileAwayEntry.hash(after), before: before, after: after)
        }
        func fileSize() -> Int { ((try? FileManager.default.attributesOfItem(atPath: log.file.path)[.size]) as? Int) ?? 0 }
        var refusedAt: Int?
        for i in 0 ..< 40 {
            do { try log.append(entry(i)) } catch is WhileAwayLog.Full { refusedAt = refusedAt ?? i }
            #expect(fileSize() <= 6000)
        }
        let entries = log.entries()
        let withTexts = entries.prefix { $0.after != nil }.count
        #expect(withTexts >= 2 && withTexts <= 4, "texts stop at cap - reserve")
        #expect(entries.dropFirst(withTexts).allSatisfy { $0.after == nil && $0.before == nil })
        // The reserve held hash-only entries: they kept arriving well past where the texts stopped, up to the cap.
        #expect(entries.count - withTexts >= 4, "no room was left for hashes")
        #expect(refusedAt != nil && fileSize() > 6000 - 500, "Full is the last resort, at the cap")
    }

    @Test func aTornLineNeverFusesWithTheNextEntry() async throws {
        let dir = TempDir("away-log4", resolveSymlinks: true)
        let log = WhileAwayLog(directory: dir.url.appendingPathComponent("s"))
        func entry(_ name: String) -> WhileAwayEntry {
            WhileAwayEntry(sessionID: UUID(), path: name, date: Date(), beforeSHA256: nil, afterSHA256: WhileAwayEntry.hash(name))
        }
        try log.append(entry("one.txt"))
        let handle = try FileHandle(forWritingTo: log.file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"sessionID":"torn"#.utf8))  // a crash mid-append
        try handle.close()
        try log.append(entry("two.txt"))
        #expect(log.entries().map(\.path) == ["one.txt", "two.txt"])
        try log.clear(through: 1)
        #expect(log.entries().map(\.path) == ["two.txt"])
    }

    @Test func whileAwayLogBoundsWhatOneEntryAndOneAnswerCarry() async throws {
        let dir = TempDir("away-log2", resolveSymlinks: true)
        let log = WhileAwayLog(directory: dir.url.appendingPathComponent("s"))
        let session = UUID()
        let huge = String(repeating: "x", count: WhileAwayLog.textLimit + 1)
        try log.append(WhileAwayEntry(sessionID: session, path: "huge.txt", date: Date(), beforeSHA256: nil,
                                      afterSHA256: WhileAwayEntry.hash(huge), before: nil, after: huge))
        let small = String(repeating: "y", count: 1000)
        for i in 0 ..< 5 {
            try log.append(WhileAwayEntry(sessionID: session, path: "s\(i).txt", date: Date(), beforeSHA256: nil,
                                          afterSHA256: WhileAwayEntry.hash(small), before: nil, after: small))
        }
        let all = log.entries()
        #expect(all.count == 6 && all[0].after == nil && all[0].afterSHA256 == WhileAwayEntry.hash(huge), "a text over the limit is left to its hash")
        // One answer holds what fits its byte budget (at least one entry); the Mac clears what it took and asks again.
        var imported: [String] = []
        while true {
            let batch = log.entries(maxBytes: 2500)
            if batch.isEmpty { break }
            #expect(batch.count <= 2)
            imported += batch.map(\.path)
            try log.clear(through: batch.count)
        }
        #expect(imported == ["huge.txt", "s0.txt", "s1.txt", "s2.txt", "s3.txt", "s4.txt"])
    }

    /// NB4: a Mac that cannot clear yet (its ledger cannot be written while it is read-only) pages on past what it took (`after`), counting
    /// entries as the clear does (a torn line is not one), and the log is unchanged until it clears.
    @Test func whileAwayLogPagesPastWhatTheCallerTook() async throws {
        let dir = TempDir("away-log3", resolveSymlinks: true)
        let log = WhileAwayLog(directory: dir.url.appendingPathComponent("s"))
        func entry(_ name: String) -> WhileAwayEntry {
            WhileAwayEntry(sessionID: UUID(), path: name, date: Date(), beforeSHA256: nil, afterSHA256: WhileAwayEntry.hash(name))
        }
        try log.append(entry("a.txt"))
        try log.append(entry("b.txt"))
        // A torn line between two entries: not an entry, for the cursor as for the clear.
        let handle = try FileHandle(forWritingTo: log.file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"sessionID":"#.utf8))
        try handle.close()
        try log.append(entry("c.txt"))
        var taken: [String] = []
        for _ in 0 ..< 10 {  // bounded: a log that ignored the cursor would serve its first page forever
            let page = log.entries(after: taken.count, maxBytes: 1)
            if page.isEmpty { break }
            #expect(page.count == 1)
            taken += page.map(\.path)
        }
        #expect(taken == ["a.txt", "b.txt", "c.txt"])
        #expect(log.entries(after: 1).map(\.path) == ["b.txt", "c.txt"])
        #expect(log.entries(after: 3).isEmpty && log.entries(after: 99).isEmpty)
        #expect(log.entries().map(\.path) == ["a.txt", "b.txt", "c.txt"], "paging cleared nothing")
        try log.clear(through: taken.count)
        #expect(log.entries().isEmpty)
    }

    /// A2: entries with texts, texts dropped and a torn line, paged by a cursor that skips without decoding the texts: the same entries
    /// come back as from one read, and a clear through what was taken leaves exactly the rest.
    @Test func whileAwayLogPagesEntriesWithTextsAndSkipsThemByShape() async throws {
        let dir = TempDir("away-log4", resolveSymlinks: true)
        let log = WhileAwayLog(directory: dir.url.appendingPathComponent("s"))
        let big = String(repeating: "let x = 1 // \u{e9}\"quoted\"\n", count: 400)
        func entry(_ name: String, texts: Bool) -> WhileAwayEntry {
            WhileAwayEntry(sessionID: UUID(), path: name, date: Date(timeIntervalSince1970: 1_700_000_000), beforeSHA256: texts ? "b" : nil,
                           afterSHA256: WhileAwayEntry.hash(name), before: texts ? big : nil, after: texts ? big + name : nil, toolUseID: texts ? "t" : nil)
        }
        try log.append(entry("a", texts: true))
        try log.append(entry("b", texts: false))
        let handle = try FileHandle(forWritingTo: log.file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"sessionID":"x","path":"torn","before":""#.utf8))
        try handle.close()
        try log.append(entry("c", texts: true))
        try log.append(entry("d", texts: true))
        let all = log.entries()
        #expect(all.map(\.path) == ["a", "b", "c", "d"])
        #expect(all[0].after == big + "a" && all[2].before == big && all[1].before == nil)
        var taken: [WhileAwayEntry] = []
        for _ in 0 ..< 10 {
            let page = log.entries(after: taken.count, maxBytes: 1)
            if page.isEmpty { break }
            taken += page
        }
        #expect(taken == all, "a cursor past entries with texts returns what one read does")
        #expect(log.entries(after: 2).map(\.path) == ["c", "d"])
        try log.clear(through: 3)
        #expect(log.entries().map(\.path) == ["d"])
    }
}
