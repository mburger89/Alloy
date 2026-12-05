import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing

/// `RemoteStream` and the daemon's requests to the client, against a real daemon (its test hooks are on:
/// `ALLOY_HOST_TEST_HOOKS=1`, see `TestHooks`). Everything runs in temp directories; the daemon belongs to the fixture.
private struct CallReply<T: Decodable>: Decodable { var result: T }

private struct World {
    let ssh: SSHFixture
    let project: TempDir
    let clientID: UUID
    let host: RemoteHost
    /// A second client that creates, feeds and ends streams (and survives the first one's link being killed).
    let controller: SSHLink

    static func make(retryDelays: [Duration] = [.milliseconds(100)]) async throws -> World {
        let ssh = try SSHFixture()
        ssh.set("ALLOY_HOST_TEST_HOOKS", "1")
        do {
            let project = TempDir("rstream")
            let clientID = UUID()
            let link = try await ssh.open(clientID: clientID, name: "Alpha")
            let host = RemoteHost(target: try ssh.target, link: link, watchRetryDelays: retryDelays)
            _ = try await host.attach(root: project.url)
            let controller = try await ssh.open(clientID: UUID(), name: "Controller")
            return World(ssh: ssh, project: project, clientID: clientID, host: host, controller: controller)
        } catch { ssh.shutdown(); throw error }
    }

    private init(ssh: SSHFixture, project: TempDir, clientID: UUID, host: RemoteHost, controller: SSHLink) {
        self.ssh = ssh; self.project = project; self.clientID = clientID; self.host = host; self.controller = controller
    }

    func shutdown() async {
        await host.currentConnection.link.close()
        await controller.close()
        ssh.shutdown()
    }

    func call<R: Decodable>(_ name: String, _ params: some Encodable) async throws -> R {
        let reply = try await controller.rpc.requestRaw(name, paramsBody: try JSONEncoder().encode(params), timeout: .seconds(20))
        return try JSONDecoder().decode(CallReply<R>.self, from: reply).result
    }

    func createStream(kind: HostRPC.StreamKind = .agent, ringCap: Int? = nil) async throws -> TestHooks.CreateResult {
        try await call("test.stream.create", TestHooks.CreateParams(kind: kind, root: project.url.path, ringCap: ringCap))
    }

    func publish(_ id: UUID, _ texts: [String], note: Bool = false) async throws {
        let _: HostRPC.Empty = try await call("test.stream.publish", TestHooks.PublishParams(id: id, texts: texts, note: note))
    }

    /// The daemon asks the owner of the project root to do `method`.
    func daemonRequest(_ method: HostRPC.ClientMethod, _ params: JSONValue, timeoutMillis: Int = 5000) async throws -> JSONValue {
        let result: TestHooks.RequestResult = try await call(
            "test.client.request", TestHooks.RequestParams(root: project.url.path, method: method, params: params, timeoutMillis: timeoutMillis))
        return result.reply
    }
}

/// Runs `body` with a world and always shuts its daemon and links down afterwards.
private func withWorld(retryDelays: [Duration] = [.milliseconds(100)], _ body: (World) async throws -> Void) async throws {
    let world = try await World.make(retryDelays: retryDelays)
    do { try await body(world) } catch {
        await world.shutdown()
        throw error
    }
    await world.shutdown()
}

private actor Latch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

/// Reads a stream's items in the background (the consumer of `RemoteStream.items`).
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

    /// `items` ended.
    var finished: Bool { lock.withLock { done } }

    var items: [StreamItem] { lock.withLock { got } }
    var texts: [String] { items.filter { $0.kind == StreamItem.dataKind }.map { String(decoding: $0.payload, as: UTF8.self) } }
    func stop() { task?.cancel() }
}

@Suite(.serialized) struct RemoteStreamTests {
    @Test func clientHandlersSurviveReconnect() async throws {
        try await withWorld { world in
            let session = UUID()
            let calls = Locked<Int>(0)
            world.host.handle(.acpFsRead) { (p: HostRPC.AcpFsReadParams) -> HostRPC.AcpFsReadResult in
                calls.withLock { $0 += 1 }
                return HostRPC.AcpFsReadResult(content: "\(p.path):\(p.line ?? 0)")
            }
            world.host.handle(.agentLeadingContext) { (_: HostRPC.AgentLeadingContextParams) -> HostRPC.AgentLeadingContextResult in
                throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "no context"])
            }
            let params = JSONValue.object(["sessionID": .string(session.uuidString), "path": .string("/p/a"), "line": .number(7)])
            #expect(try await world.daemonRequest(.acpFsRead, params) == .object(["content": .string("/p/a:7")]))
            // No handler registered for this method: the client says so.
            await #expect(throws: (any Error).self) { _ = try await world.daemonRequest(.mcpCall, .object(["sessionID": .string(session.uuidString), "message": .null])) }
            // A handler that throws answers with its error, not a hang.
            await #expect(throws: (any Error).self) { _ = try await world.daemonRequest(.agentLeadingContext, .object(["sessionID": .string(session.uuidString)])) }

            // The link dies and a new one replaces it: the handlers (registered once) serve the new link.
            let old = world.host.currentConnection.link
            try await world.ssh.killLink(old)
            let fresh = try await world.ssh.open(clientID: world.clientID, name: "Alpha")
            try await world.host.replace(link: fresh)
            #expect(await eventually { (try? await world.daemonRequest(.acpFsRead, params)) == .object(["content": .string("/p/a:7")]) })
            #expect(calls.withLock { $0 } >= 2)
        }
    }

    @Test func remoteStreamResumesAcrossReconnectWithoutDuplicates() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop() }
            try await world.publish(created.id, (0 ..< 5).map { "item\($0)" })
            #expect(await eventually { reader.items.count == 5 })

            // Kill the link mid-stream; the daemon keeps producing while the client is away.
            let old = world.host.currentConnection.link
            try await world.ssh.killLink(old)
            try await world.publish(created.id, (5 ..< 10).map { "item\($0)" })
            let fresh = try await world.ssh.open(clientID: world.clientID, name: "Alpha")
            try await world.host.replace(link: fresh)
            #expect(await eventually { reader.items.count == 10 })
            try await world.publish(created.id, (10 ..< 13).map { "item\($0)" })
            #expect(await eventually { reader.items.count == 13 })

            // The same `items` carried on: seqs strictly increasing, no repeats, nothing missing, in order.
            let seqs = reader.items.map(\.seq)
            #expect(seqs == Array(1 ... 13))
            #expect(reader.texts == (0 ..< 13).map { "item\($0)" })
            #expect(stream.lastSeq == 13)

            // Input goes to the daemon on the new channel.
            try await stream.send(Data("ls\n".utf8))
            #expect(await eventually {
                let inputs: TestHooks.InputsResult? = try? await world.call("test.stream.inputs", TestHooks.IDParams(id: created.id))
                return inputs?.texts == ["ls\n"]
            })
            // The end item is the last one, and `items` finishes after it.
            let _: HostRPC.Empty = try await world.call("test.stream.end", TestHooks.EndParams(id: created.id, status: 3, detail: "exited"))
            #expect(await eventually { reader.items.last?.kind == StreamItem.endKind })
            let end = try #require(reader.items.last?.end)
            #expect(end.status == 3 && end.detail == "exited")
            stream.close()        }
    }

    /// `stream.close` names its channel: one that reaches the daemon after a newer attach of the same stream on the same connection
    /// must not detach the new subscriber.
    @Test func closeFollowedAtOnceByAttachKeepsTheNewSubscriber() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            for round in 0 ..< 5 {
                let old = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
                old.close()
                // No wait: the attach goes out right behind the close.
                let fresh = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url, after: nil)
                let reader = Reader(fresh)
                defer { reader.stop(); fresh.close() }
                try await world.publish(created.id, ["round\(round)"])
                #expect(await eventually { reader.texts.contains("round\(round)") }, "round \(round)")
            }
        }
    }

    @Test func streamEndedWhileAwayEndsItemsAfterReconnect() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop() }
            try await world.publish(created.id, ["a"])
            #expect(await eventually { reader.items.count == 1 })
            try await world.ssh.killLink(world.host.currentConnection.link)
            try await world.publish(created.id, ["b"])
            let _: HostRPC.Empty = try await world.call("test.stream.end", TestHooks.EndParams(id: created.id, status: 0, detail: "gone"))
            try await world.host.replace(link: try await world.ssh.open(clientID: world.clientID, name: "Alpha"))
            #expect(await eventually { reader.items.count == 3 })
            #expect(reader.items.map(\.kind) == [StreamItem.dataKind, StreamItem.dataKind, StreamItem.endKind])
            #expect(reader.items.map(\.seq) == [1, 2, 3])
        }
    }

    /// B7: a note the stream holds in its ring (as its last item) advances the cursor and counts for acks, so the re-attach after a lost link
    /// does not deliver it a second time.
    @Test func aRingNoteIsDeliveredOnceAcrossAReattach() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop(); stream.close() }
            try await world.publish(created.id, ["a"])
            try await world.publish(created.id, ["a note"], note: true)
            #expect(await eventually { reader.items.count == 2 })
            #expect(stream.lastSeq == 2, "the note did not advance the cursor: \(stream.lastSeq)")
            try await world.ssh.killLink(world.host.currentConnection.link)
            try await world.host.replace(link: try await world.ssh.open(clientID: world.clientID, name: "Alpha"))
            try await world.publish(created.id, ["b"])
            #expect(await eventually { reader.items.count == 3 })
            #expect(reader.items.map(\.kind) == [StreamItem.dataKind, StreamItem.noteKind, StreamItem.dataKind], "\(reader.items.map(\.kind))")
            #expect(reader.items.map(\.seq) == [1, 2, 3])
        }
    }

    /// B6: a replay that overlaps what was delivered (the daemon sends from an older seq than the client has) is dropped as repeats: the
    /// consumer sees each seq once, in order.
    @Test func aReplayOverlappingWhatWasDeliveredIsDropped() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop(); stream.close() }
            try await world.publish(created.id, ["a", "b", "c"])
            #expect(await eventually { reader.items.count == 3 })
            // Re-attached from the start on the live link: the daemon replays 1...3 again, ahead of the next item.
            _ = try await stream.bind(on: world.host.currentConnection, after: 0)
            try await world.publish(created.id, ["d"])
            #expect(await eventually { reader.texts.contains("d") })
            #expect(reader.items.map(\.seq) == [1, 2, 3, 4], "a repeated seq reached the consumer: \(reader.items.map(\.seq))")
        }
    }

    @Test func acksAfterEnoughItemsFreeTheDaemonRing() async throws {
        try await withWorld { world in
            let created = try await world.createStream()  // an agent stream: an ack frees its ring
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop(); stream.close() }
            // Fewer than `ackItems` items are not acknowledged: the daemon keeps them all.
            try await world.publish(created.id, (0 ..< RemoteStream.ackItems - 1).map { "i\($0)" })
            #expect(await eventually { reader.items.count == RemoteStream.ackItems - 1 })
            // The decision to acknowledge is made as each item is delivered, so by now it is known that none was asked for.
            #expect(stream.acksRequested == 0, "acknowledged before enough items arrived")
            let held: TestHooks.RingResult = try await world.call("test.stream.ring", TestHooks.IDParams(id: created.id))
            #expect(held.bytes > 0 && held.oldest == 1, "the daemon freed its ring before enough items arrived")
            // The 256th item triggers an ack with no timer: the daemon frees the ring up to it.
            try await world.publish(created.id, ["last"])
            #expect(await eventually { reader.items.count == RemoteStream.ackItems })
            #expect(await eventually {
                let ring: TestHooks.RingResult? = try? await world.call("test.stream.ring", TestHooks.IDParams(id: created.id))
                return ring?.bytes == 0
            }, "the ack did not free the daemon's ring")
        }
    }

    /// B20: two attaches of one id run together and the daemon refuses (a wrong epoch): the one that was handed the shared stream while
    /// the first's bind was in flight must see its `items` end, not hang on a stream that is never bound.
    @Test func aBindFailureFinishesAStreamTheOtherAttacherWasHanded() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            var handedOut = 0
            for _ in 0 ..< 10 {
                async let first = try? world.host.attachStream(id: created.id, epoch: created.epoch &+ 1, kind: .agent, root: world.project.url)
                async let second = try? world.host.attachStream(id: created.id, epoch: created.epoch &+ 1, kind: .agent, root: world.project.url)
                for stream in [await first, await second].compactMap({ $0 }) {
                    handedOut += 1
                    let reader = Reader(stream)
                    defer { reader.stop() }
                    #expect(await eventually(5) { reader.finished }, "a stream whose attach failed never finished")
                }
            }
            #expect(handedOut > 0, "no attach shared the stream: the test did not exercise the race")
        }
    }

    /// Pre-F: an attach answer equal to the spelling (the host could not resolve the path) is no real root learned: it does not replace
    /// one the host said before, which would move the project's store.
    @Test func anUnresolvedAttachAnswerNeverReplacesTheRealRootLearned() async throws {
        try await withWorld { world in
            let host = world.host, path = "/links/project"
            host.noteRealRootForTests("/private/real/project", for: path)
            #expect(host.attachedRealRoot(of: URL(fileURLWithPath: path)) == "/private/real/project")
            host.noteRealRootForTests(path, for: path)  // a failed resolution answers the spelling
            #expect(host.attachedRealRoot(of: URL(fileURLWithPath: path)) == "/private/real/project", "a spelling replaced the real root")
            host.noteRealRootForTests("/private/real/moved", for: path)  // a different answer is a new fact
            #expect(host.attachedRealRoot(of: URL(fileURLWithPath: path)) == "/private/real/moved")
            // With none learned yet the answer is kept (the project is not behind a link: the host said so).
            host.noteRealRootForTests("/plain/project", for: "/plain/project")
            #expect(host.attachedRealRoot(of: URL(fileURLWithPath: "/plain/project")) == "/plain/project")
        }
    }

    /// B19: an ended stream is let go by attaching live and acknowledging its position, without replaying its ring: nothing is delivered,
    /// and the daemon forgets the stream.
    @Test func anEndedStreamIsLetGoWithoutReplayingItsRing() async throws {
        try await withWorld { world in
            let created = try await world.createStream(kind: .pty)
            try await world.publish(created.id, (0 ..< 50).map { "line \($0)" })
            let _: HostRPC.Empty = try await world.call("test.stream.end", TestHooks.EndParams(id: created.id, status: 0, detail: "done"))
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .pty, root: world.project.url, after: nil)
            let reader = Reader(stream)
            defer { reader.stop(); stream.close() }
            #expect(await stream.acknowledge(), "the acknowledgement did not reach the daemon")
            #expect(await eventually {
                let ring: TestHooks.RingResult? = try? await world.call("test.stream.ring", TestHooks.IDParams(id: created.id))
                return ring == nil
            }, "the daemon kept the stream after its end was acknowledged")
            // The daemon forgot the stream our acknowledgement ended, and the client says so with one synthesized end (status -1, `unknownStream`).
            // Nothing else may be there: no replayed data, no note, not the daemon's own end item (status 0).
            #expect(await eventually { reader.finished })
            let items = reader.items
            #expect(items.allSatisfy { $0.kind == StreamItem.endKind && $0.end?.status == -1 } && items.count <= 1,
                    "the ring was replayed: \(items.map { ($0.seq, $0.kind) })")
        }
    }

    /// The end item's ack drops the stream: a fresh attach finds it unknown.
    @Test func anAcknowledgedEndDropsTheStream() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop(); stream.close() }
            try await world.publish(created.id, ["a"])
            let _: HostRPC.Empty = try await world.call("test.stream.end", TestHooks.EndParams(id: created.id, status: 0, detail: ""))
            #expect(await eventually { reader.items.last?.kind == StreamItem.endKind })
            // The drop is the daemon's, a moment after the reader's ack: wait for the daemon to have forgotten the stream (a probe attach
            // before then would succeed and register a new RemoteStream, which a later attach would hand back instead of asking the daemon).
            #expect(await eventually {
                let ring: TestHooks.RingResult? = try? await world.call("test.stream.ring", TestHooks.IDParams(id: created.id))
                return ring == nil
            }, "the daemon kept the stream after its end was acknowledged")
            await #expect(throws: (any Error).self) {
                _ = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            }
        }
    }

    @Test func unknownStreamIsRefusedAtAttach() async throws {
        try await withWorld { world in
            do {
                _ = try await world.host.attachStream(id: UUID(), epoch: 1, kind: .pty, root: world.project.url)
                Issue.record("attaching an unknown stream must fail")
            } catch {
                let ns = error as NSError
                #expect(ns.domain == "AlloyRemote" && ns.code == -33008)
            }        }
    }

    @Test func daemonRequestsPastTheCapAreRefusedWithoutStallingTheLink() async throws {
        try await withWorld { world in
            let latch = Latch()
            let session = UUID().uuidString
            let invoked = Locked<Int>(0)
            world.host.handle(.hookCall) { (_: HostRPC.HookCallParams) -> HostRPC.HookCallResult in
                invoked.withLock { $0 += 1 }
                await latch.wait()
                return HostRPC.HookCallResult(reply: .null)
            }
            let params = JSONValue.object(["sessionID": .string(session), "event": .string("e"), "body": .null])
            let busy = Locked<Int>(0)
            let tasks = (0 ..< RemoteHost.maxClientRequests + 4).map { _ in
                Task {
                    do { _ = try await world.daemonRequest(.hookCall, params, timeoutMillis: 20_000) } catch let error as JSONRPCError {
                        if error.code == HostRPC.ErrorCode.clientBusy.rawValue { busy.withLock { $0 += 1 } }
                    } catch {}
                }
            }
            // The four past the cap are answered at once with clientBusy.
            #expect(await eventually { busy.withLock { $0 } == 4 })
            // A refused request's handler never starts: exactly 16 ran.
            try await Task.sleep(for: .milliseconds(200))
            #expect(invoked.withLock { $0 } == RemoteHost.maxClientRequests)
            // The link still serves the client's own calls while the 16 handlers hang.
            #expect(await world.host.fs.kind(world.project.url) == .directory)
            await latch.open()
            for task in tasks { await task.value }
        }
    }

    @Test func cancelledDaemonRequestFreesItsPermit() async throws {
        try await withWorld { world in
            let latch = Latch()
            let session = UUID().uuidString
            world.host.handle(.hookCall) { (_: HostRPC.HookCallParams) -> HostRPC.HookCallResult in
                await latch.wait()  // ignores cancellation: the permit must come back anyway
                return HostRPC.HookCallResult(reply: .null)
            }
            world.host.handle(.acpFsRead) { (_: HostRPC.AcpFsReadParams) -> HostRPC.AcpFsReadResult in HostRPC.AcpFsReadResult(content: "ok") }
            let hook = JSONValue.object(["sessionID": .string(session), "event": .string("e"), "body": .null])
            // Sixteen requests the daemon gives up on after 300 ms (it then sends $/cancelRequest).
            let tasks = (0 ..< RemoteHost.maxClientRequests).map { _ in Task { _ = try? await world.daemonRequest(.hookCall, hook, timeoutMillis: 300) } }
            for task in tasks { await task.value }
            let read = JSONValue.object(["sessionID": .string(session), "path": .string("/p")])
            #expect(await eventually { (try? await world.daemonRequest(.acpFsRead, read)) == .object(["content": .string("ok")]) })
            await latch.open()
        }
    }

    /// R20: a handler of the daemon's request (a protected-write approval card waiting on the user) is cancelled when the link ends,
    /// so its card is withdrawn instead of staying open for an answer nobody can receive.
    @Test func aLinkThatEndsCancelsTheRunningDaemonRequests() async throws {
        try await withWorld { world in
            let running = Locked<Bool>(false), cancelled = Locked<Bool>(false)
            world.host.handle(.acpFsWrite) { (_: HostRPC.AcpFsWriteParams) -> HostRPC.Empty in
                running.withLock { $0 = true }
                do { try await Task.sleep(for: .seconds(60)) } catch { cancelled.withLock { $0 = true }; throw error }
                return HostRPC.Empty()
            }
            let write = JSONValue.object(["sessionID": .string(UUID().uuidString), "path": .string("/p/.git/x"), "content": .string("x")])
            let request = Task { _ = try? await world.daemonRequest(.acpFsWrite, write, timeoutMillis: 30_000) }
            #expect(await eventually { running.withLock { $0 } })
            #expect(!cancelled.withLock { $0 }, "not cancelled while the link lives")
            try await world.ssh.killLink(world.host.currentConnection.link)
            #expect(await eventually { cancelled.withLock { $0 } }, "the link ended: the handler is cancelled")
            request.cancel()
        }
    }

    @Test func cancelAllCancelsEveryRunningHandlerOnly() async throws {
        let requests = RemoteHost.ClientRequests(limit: 4)
        let cancelled = Locked<Int>(0)
        func request(_ id: Int) -> RawRequest { RawRequest(id: .number(Double(id)), method: "acp.fs.write", body: Data()) }
        let tasks = (1 ... 2).map { id in
            Task {
                await requests.serve(request(id)) {
                    do { try await Task.sleep(for: .seconds(30)) } catch { cancelled.withLock { $0 += 1 } }
                    return RawResponse(result: .success(Data("{}".utf8)))
                }
            }
        }
        #expect(await eventually { requests.count == 2 })
        requests.cancelAll()
        for task in tasks { _ = await task.value }
        #expect(cancelled.withLock { $0 } == 2 && requests.count < 1)
        // A request that comes later is served as usual.
        _ = await requests.serve(request(3)) { RawResponse(result: .success(Data("{}".utf8))) }
    }

    /// A pty's ring is its scrollback: a gap note is followed by what the ring still holds (from its oldest item).
    @Test func gapAttachOnAPtyStreamContinuesFromOldestKeptAndNeverMovesBackwards() async throws {
        try await withWorld { world in
            let created = try await world.createStream(kind: .pty, ringCap: 4096)
            try await world.publish(created.id, (0 ..< 30).map { "\($0):" + String(repeating: "x", count: 400) })
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .pty, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop() }
            #expect(await eventually { reader.items.last?.seq == 30 })
            let items = reader.items
            #expect(items[0].kind == StreamItem.noteKind)
            let data = items.dropFirst().map(\.seq)
            #expect(data.first == items[0].seq + 1 && data == Array(data.first! ... 30))
            #expect(stream.lastSeq == 30)
            try await world.publish(created.id, ["tail"])
            #expect(await eventually { reader.items.last?.seq == 31 })
            #expect(stream.lastSeq == 31)
        }
    }

    /// C10: an agent stream's attach that finds a gap gets the note and then live items only. The client reloads the transcript on a
    /// gap, so replaying the ring would only be skipped. Measured: the bytes the attach sends with and without the ring.
    @Test func gapAttachOnAnAgentStreamSkipsTheRingAndGoesLive() async throws {
        try await withWorld { world in
            let created = try await world.createStream(kind: .agent, ringCap: 4096)
            try await world.publish(created.id, (0 ..< 30).map { "\($0):" + String(repeating: "x", count: 400) })
            let ring: TestHooks.RingResult = try await world.call("test.stream.ring", TestHooks.IDParams(id: created.id))
            #expect(ring.oldest > 1 && ring.lastSeq == 30, "the ring must have trimmed for this to be a gap")
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop() }
            #expect(await eventually { reader.items.count == 1 })
            #expect(await eventually { stream.lastSeq == 30 })
            // Live from here: the next item is the only one after the note.
            try await world.publish(created.id, ["tail"])
            #expect(await eventually { reader.items.count == 2 })
            let items = reader.items
            #expect(items.map(\.kind) == [StreamItem.noteKind, StreamItem.dataKind])
            #expect(items[1].seq == 31 && String(decoding: items[1].payload, as: UTF8.self) == "tail")
            #expect(stream.lastSeq == 31)
            let sent = items.dropLast().reduce(0) { $0 + $1.payload.count + StreamFrame.headerSize }
            print("C10 bytes sent by the attach: before=\(ring.bytes) (the ring), after=\(sent) (the note)")
            #expect(sent < ring.bytes / 20, "the attach sent \(sent) bytes; the ring holds \(ring.bytes)")
        }
    }

    @Test func takenOverStreamParksAndResumesOnTakeBack() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            #expect(stream.root == world.project.url.path)
            let reader = Reader(stream)
            defer { reader.stop() }
            try await world.publish(created.id, ["a", "b", "c"])
            #expect(await eventually { reader.items.count == 3 })

            // Another Mac takes the project: the stream parks. `items` stays open and nothing arrives.
            let betaLink = try await world.ssh.open(clientID: UUID(), name: "Beta")
            let beta = RemoteHost(target: try world.ssh.target, link: betaLink, watchRetryDelays: [.milliseconds(100)])
            _ = try await beta.attach(root: world.project.url)
            #expect(await eventually { !stream.isBound })
            try await world.publish(created.id, ["d", "e"])
            // A reconnect of the losing Mac (its link is lost and replaced while the project is taken) does not re-attach it either.
            try await world.ssh.killLink(world.host.currentConnection.link)
            // `replace` returns once every stream that may attach has: a parked one has not, and stays so.
            try await world.host.replace(link: try await world.ssh.open(clientID: world.clientID, name: "Alpha"))
            #expect(reader.items.count == 3 && !reader.finished && !stream.isBound)
            await betaLink.close()

            // "Reopen here": the stream attaches again from where it was. No seq repeated or skipped.
            _ = try await world.host.attach(root: world.project.url)
            #expect(await eventually { reader.items.count == 5 })
            try await world.publish(created.id, ["f"])
            #expect(await eventually { reader.items.count == 6 })
            #expect(reader.items.map(\.seq) == [1, 2, 3, 4, 5, 6] && reader.texts == ["a", "b", "c", "d", "e", "f"])
            #expect(!reader.finished)
        }
    }

    /// B10: a stream whose root is spelled as the host keys it (the real path) parks with a root the window attached by another spelling
    /// (a symlinked folder), and resumes with "Reopen here".
    @Test func aStreamSpelledByTheRealRootParksWithTheAttachedSpelling() async throws {
        try await withWorld { world in
            let links = TempDir("rstream-links")
            let alias = links.file("project-link")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: world.project.url)
            // A window that attached the folder only by the symlink's spelling.
            let link = try await world.ssh.open(clientID: UUID(), name: "Gamma")
            defer { Task { await link.close() } }
            let gamma = RemoteHost(target: try world.ssh.target, link: link, watchRetryDelays: [.milliseconds(100)])
            _ = try await gamma.attach(root: alias)
            let created = try await world.createStream()
            // The stream is made with the host's spelling (the real path), not the attach's.
            let real = URL(fileURLWithPath: try #require(gamma.attachedRealRoot(of: alias)))
            try #require(real.path != alias.path)
            let stream = try await gamma.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: real)
            let reader = Reader(stream)
            defer { reader.stop(); stream.close() }
            try await world.publish(created.id, ["a"])
            #expect(await eventually { reader.items.count == 1 })
            // Another Mac takes the project.
            _ = try await world.host.attach(root: world.project.url)
            #expect(await eventually { !stream.isBound }, "the stream stayed attached after its project was taken over")
            // "Reopen here": the stream attaches again from where it was.
            _ = try await gamma.attach(root: alias)
            try await world.publish(created.id, ["b"])
            #expect(await eventually { reader.items.count == 2 && stream.isBound }, "the stream did not resume with the take-back")
            #expect(reader.items.map(\.seq) == [1, 2])
        }
    }

    /// C3: a consumer that is cancelled while its stream is parked (no channel) comes out of `items` at once; it must not stay
    /// suspended holding the host after its window closed.
    @Test func aCancelledConsumerOfAParkedStreamEnds() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            try await world.publish(created.id, ["a"])
            #expect(await eventually { reader.items.count == 1 })
            let betaLink = try await world.ssh.open(clientID: UUID(), name: "Beta")
            let beta = RemoteHost(target: try world.ssh.target, link: betaLink, watchRetryDelays: [.milliseconds(100)])
            _ = try await beta.attach(root: world.project.url)
            #expect(await eventually { !stream.isBound })
            #expect(!reader.finished)
            reader.stop()
            #expect(await eventually { reader.finished }, "the consumer stayed suspended in bound() after it was cancelled")
            stream.close()
            await betaLink.close()
        }
    }

    @Test func transientReattachFailureRetries() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop() }
            try await world.publish(created.id, ["a", "b"])
            #expect(await eventually { reader.items.count == 2 })
            world.host.failNextStreamAttaches(3)
            try await world.ssh.killLink(world.host.currentConnection.link)
            try await world.publish(created.id, ["c"])
            try await world.host.replace(link: try await world.ssh.open(clientID: world.clientID, name: "Alpha"))
            // The first attempt failed (and two more will): the stream retries with the watch backoff and catches up.
            #expect(await eventually { reader.items.count == 3 })
            #expect(reader.items.map(\.seq) == [1, 2, 3] && !reader.finished)
            #expect(world.host.pendingStreamAttachFaults == 0)
        }
    }

    @Test func cancelBeforeServeStopsTheHandlerFromRunning() async throws {
        let requests = RemoteHost.ClientRequests(limit: 2)
        let ran = Locked<[Int]>([])
        func request(_ id: Int) -> RawRequest { RawRequest(id: .number(Double(id)), method: "hook.call", body: Data()) }
        requests.cancel(7)  // the $/cancelRequest overtakes the request
        let response = await requests.serve(request(7)) { ran.withLock { $0.append(7) }; return RawResponse(result: .success(Data("{}".utf8))) }
        guard case .failure(let error) = response.result else { Issue.record("a cancelled request must not succeed"); return }
        #expect(error.code == JSONRPCError.requestCancelled)
        #expect(ran.withLock { $0 }.isEmpty)
        // An ordinary request still runs.
        _ = await requests.serve(request(8)) { ran.withLock { $0.append(8) }; return RawResponse(result: .success(Data("{}".utf8))) }
        #expect(ran.withLock { $0 } == [8] && requests.count < 1)
    }

    @Test func takeBackWhileARetryLoopSleepsResumesPromptly() async throws {
        // A 30 s backoff: only a cancelled loop and a fresh resume can get the stream going within the test's time.
        try await withWorld(retryDelays: [.seconds(30)]) { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop() }
            try await world.publish(created.id, ["a"])
            #expect(await eventually { reader.items.count == 1 })
            // The reconnect's first re-attach fails: the stream sleeps in its retry loop.
            world.host.failNextStreamAttaches(1000)
            try await world.ssh.killLink(world.host.currentConnection.link)
            try await world.host.replace(link: try await world.ssh.open(clientID: world.clientID, name: "Alpha"))
            #expect(await eventually { world.host.pendingStreamAttachFaults < 1000 })
            // Another Mac takes the root, then this one takes it back.
            let betaLink = try await world.ssh.open(clientID: UUID(), name: "Beta")
            let beta = RemoteHost(target: try world.ssh.target, link: betaLink, watchRetryDelays: [.milliseconds(100)])
            _ = try await beta.attach(root: world.project.url)
            #expect(await eventually(5) { world.host.isLost(root: world.project.url.path) })
            try await world.publish(created.id, ["b"])
            world.host.failNextStreamAttaches(0)
            await betaLink.close()
            _ = try await world.host.attach(root: world.project.url)
            #expect(await eventually(5) { reader.items.count == 2 })
            #expect(reader.items.map(\.seq) == [1, 2])
        }
    }

    @Test func takeoverNotificationsBindsAndReattachesDoNotDeadlock() async throws {
        let world = try await World.make(retryDelays: [.milliseconds(100)])
        do {
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let root = world.project.url
            let note = JSONValue.object(["root": .string(Self.plain(root)), "by": .string("Beta")])
            let host = world.host
            let work: @Sendable () async -> Void = {
                await withTaskGroup(of: Void.self) { group in
                    // Takeover notices (host lock, then the stream's) against binds (stream lock, host lock) and attaches.
                    group.addTask { for _ in 0 ..< 300 { host.notified("project.takenOver", note, generation: host.currentGeneration) } }
                    group.addTask { for _ in 0 ..< 200 { _ = await stream.rebind(on: host.currentConnection) } }
                    group.addTask { for _ in 0 ..< 200 { _ = try? await host.attach(root: root) } }
                }
            }
            // Bounded: the work runs in an unstructured task that raises a flag. A thread stuck in an NSLock cannot be
            // cancelled and a task group would wait for it, so the stuck task is abandoned (never awaited) on timeout.
            let done = Locked<Bool>(false)
            Task { await work(); done.withLock { $0 = true } }
            let finished = await eventually(90) { done.withLock { $0 } }
            // On a deadlock the world is left as it is: shutting it down would take the same stuck locks.
            if !finished { Issue.record("takeover, bind and attach deadlocked"); world.ssh.shutdown(); return }
            stream.close()
        } catch {
            await world.shutdown()
            throw error
        }
        await world.shutdown()
    }

    /// Moves the world to a second link (generation 2, the stream bound on it) and returns a live connection standing for the
    /// first one, whose bind was descheduled across the reconnect. The caller closes the returned connection's link.
    private static func staleConnection(_ world: World, _ stream: RemoteStream) async throws -> RemoteHost.Connection {
        let stale = RemoteHost.Connection(link: try await world.ssh.open(clientID: world.clientID, name: "Alpha"),
                                          generation: world.host.currentGeneration, host: world.host)
        try await world.host.replace(link: try await world.ssh.open(clientID: world.clientID, name: "Alpha"))
        #expect(await eventually { stream.isBound && stream.boundConnectionGeneration == world.host.currentGeneration })
        return stale
    }

    @Test func aBindFromAnOlderLinkNeverReplacesANewerOne() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop() }
            let stale = try await Self.staleConnection(world, stream)
            let newer = world.host.currentGeneration
            // The older link's bind comes second. Refused by the generation check alone (`requireCurrent: false`).
            #expect(try await !stream.bind(on: stale, after: stream.lastSeq, requireCurrent: false))
            #expect(stream.boundConnectionGeneration == newer)
            // The daemon closed the newer channel on the stale attach; the stream attaches again and delivers.
            try await world.publish(created.id, ["a", "b"])
            #expect(await eventually { reader.items.count == 2 })
            #expect(reader.items.map(\.seq) == [1, 2] && !reader.finished)
            await stale.link.close()  // the helper's extra link
        }
    }

    @Test func anOrphanedChannelReattachesWhileTheLinkIsCurrent() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop() }
            try await world.publish(created.id, ["a"])
            #expect(await eventually { reader.items.count == 1 })
            let stale = try await Self.staleConnection(world, stream)
            _ = try await stream.bind(on: stale, after: stream.lastSeq, requireCurrent: false)
            try await world.publish(created.id, ["b", "c"])
            #expect(await eventually { reader.items.count == 3 })
            try await world.publish(created.id, ["d"])
            #expect(await eventually { reader.items.count == 4 })
            #expect(reader.items.map(\.seq) == [1, 2, 3, 4] && reader.texts == ["a", "b", "c", "d"] && !reader.finished)
            #expect(stream.isBound)
            await stale.link.close()  // the helper's extra link
        }
    }

    @Test func aTakeoverNeverCancelsAResumeBegunAfterItCollectedItsStreams() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let reader = Reader(stream)
            defer { reader.stop() }
            try await world.publish(created.id, ["a"])
            #expect(await eventually { reader.items.count == 1 })
            let host = world.host
            // Another Mac takes the root: the stream parks, unbound.
            let betaLink = try await world.ssh.open(clientID: UUID(), name: "Beta")
            let beta = RemoteHost(target: try world.ssh.target, link: betaLink, watchRetryDelays: [.milliseconds(100)])
            _ = try await beta.attach(root: world.project.url)
            #expect(await eventually(5) { host.isLost(root: world.project.url.path) && !stream.isBound })
            await betaLink.close()
            try await world.publish(created.id, ["b"])
            // A takeover notice arrives; in the gap between its collecting the streams and cancelling their loops, a real
            // `attach(root:)` takes the root back. Its first stream attach fails, so a real retry loop is what must survive.
            host.failNextStreamAttaches(1)
            let note = JSONValue.object(["root": .string(Self.plain(world.project.url)), "by": .string("Beta")])
            let seen = stream.currentResumeToken
            let attaching = Locked<Task<Void, Never>?>(nil)
            host.takeoverCollectedHook = {
                // The attach starts only now, after the notice collected its streams, and the notice waits until the attach has
                // begun its resume (bounded; the attach is on another thread).
                attaching.withLock { $0 = Task { _ = try? await host.attach(root: world.project.url) } }
                let deadline = Date().addingTimeInterval(10)
                while stream.currentResumeToken == seen, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
            }
            host.notified("project.takenOver", note, generation: host.currentGeneration)
            host.takeoverCollectedHook = nil
            await attaching.withLock { $0 }?.value
            // No second `attach(root:)`: the surviving retry loop alone binds the stream and delivers what it missed.
            #expect(await eventually(10) { reader.items.count == 2 && stream.isBound }, "the takeover cancelled a resume that began after it")
            #expect(reader.items.map(\.seq) == [1, 2])
        }
    }

    @Test func cancelResumeIfTokenOnlyCancelsTheObservedRequest() async throws {
        try await withWorld { world in
            let created = try await world.createStream()
            let stream = try await world.host.attachStream(id: created.id, epoch: created.epoch, kind: .agent, root: world.project.url)
            let seen = stream.currentResumeToken
            let newer = stream.beginResume()
            stream.cancelResume(ifToken: seen)
            #expect(stream.isResumeCurrent(newer))
            stream.cancelResume(ifToken: newer)
            #expect(!stream.isResumeCurrent(newer))
        }
    }

    private static func plain(_ url: URL) -> String { url.path }
}
