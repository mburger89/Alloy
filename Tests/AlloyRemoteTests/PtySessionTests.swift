import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyRPC
import AlloyTerminal
import AlloyTestSupport
import Foundation
import MetalUITerminal
import Testing

/// `PtySession` against a scripted pty: input back-pressure, the bounded drain at exit, and the stream's end hook.
@Suite(.serialized) final class PtySessionTests {
    private let markerDir = TempDir("ptysession-marker")
    private let previousMarker = Idle.markerOverride

    init() { Idle.markerOverride = markerDir.file("idle") }
    deinit { Idle.markerOverride = previousMarker }

    private func make(_ pty: ScriptedPty) -> (StreamRegistry, HostStream, PtySession) {
        let registry = StreamRegistry()
        let stream = registry.create(kind: .pty, root: markerDir.url.path, ringCap: 64 << 10)
        return (registry, stream, PtySession(pty: pty, stream: stream, paneID: UUID()))
    }

    @Test func inputHandsOneFrameAtATimeToThePty() async throws {
        let pty = ScriptedPty()
        pty.holdsWrites = true  // a child that does not read
        let (_, stream, session) = make(pty)
        session.start()
        let input = try #require(stream.onInput)
        let done = Locked(0)
        let first = Task { await input(Data("abc".utf8)); done.withLock { $0 += 1 } }
        #expect(await eventually { pty.written == Array("abc".utf8) })
        try await Task.sleep(for: .milliseconds(150))
        // The handler has not returned, so the channel's next frame is not taken (its credit not returned).
        #expect(done.withLock { $0 } == 0, "input returned before the pty accepted the bytes")
        #expect(pty.heldWrites == 1)
        pty.completeWrites()
        await first.value
        #expect(done.withLock { $0 } == 1)

        // A frame waiting on a child that never reads is released when the pty closes (the kill path): nothing hangs.
        let second = Task { await input(Data("d".utf8)); done.withLock { $0 += 1 } }
        #expect(await eventually { pty.heldWrites == 1 })
        pty.close()
        #expect(await eventually { done.withLock { $0 } == 2 }, "a pending write was never completed after close")
        _ = second
        // The child ends: the session notices on its own and ends the stream.
        pty.finish(.exited(0))
        #expect(await eventually { stream.hasEnded })
    }

    @Test func aReattachDuringAStallLeavesOneFrameInThePty() async throws {
        let pty = ScriptedPty()
        pty.holdsWrites = true
        let (_, stream, session) = make(pty)
        session.start()
        let input = try #require(stream.onInput)
        let doneA = Locked(false), doneB = Locked(false)
        // The first subscriber's frame is stuck in the pty (the child does not read); it is replaced by a new subscriber, whose
        // input loop calls the same handler with its next frame.
        let a = Task { await input(Data("A".utf8)); doneA.withLock { $0 = true } }
        #expect(await eventually { pty.heldWrites == 1 })
        a.cancel()  // the old subscriber's loop is cancelled; its frame is still the pty's
        let b = Task { await input(Data("B".utf8)); doneB.withLock { $0 = true } }
        try await Task.sleep(for: .milliseconds(150))
        #expect(pty.written == Array("A".utf8), "the new subscriber's frame went to the pty while the old one's was still stuck")
        #expect(pty.heldWrites == 1)
        pty.completeWrites()
        #expect(await eventually { doneA.withLock { $0 } && pty.written == Array("AB".utf8) })
        #expect(pty.heldWrites == 1, "B is the only frame in the pty now")
        pty.completeWrites()
        #expect(await eventually { doneB.withLock { $0 } })
        _ = b
        pty.finish(.exited(0))
        #expect(await eventually { stream.hasEnded })
    }

    @Test func drainAtExitStopsAtTheWakeupBudget() {
        let pty = ScriptedPty()
        pty.endless = true  // never returns 0 or -1, like a child that keeps the slave open and writes without end
        let (_, stream, session) = make(pty)
        session.finish(.exited(0))
        #expect(stream.hasEnded, "the end must not wait for a writer that never stops")
        #expect(pty.bytesReadWhileEndless == PtySession.wakeupBudget)
        #expect(pty.closed)
    }

    @Test func assigningOnEndToAnEndedStreamRunsItAtOnce() {
        let (_, stream, _) = make(ScriptedPty())
        let late = Locked(0), early = Locked(0)
        stream.onEnd = { early.withLock { $0 += 1 } }
        stream.end(status: 0, detail: "exited")
        #expect(early.withLock { $0 } == 1)
        stream.end(status: 0, detail: "again")
        #expect(early.withLock { $0 } == 1, "the hook runs once")
        stream.onEnd = { late.withLock { $0 += 1 } }
        #expect(late.withLock { $0 } == 1, "a hook assigned after the end never ran")
        stream.onEnd = { late.withLock { $0 += 1 } }
        #expect(late.withLock { $0 } == 2)
    }

    /// D1: PtyTable forgets a pty as soon as its stream leaves the registry (drop, end-ack or idle), not at the next `pty.start`.
    @Test func ptyTableIsPrunedWhenItsStreamIsDropped() {
        let registry = StreamRegistry()
        let service = PtyService(registry: registry, projects: Projects())
        func add() -> (HostStream, ScriptedPty) {
            let pty = ScriptedPty()
            let stream = registry.create(kind: .pty, root: markerDir.url.path, ringCap: 64 << 10)
            service.table.add(PtySession(pty: pty, stream: stream, paneID: UUID()), pruning: registry)
            return (stream, pty)
        }
        let (a, _) = add()
        let (b, _) = add()
        #expect(service.table.count == 2)
        a.end(status: 0, detail: "")
        registry.drop(a.id)
        #expect(service.table.count == 1)
        b.end(status: 0, detail: "")
        registry.dropEnded()
        #expect(service.table.count < 1)
    }

    /// D9: the input gate queues at most `maxWaiters` frames behind a stuck one; the rest are dropped, not queued.
    @Test func theInputGateBoundsItsWaiters() async {
        let gate = AsyncGate()
        let ran = Locked(0)
        let first = Task { await gate.run { ran.withLock { $0 += 1 }; try? await Task.sleep(for: .milliseconds(400)) } }
        #expect(await eventually { ran.withLock { $0 } == 1 })
        let others = (0 ..< AsyncGate.maxWaiters + 6).map { _ in Task { await gate.run { ran.withLock { $0 += 1 } } } }
        for task in others { await task.value }
        await first.value
        #expect(ran.withLock { $0 } == 1 + AsyncGate.maxWaiters, "the queue was not bounded")
    }

    /// A spawner whose shells are one scripted pty each (nothing real starts).
    private final class ScriptedSpawner: PtySpawner, @unchecked Sendable {
        private let lock = NSLock()
        private var made: [ScriptedPty] = []
        var ptys: [ScriptedPty] { lock.withLock { made } }
        func spawn(_ request: PtySpawnRequest) throws(PseudoTerminalError) -> any PtyHandle {
            let pty = ScriptedPty(processID: Int32(2000 + lock.withLock { made.count }))
            lock.withLock { made.append(pty) }
            return pty
        }
    }

    /// The start paths of the daemon in process: the services on a router, one Mac that owns `/proj`.
    private struct Starts {
        let router = RPCRouter()
        let registry = StreamRegistry()
        let projects = Projects(storeRoot: "/nowhere", drainDeadline: .milliseconds(400))
        let spawner = ScriptedSpawner()
        let agents: AgentService
        let connection: HostConnection
        let launch: TempDir

        init() async throws {
            launch = TempDir("starts-launch")
            registry.bind(to: projects)
            PtyService(registry: registry, projects: projects, spawner: spawner).register(on: router)
            agents = AgentService(projects: projects, streams: registry, launchFiles: HostLaunchFiles(home: launch.url))
            agents.register(on: router)
            let pair = await BlobPair.make()
            let identity = HostConnection.Identity(clientID: UUID(), clientName: "Mac")
            connection = HostConnection(token: 1, blobs: pair.storeB, blobChannel: pair.blobB, mux: pair.b)
            connection.identity = identity
            _ = try await projects.attach(root: "/proj", takeOver: true, identity: identity)
        }

        /// The error message of the request, nil when it succeeded.
        func call(_ method: String, _ params: some Encodable) async throws -> String? {
            let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":\#(String(decoding: try JSONEncoder().encode(params), as: UTF8.self))}"#.utf8)
            let response = await router.dispatch(connection, RawRequest(id: .number(1), method: method, body: body))
            if case .failure(let error) = response.result { return error.message }
            return nil
        }

        var ptyParams: HostRPC.PtyStartParams {
            HostRPC.PtyStartParams(root: "/proj", paneID: UUID(), executable: "/bin/sh", argv: ["sh"], cwd: "/proj", envOverrides: [:],
                                   cols: 80, rows: 24, scrollbackLines: 100)
        }
        var agentParams: HostRPC.AgentStartParams {
            let id = UUID()
            return HostRPC.AgentStartParams(root: "/proj", sessionID: id, backend: .claude(
                LaunchConfiguration(executable: URL(fileURLWithPath: "/nonexistent/claude"), projectDirectory: URL(fileURLWithPath: "/proj"),
                                    sessionID: id, resume: false), tools: AlloyToolsRequest(mcp: false, hooks: false)))
        }
    }

    /// D5: once the daemon is stopping, both start paths refuse (and start nothing); before it they do not.
    @Test func bothStartPathsRefuseOnceTheDaemonIsStopping() async throws {
        Daemon.resetStoppingForTests()
        defer { Daemon.resetStoppingForTests() }
        let starts = try await Starts()
        // The control: before the stop a shell starts, and the agent start gets as far as launching (and fails on its missing binary,
        // which is not the stopping refusal).
        #expect(try await starts.call("pty.start", starts.ptyParams) == nil)
        #expect(starts.spawner.ptys.count == 1)
        let before = try await starts.call("agent.start", starts.agentParams)
        #expect(before?.contains("stopping") != true, "the control start was refused as stopping: \(String(describing: before))")
        Daemon.markStopping()
        let pty = try await starts.call("pty.start", starts.ptyParams)
        #expect(pty?.contains("stopping") == true, "pty.start while stopping: \(String(describing: pty))")
        #expect(starts.spawner.ptys.count == 1, "a shell was spawned while the daemon was stopping")
        let agent = try await starts.call("agent.start", starts.agentParams)
        #expect(agent?.contains("stopping") == true, "agent.start while stopping: \(String(describing: agent))")
        #expect(starts.agents.sessionCount == 0)
        starts.spawner.ptys[0].finish(.exited(0))
    }

    /// A stop that lands after `pty.start`'s stopping check but before the shell is registered must not leave the shell running: the
    /// flag is taken under the same lock the hang-up sweep snapshots under.
    @Test func aPtyStartRacingTheHangUpSweepIsNotLeftRunning() async throws {
        Daemon.resetStoppingForTests()
        defer { PtyService.afterStoppingCheck.withLock { $0 = nil }; Daemon.resetStoppingForTests() }
        let starts = try await Starts()
        PtyService.afterStoppingCheck.withLock { $0 = { Daemon.markStopping(); PtySession.hangUpAll() } }
        let refused = try await starts.call("pty.start", starts.ptyParams)
        #expect(refused?.contains("stopping") == true, "the start that lost the race was accepted: \(String(describing: refused))")
        let pty = try #require(starts.spawner.ptys.first)
        #expect(pty.signals.contains(.hangup) && pty.closed, "its shell was never hung up")
        #expect(starts.registry.count < 1, "its stream was left in the registry")
        pty.finish(.exited(0))
    }
}
