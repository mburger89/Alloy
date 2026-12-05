import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing

/// Ptys that run inside a real `alloy-host` (their shells are `/bin/sh` in temp directories): started with `pty.start`, read as
/// a resumable stream. Everything is isolated by `SSHFixture` (`ALLOY_HOST_HOME`, launchd off); the daemon belongs to it.
private struct CallReply<T: Decodable>: Decodable { var result: T }

private struct World {
    let ssh: SSHFixture
    let project: TempDir
    let clientID: UUID
    let host: RemoteHost

    static func make() async throws -> World {
        let ssh = try SSHFixture()
        ssh.set("ALLOY_HOST_TEST_HOOKS", "1")
        do {
            let project = TempDir("hpty")
            let clientID = UUID()
            let host = RemoteHost(target: try ssh.target, link: try await ssh.open(clientID: clientID, name: "Alpha"))
            _ = try await host.attach(root: project.url)
            return World(ssh: ssh, project: project, clientID: clientID, host: host)
        } catch { ssh.shutdown(); throw error }
    }

    private init(ssh: SSHFixture, project: TempDir, clientID: UUID, host: RemoteHost) {
        self.ssh = ssh; self.project = project; self.clientID = clientID; self.host = host
    }

    func shutdown() async {
        await host.currentConnection.link.close()
        ssh.shutdown()
    }

    func call<R: Decodable>(_ method: HostRPC.Method, _ params: some Encodable, on link: SSHLink? = nil) async throws -> R {
        let link = link ?? host.currentConnection.link
        let reply = try await link.rpc.requestRaw(method.rawValue, paramsBody: try JSONEncoder().encode(params), timeout: .seconds(20))
        return try JSONDecoder().decode(CallReply<R>.self, from: reply).result
    }

    /// Starts `/bin/sh -c script` (or, with no script, `executable` with `argv`).
    func start(script: String, root: String? = nil, pane: UUID = UUID(), scrollback: Int = 10_000, env: [String: String] = [:],
               on link: SSHLink? = nil) async throws -> HostRPC.PtyStartResult {
        try await start(executable: "/bin/sh", argv: ["sh", "-c", script], root: root, pane: pane, scrollback: scrollback, env: env, on: link)
    }

    func start(executable: String, argv: [String], root: String? = nil, pane: UUID = UUID(), scrollback: Int = 10_000,
               env: [String: String] = [:], on link: SSHLink? = nil) async throws -> HostRPC.PtyStartResult {
        try await call(.ptyStart, HostRPC.PtyStartParams(
            root: root ?? project.url.path, paneID: pane, executable: executable, argv: argv, cwd: project.url.path,
            envOverrides: env, cols: 80, rows: 24, scrollbackLines: scrollback), on: link)
    }

    func attach(_ started: HostRPC.PtyStartResult, after: UInt64? = 0) async throws -> RemoteStream {
        try await host.attachStream(id: started.streamID, epoch: started.epoch, kind: .pty, root: project.url, after: after)
    }

    func callTest<R: Decodable>(_ name: String, _ params: some Encodable) async throws -> R {
        let reply = try await host.currentConnection.link.rpc.requestRaw(name, paramsBody: try JSONEncoder().encode(params), timeout: .seconds(20))
        return try JSONDecoder().decode(CallReply<R>.self, from: reply).result
    }

    /// What `pty.list` says about this pty (nil when it is not listed).
    func running(_ started: HostRPC.PtyStartResult) async -> Bool? {
        let listed: [HostRPC.PtyInfo]? = try? await call(.ptyList, HostRPC.PtyListParams(root: project.url.path))
        return listed?.first { $0.streamID == started.streamID }?.running
    }

    func kill(_ started: HostRPC.PtyStartResult) async {
        let _: HostRPC.Empty? = try? await call(.ptySignal, HostRPC.PtySignalParams(streamID: started.streamID, signal: .kill))
    }
}

private func withWorld(_ body: (World) async throws -> Void) async throws {
    let world = try await World.make()
    do { try await body(world) } catch {
        await world.shutdown()
        throw error
    }
    await world.shutdown()
}

/// Reads a stream's items in the background.
private final class Reader: @unchecked Sendable {
    private let lock = NSLock()
    private var got: [StreamItem] = []
    private var task: Task<Void, Never>?
    private var done = false

    init(_ stream: RemoteStream) {
        task = Task { [weak self] in
            for await item in stream.items { self?.lock.withLock { self?.got.append(item) } }
            self?.lock.withLock { self?.done = true }
        }
    }

    var finished: Bool { lock.withLock { done } }
    var items: [StreamItem] { lock.withLock { got } }
    var output: String {
        String(decoding: items.filter { $0.kind == StreamItem.dataKind }.reduce(into: Data()) { $0.append($1.payload) }, as: UTF8.self)
    }
    var dataBytes: Int { items.filter { $0.kind == StreamItem.dataKind }.reduce(0) { $0 + $1.payload.count } }
    func stop() { task?.cancel() }
}

@Suite(.serialized) struct HostPtyTests {
    @Test func ptyEchoesInputThroughTheStream() async throws {
        try await withWorld { world in
            let started = try await world.start(executable: "/bin/cat", argv: ["cat"])
            #expect(started.processID > 0)
            let stream = try await world.attach(started)
            let reader = Reader(stream)
            defer { reader.stop() }
            try await stream.send(Data("hello pty\n".utf8))
            #expect(await eventually { reader.output.contains("hello pty") })
            // cat's own copy of the line follows the terminal's echo of it: the text appears twice.
            #expect(await eventually { reader.output.components(separatedBy: "hello pty").count == 3 })
            await world.kill(started)
            #expect(await eventually { reader.finished })
        }
    }

    @Test func ptyKeepsRunningAfterClientDisconnects() async throws {
        try await withWorld { world in
            let gate = world.project.file("gate").path
            let started = try await world.start(script: "echo one; while [ ! -e '\(gate)' ]; do sleep 0.05; done; echo two; exec sleep 60")
            let stream = try await world.attach(started)
            let reader = Reader(stream)
            defer { reader.stop() }
            #expect(await eventually { reader.output.contains("one") })
            let seen = stream.lastSeq

            try await world.ssh.killLink(world.host.currentConnection.link)
            // The shell goes on while nobody is attached.
            try Data().write(to: URL(fileURLWithPath: gate))
            try await world.host.replace(link: try await world.ssh.open(clientID: world.clientID, name: "Alpha"))
            #expect(await eventually { reader.output.contains("two") })
            // Resumed from where it was: nothing twice, nothing missing.
            #expect(reader.items.map(\.seq) == Array(1 ... stream.lastSeq))
            #expect(reader.output.components(separatedBy: "one").count == 2)
            #expect(stream.lastSeq > seen)
            await world.kill(started)
        }
    }

    @Test func ptyRingIsSizedFromScrollbackAndCapped() async throws {
        // The formula: min(8 MiB, max(64 KiB, lines * 256)).
        #expect(PtyService.ringCap(scrollbackLines: 0) == 64 << 10)
        #expect(PtyService.ringCap(scrollbackLines: -5) == 64 << 10)
        #expect(PtyService.ringCap(scrollbackLines: 100) == 64 << 10)
        #expect(PtyService.ringCap(scrollbackLines: 1_000) == 256_000)
        #expect(PtyService.ringCap(scrollbackLines: 10_000) == 2_560_000)
        #expect(PtyService.ringCap(scrollbackLines: 1_000_000) == ReplayRing.terminalCap)
        #expect(PtyService.ringCap(scrollbackLines: Int.max) == ReplayRing.terminalCap)

        // Over the wire: a small scrollback keeps only about 64 KiB of hundreds of KB of output, and says it dropped the rest.
        try await withWorld { world in
            let started = try await world.start(
                script: "i=0; while [ $i -lt 6000 ]; do echo line-$i-0123456789012345678901234567890123456789; i=$((i+1)); done; echo finished-marker",
                scrollback: 100)
            // Nobody is attached while it runs; once it has ended (an acknowledged end would drop the stream), replay from 0.
            #expect(await eventually { await world.running(started) == false })
            let replay = try await world.attach(started, after: 0)
            let reader = Reader(replay)
            defer { reader.stop() }
            #expect(await eventually { reader.finished })
            #expect(reader.dataBytes <= 64 << 10)
            #expect(reader.dataBytes > 1 << 10)
            #expect(reader.items.contains { $0.kind == StreamItem.noteKind }, "a replay that lost its start says so")
            #expect(reader.output.contains("finished-marker"))
        }
    }

    @Test func ptyEnvironmentIsTheServersPlusOverrides() async throws {
        try await withWorld { world in
            let started = try await world.start(
                script: "echo HOME=$HOME; echo TERM=$TERM; echo HOSTHOME=${ALLOY_HOST_HOME-unset}; echo KEPT=${ALLOY_KEPT-unset}; echo SH=${SHELL-unset}; echo USER=${USER-unset}",
                env: ["TERM": "xterm-from-client", "ALLOY_KEPT": "override-wins"])
            let stream = try await world.attach(started)
            let reader = Reader(stream)
            defer { reader.stop() }
            #expect(await eventually { reader.finished })
            let lines = Set(reader.output.split(whereSeparator: \.isNewline).map { String($0) })
            // The server's HOME (the fixture's, the fake ssh sets it), not this machine's.
            let fixtureHome = world.ssh.fakeHome.url.path
            #expect(lines.contains("HOME=\(fixtureHome)"), "\(lines)")
            #expect(NSHomeDirectory() != fixtureHome)
            #expect(lines.contains("TERM=xterm-from-client"))
            #expect(lines.contains("HOSTHOME=unset"), "ALLOY_* of the daemon do not reach shells: \(lines)")
            #expect(lines.contains("KEPT=override-wins"), "an override wins even over the ALLOY_ rule")
            #expect(!lines.contains("SH=unset") && !lines.contains("USER=unset"))
        }
    }

    @Test func ptyEnvironmentFillsMissingIdentityFromThePasswordDatabase() {
        let base = ["PATH": "/usr/bin", "ALLOY_HOST_HOME": "/x", "ALLOY_THING": "1", "HOME": "/kept/home"]
        let env = PtyService.environment(base: base, overrides: ["EXTRA": "1", "PATH": "/override"])
        #expect(env["ALLOY_HOST_HOME"] == nil && env["ALLOY_THING"] == nil)
        #expect(env["HOME"] == "/kept/home")
        #expect(env["PATH"] == "/override" && env["EXTRA"] == "1")
        #expect(env["SHELL"]?.hasPrefix("/") == true && env["USER"]?.isEmpty == false && env["LOGNAME"] == env["USER"])
        let bare = PtyService.environment(base: [:], overrides: [:])
        #expect(bare["HOME"]?.hasPrefix("/") == true)
        #expect(PtyService.environment(base: [:], overrides: ["HOME": "/o"])["HOME"] == "/o")
    }

    @Test func ptyExitEndsStreamAndFinishesWork() async throws {
        try await withWorld { world in
            let started = try await world.start(script: "echo bye; exit 3")
            let stream = try await world.attach(started)
            let reader = Reader(stream)
            defer { reader.stop() }
            #expect(await eventually { reader.finished })
            let end = try #require(reader.items.last?.end)
            #expect(end.status == 3)
            #expect(reader.output.contains("bye"))
            // The ended stream was work only while it ran: with no client left the daemon reaches idle.
            let marker = world.ssh.host.versionDir.appendingPathComponent("idle")
            stream.close()
            let link = world.host.currentConnection.link
            await link.close()
            #expect(await eventually { FileManager.default.fileExists(atPath: marker.path) }, "a finished pty still counts as work")
        }
    }

    /// With no client left a running pty keeps the daemon from going idle. The daemon says when it has handled the last client's
    /// disconnect (a debug marker written after its idle decision); only then is the absence of the idle marker looked at, and then the
    /// shell is let go and the idle marker must come.
    @Test func aRunningPtyKeepsTheDaemonBusy() async throws {
        try await withWorld { world in
            let gate = world.project.file("gate").path
            _ = try await world.start(script: "while [ ! -e '\(gate)' ]; do sleep 0.05; done; exit 0")
            let marker = world.ssh.host.versionDir.appendingPathComponent("idle")
            let handled = world.ssh.host.versionDir.appendingPathComponent("clients-gone")
            await world.host.currentConnection.link.close()
            #expect(await eventually { FileManager.default.fileExists(atPath: handled.path) }, "the daemon never handled the disconnect")
            #expect(!FileManager.default.fileExists(atPath: marker.path), "the daemon went idle while the pty still ran")
            try Data().write(to: URL(fileURLWithPath: gate))
            #expect(await eventually { FileManager.default.fileExists(atPath: marker.path) })
        }
    }

    @Test func ptyStartRefusedWhenRootNotOwned() async throws {
        try await withWorld { world in
            let other = try await world.ssh.open(clientID: UUID(), name: "Other")
            do {
                // Another client owns the project root.
                do {
                    _ = try await world.start(script: "exit 0", on: other)
                    Issue.record("a client that does not own the root started a pty")
                } catch { #expect((error as? JSONRPCError)?.code == HostRPCError.takenOver.code, "\(error)") }
                // Nobody owns this one: not attached.
                let stranger = TempDir("hpty-stranger")
                do {
                    _ = try await world.start(script: "exit 0", root: stranger.url.path)
                    Issue.record("a pty started under a root nobody attached")
                } catch { #expect((error as? JSONRPCError)?.code == HostRPCError.notAttached.code, "\(error)") }
                let listed: [HostRPC.PtyInfo] = try await world.call(.ptyList, HostRPC.PtyListParams(root: world.project.url.path))
                #expect(listed.isEmpty)
                // Resize and signal of someone else's pty are refused too.
                let mine = try await world.start(script: "exec sleep 60")
                do {
                    let _: HostRPC.Empty = try await world.call(.ptySignal, HostRPC.PtySignalParams(streamID: mine.streamID, signal: .kill), on: other)
                    Issue.record("another client signaled the pty")
                } catch { #expect((error as? JSONRPCError)?.code == HostRPCError.takenOver.code, "\(error)") }
                await world.kill(mine)
            } catch { await other.close(); throw error }
            await other.close()
        }
    }

    @Test func ptyListShowsPaneIDs() async throws {
        try await withWorld { world in
            let paneA = UUID(), paneB = UUID()
            let a = try await world.start(script: "exec sleep 60", pane: paneA)
            let b = try await world.start(script: "exit 0", pane: paneB)
            #expect(await eventually { await world.running(b) == false })
            let listed: [HostRPC.PtyInfo] = try await world.call(.ptyList, HostRPC.PtyListParams(root: world.project.url.path))
            let byPane = Dictionary(uniqueKeysWithValues: listed.map { ($0.paneID, $0) })
            #expect(listed.count == 2)
            #expect(byPane[paneA]?.streamID == a.streamID && byPane[paneA]?.running == true && byPane[paneA]?.processID == a.processID)
            #expect(byPane[paneB]?.streamID == b.streamID && byPane[paneB]?.running == false && byPane[paneB]?.epoch == b.epoch)
            await world.kill(a)
        }
    }

    @Test func ptyResizeAndSignalReachTheShell() async throws {
        try await withWorld { world in
            let started = try await world.start(script: "trap 'echo got-int; exit 0' INT; echo ready; read x; stty size; while :; do sleep 0.05; done")
            let stream = try await world.attach(started)
            let reader = Reader(stream)
            defer { reader.stop() }
            #expect(await eventually { reader.output.contains("ready") })
            let _: HostRPC.Empty = try await world.call(.ptyResize, HostRPC.PtyResizeParams(streamID: started.streamID, cols: 100, rows: 30))
            try await stream.send(Data("\n".utf8))
            #expect(await eventually { reader.output.contains("30 100") })
            let _: HostRPC.Empty = try await world.call(.ptySignal, HostRPC.PtySignalParams(streamID: started.streamID, signal: .interrupt))
            #expect(await eventually { reader.output.contains("got-int") })
            #expect(await eventually { reader.finished })
            #expect(reader.items.last?.end?.status == 0)
        }
    }

    @Test func ptyExitWithALingeringWriterStillEnds() async throws {
        try await withWorld { world in
            // The shell exits, but a child that ignores the hangup keeps the slave open and keeps writing, faster than any reader.
            let started = try await world.start(script: "(trap '' HUP; exec yes) & exit 0")
            let stream = try await world.attach(started)
            let reader = Reader(stream)
            defer { reader.stop() }
            #expect(await eventually { reader.finished }, "the end must not wait for the writer to stop")
            #expect(reader.items.last?.end?.status == 0)
            // The work stopped counting: with the client gone the daemon is idle.
            let marker = world.ssh.host.versionDir.appendingPathComponent("idle")
            stream.close()
            await world.host.currentConnection.link.close()
            #expect(await eventually { FileManager.default.fileExists(atPath: marker.path) })
        }
    }

    @Test func aDroppedRunningPtyHangsUpItsShell() async throws {
        try await withWorld { world in
            let started = try await world.start(script: "exec sleep 60")
            #expect(HostFixture.alive(started.processID))
            let dropped: HostRPC.Empty = try await world.callTest("test.stream.drop", TestHooks.IDParams(id: started.streamID))
            _ = dropped
            #expect(await eventually { !HostFixture.alive(started.processID) }, "the shell outlived its dropped stream")
        }
    }

    @Test func preHelloPtyStartIsNotAttached() async throws {
        let ssh = try SSHFixture()
        defer { ssh.shutdown() }
        let link = try await ssh.connectInstalled()  // handshake only, no host.hello
        defer { Task { await link.close() } }
        let params = HostRPC.PtyStartParams(root: "/tmp", paneID: UUID(), executable: "/bin/sh", argv: ["sh"], cwd: "/tmp",
                                            envOverrides: [:], cols: 80, rows: 24, scrollbackLines: 100)
        do {
            _ = try await link.rpc.requestRaw("pty.start", paramsBody: try JSONEncoder().encode(params), timeout: .seconds(20))
            Issue.record("a pty started before hello")
        } catch { #expect((error as? JSONRPCError)?.code == HostRPCError.notAttached.code, "\(error)") }
    }

    @Test func stoppingTheDaemonEndsItsPtys() async throws {
        try await withWorld { world in
            let started = try await world.start(script: "exec sleep 60")
            #expect(HostFixture.alive(started.processID))
            let daemon = try #require(world.ssh.host.daemonPID())
            let _: JSONValue? = try? await world.host.currentConnection.link.rpc.request("stop", nil)
            #expect(await world.ssh.host.waitDead(daemon))
            #expect(await eventually { !HostFixture.alive(started.processID) }, "a pty outlived the daemon")
        }
    }

    @Test func ptyInputBackpressuresABurstToAChildThatDoesNotRead() async throws {
        try await withWorld { world in
            // Raw mode: a cooked tty drops input past its line buffer (and keeps accepting), a raw one stops accepting at about
            // 1 KiB (EAGAIN) when the foreground process does not read.
            let started = try await world.start(script: "stty raw -echo; echo ready; exec sleep 600")
            let stream = try await world.attach(started)
            let reader = Reader(stream)
            defer { reader.stop() }
            #expect(await eventually { reader.output.contains("ready") })
            let burst = 64, frame = 128 << 10  // 8 MiB
            let sent = Locked(0), finished = Locked(false)
            let sender = Task {
                for _ in 0 ..< burst {
                    guard (try? await stream.send(Data(repeating: 0x61, count: frame))) != nil else { break }
                    sent.withLock { $0 += frame }
                }
                finished.withLock { $0 = true }
            }
            // Let the sender run until it stops making progress (blocked on credit) or is done.
            var last = -1, stable = 0
            while stable < 4, !finished.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(250))
                let now = sent.withLock { $0 }
                stable = now == last ? stable + 1 : 0
                last = now
            }
            // The daemon takes a frame off the channel only after the pty accepted the previous one: the client is held to the
            // channel window (256 KiB), the frame in the daemon's hands and what the tty takes, nowhere near the burst.
            #expect(!finished.withLock { $0 }, "an 8 MiB burst to a child that never reads was swallowed")
            #expect(sent.withLock { $0 } <= 1 << 20, "sent \(sent.withLock { $0 }) bytes")
            // Killing the child completes every pending write and frees the sender.
            await world.kill(started)
            #expect(await eventually { finished.withLock { $0 } }, "the sender hung after the child died")
            sender.cancel()
            #expect(await eventually { reader.finished })
            // The daemon's side is clean too: no session left running, and the pty ended (or already dropped once acknowledged).
            let count: HostRPC.SessionsResult = try await world.call(.hostSessions, HostRPC.Empty())
            #expect(count.count < 1, "a PtySession is still live in the daemon")
            #expect(await world.running(started) != true)
        }
    }

    @Test func helloListsPtyFeatureAndLoginShell() async throws {
        try await withWorld { world in
            let hello = world.host.currentConnection.link.hello
            #expect(hello.features.contains("pty"))
            let shell = try #require(hello.loginShell)
            #expect(shell.hasPrefix("/"))
            #expect(shell == PtyService.passwordEntry()?.shell)
        }
    }
}
