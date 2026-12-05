import AlloyCore
import Foundation

/// An agent session that runs in the daemon of a remote host, as `Workspace` sees any session: events out, messages in.
///
/// It is NOT a `LocalProcessTransport`: nothing here starts a process on this Mac, which is what lets `Workspace` accept it for
/// a project on another host (a local transport there is refused, fail-closed).
///
/// `start()` attaches to the session when the host already runs it (`agent.list`): live from now, with the prompts it still waits
/// on first (`agent.attach`, asked after the stream is attached so none can fall between the two). Otherwise, when it was given a
/// `launch`, it asks the host to start the session (`agent.start`) and reads its stream from the beginning. The events are the
/// stream's items put back together (`StreamItemAssembler`) and decoded with `WireCoding`.
///
/// The consumer pulls: the next item is read from the stream only when the next event is asked for, so a slow consumer stalls the
/// stream's flow control instead of growing a buffer here.
///
/// Detach is not terminate. `detach()` closes this Mac's end of the stream and nothing else: the agent keeps running on the host
/// (closing the window, quitting Alloy). `terminate()` stops the session (`agent.stop`): the user stopped it.
///
/// A gap (the host's replay ring no longer reached back to what this Mac had seen, after a long outage) is reported in the events
/// as `RemoteReplay.gapMarker`, followed by the prompts the agent still waits on; everything the ring replays up to the position
/// the host was at when the stream re-attached is skipped (the workspace reloads that part from the session's transcript), and the
/// events after it are live.
public final class RemoteSessionTransport: DetachingTransport, @unchecked Sendable {
    public enum Failure: Error, LocalizedError {
        case notRunning
        public var errorDescription: String? { "The session is not running on the server." }
    }

    public let host: RemoteHost
    public let root: URL
    public let sessionID: UUID
    private let launch: HostRPC.AgentLaunch?

    private let lock = NSLock()
    private var stream: RemoteStream?
    private var detached = false
    /// `terminate()` ran: the user stopped the session. Only then may `stopAndWait` do more than let go.
    private var userStopped = false
    /// Why the last `terminate()` failed (the agent still runs on the host); nil after one that worked.
    private var stopFailure: String?
    /// `start()` found the session already running on the host.
    private var attachedRunning = false

    public init(host: RemoteHost, root: URL, sessionID: UUID, launch: HostRPC.AgentLaunch?) {
        self.host = host
        self.root = root
        self.sessionID = sessionID
        self.launch = launch
    }

    // MARK: SessionTransport

    #if DEBUG
    /// TEST ONLY: how many of the next stream attaches of a start fail (as a link lost between `agent.start` and `stream.attach` would).
    nonisolated(unsafe) static var attachFaults = 0
    /// TEST ONLY: the injected faults answer `unknownStream` (the host no longer has the stream) instead of a lost link.
    nonisolated(unsafe) static var attachFaultsAreGone = false
    /// TEST ONLY: the pause before an attach is tried again.
    nonisolated(unsafe) static var attachRetryPause: Duration = .seconds(1)
    #else
    static let attachRetryPause: Duration = .seconds(1)
    #endif

    public func start() async throws -> AsyncStream<ProcessEvent> {
        let listed = try await host.agentList(root: root)
        var attached: RemoteStream?
        let running: Bool
        var pendingAttach: (id: UUID, epoch: UInt64, after: UInt64?)?
        if let info = listed.first(where: { $0.sessionID == sessionID && $0.running }) {
            // Live from now: what happened before is in the session's transcript.
            attached = try await attach(id: info.streamID, epoch: info.epoch, after: nil)
            running = true
        } else if let launch {
            let started = try await host.agentStart(root: root, sessionID: sessionID, backend: launch)
            // The session runs now. An attach that fails here (the link dropped between the two calls) must not report the launch as
            // failed: the stream is attached again as soon as it can be, from the beginning.
            do { attached = try await attach(id: started.streamID, epoch: started.epoch, after: 0) } catch {
                pendingAttach = (started.streamID, started.epoch, 0)
            }
            running = false
        } else {
            throw Failure.notRunning
        }
        let closed = lock.withLock { () -> Bool in
            if detached { return true }
            stream = attached
            attachedRunning = running
            return false
        }
        if closed { attached?.close(); return AsyncStream { $0.finish() } }
        var retry: (@Sendable () async -> (stream: RemoteStream?, gone: Bool))?
        if let pending = pendingAttach {
            retry = { [self] in await attachWithRetry(id: pending.id, epoch: pending.epoch, after: pending.after) }
        }
        let source = Source(host: host, sessionID: sessionID, stream: attached, retry: retry)
        // The prompts first: asked after the stream is attached, so a prompt raised in between is in the stream too (and shown once).
        if running { await source.queuePending() }
        return AsyncStream(unfolding: { await source.next() })
    }

    /// The attach `start()` could not make, tried again with a pause until it works or the transport lets go (nil stream then). `gone`:
    /// the host no longer has the stream (`unknownStream`), so there is nothing to wait for: the session is over.
    private func attachWithRetry(id: UUID, epoch: UInt64, after: UInt64?) async -> (stream: RemoteStream?, gone: Bool) {
        while !lock.withLock({ detached }) {
            do {
                let attached = try await attach(id: id, epoch: epoch, after: after)
                let wanted = lock.withLock { () -> Bool in
                    if detached { return false }
                    stream = attached
                    return true
                }
                if !wanted { attached.close(); return (nil, false) }
                return (attached, false)
            } catch let error as NSError where error.domain == "AlloyRemote" && error.code == HostRPC.ErrorCode.unknownStream.rawValue {
                return (nil, true)
            } catch {}
            try? await Task.sleep(for: Self.attachRetryPause)
            if Task.isCancelled { return (nil, false) }
        }
        return (nil, false)
    }

    private func attach(id: UUID, epoch: UInt64, after: UInt64?) async throws -> RemoteStream {
        #if DEBUG
        if Self.consumeAttachFault() {
            if Self.attachFaultsAreGone {
                throw NSError(domain: "AlloyRemote", code: HostRPC.ErrorCode.unknownStream.rawValue, userInfo: [NSLocalizedDescriptionKey: "unknownStream"])
            }
            throw HostUnavailable()
        }
        #endif
        return try await host.attachStream(id: id, epoch: epoch, kind: .agent, root: root, after: after)
    }

    #if DEBUG
    private static func consumeAttachFault() -> Bool {
        faultLock.withLock { () -> Bool in
            guard attachFaults > 0 else { return false }
            attachFaults -= 1
            return true
        }
    }
    private static let faultLock = NSLock()
    #endif

    public func attachedToRunningSession() async -> Bool { lock.withLock { attachedRunning } }

    public func send(_ message: OutboundMessage) async throws {
        try await host.agentSend(sessionID: sessionID, message: message)
    }

    /// Stops the session on the host (the user stopped it), then lets go of its stream: nothing reads it any more, so it must not stay
    /// registered (it would re-attach on every reconnect and hold a ring that is never acknowledged). A stop that fails is
    /// remembered (`terminationFailure`) and the stream is kept: the agent still runs. A session the host no longer knows is stopped.
    public func terminate() async {
        lock.withLock { userStopped = true }
        do {
            try await host.agentStop(sessionID: sessionID)
        } catch let error as NSError where error.domain == "AlloyRemote" && error.code == HostRPC.ErrorCode.unknownStream.rawValue {
            // Nothing to stop: it ended already.
        } catch {
            lock.withLock { stopFailure = error.localizedDescription }
            return
        }
        lock.withLock { stopFailure = nil }
        await detach()
    }

    public func terminationFailure() async -> String? { lock.withLock { stopFailure } }

    /// Nothing ends a session on the host except `terminate()`, which only the user's Stop (or a restart of the session) calls: any
    /// other caller of this default (a shutdown sweep, a launch that was cut short) only lets go. So a missed call site can never
    /// stop a server session by way of the protocol's default.
    public func stopAndWait(timeout: Duration) async {
        if lock.withLock({ userStopped }) { await terminate() } else { await detach() }
    }

    // MARK: DetachingTransport

    public func detach() async {
        let open = lock.withLock { () -> RemoteStream? in
            detached = true
            defer { stream = nil }
            return stream
        }
        open?.close()
    }

    // MARK: The events

    /// Turns the stream's items into events, one at a time. Used by one consumer only (the stream's `unfolding` closure).
    private final class Source: @unchecked Sendable {
        let host: RemoteHost
        let sessionID: UUID
        /// Nil while the first attach is still being retried (`retry`).
        private(set) var stream: RemoteStream?
        private let retry: (@Sendable () async -> (stream: RemoteStream?, gone: Bool))?
        private var iterator: AsyncStream<StreamItem>.Iterator?
        private var assembler: StreamItemAssembler
        private var ready: [ProcessEvent] = []
        private var finished = false
        private var sawExit = false
        /// Prompts already given to the consumer: one that is both pending and in the stream is shown once. At most `maxPrompts`
        /// are remembered (the oldest go first) and one the agent cancels is forgotten, so a long session does not grow it for ever.
        private var prompts: Set<String> = []
        private var promptOrder: [String] = []
        private static let maxPrompts = 1024

        private func remember(_ id: String) -> Bool {
            guard prompts.insert(id).inserted else { return false }
            promptOrder.append(id)
            if promptOrder.count > Self.maxPrompts { prompts.remove(promptOrder.removeFirst()) }
            return true
        }
        /// After a gap: events completed at or below this seq are the ring's replay, which the transcript reload covers.
        private var skipThrough: UInt64 = 0

        init(host: RemoteHost, sessionID: UUID, stream: RemoteStream?, retry: (@Sendable () async -> (stream: RemoteStream?, gone: Bool))? = nil) {
            self.host = host
            self.sessionID = sessionID
            self.stream = stream
            self.retry = retry
            iterator = stream?.items.makeAsyncIterator()
            assembler = Self.assembler(for: stream)
        }

        /// The assembler for the stream's newest attach. After a gap on an agent stream the daemon goes live (no replay), so only an attach
        /// that is not at a message boundary starts by discarding; a pty's or an older daemon's gap still does (it replays from mid-ring).
        private static func assembler(for stream: RemoteStream?) -> StreamItemAssembler {
            let first = stream?.lastAttachResult
            let boundary = first?.atBoundary ?? true
            if stream?.kind == .agent, first?.gap == true { return StreamItemAssembler(afterGap: !boundary) }
            return StreamItemAssembler(afterGap: (first?.gap ?? false) || !boundary)
        }

        func next() async -> ProcessEvent? {
            while true {
                if !ready.isEmpty { return ready.removeFirst() }
                if finished || Task.isCancelled { return nil }
                if iterator == nil {
                    // The launch's first attach failed: it is tried again here, and the events follow from the start.
                    guard let retry else { finished = true; continue }
                    let outcome = await retry()
                    guard let attached = outcome.stream else {
                        if outcome.gone { ready.append(.exited(status: -1, stderrTail: "the session is gone from the host")) }
                        finished = true
                        continue
                    }
                    stream = attached
                    iterator = attached.items.makeAsyncIterator()
                    assembler = Self.assembler(for: attached)
                    continue
                }
                guard let item = await iterator?.next() else { finished = true; continue }
                await accept(item)
            }
        }

        /// The prompts the agent still waits on, as events, ahead of the stream's.
        func queuePending() async {
            guard let attached = try? await host.agentAttach(sessionID: sessionID) else { return }
            for data in attached.pending {
                guard let event = try? WireCoding.decodeEvent(data), let id = Self.promptID(event), remember(id) else { continue }
                ready.append(event)
            }
        }

        private func accept(_ item: StreamItem) async {
            switch item.kind {
            case StreamItem.noteKind:
                if String(decoding: item.payload, as: UTF8.self) == StreamItem.skippedNoteText {
                    // The daemon skipped the ring and went live: the items after this note start where the attach says.
                    assembler.resetForLiveAttach(atBoundary: stream?.lastAttachResult?.atBoundary ?? true)
                } else {
                    assembler.gap()
                }
                // What the ring replays next the transcript has: skip through where the host was when this attach was answered.
                skipThrough = stream?.lastAttachResult?.lastSeq ?? item.seq
                prompts.removeAll(); promptOrder.removeAll()
                ready.append(.message(.ignored(type: RemoteReplay.gapMarker)))
                await queuePending()
            case StreamItem.endKind:
                if !sawExit {
                    let end = item.end
                    ready.append(.exited(status: end?.status ?? -1, stderrTail: end?.detail ?? ""))
                }
                finished = true
            case StreamItem.dataKind, StreamItem.continuedKind:
                guard let data = assembler.push(item), item.seq > skipThrough,
                      let event = try? WireCoding.decodeEvent(data) else { return }
                // The marker is this transport's own: a stream may not make one.
                if case .message(.ignored(let type)) = event, type == RemoteReplay.gapMarker { return }
                if let id = Self.promptID(event), !remember(id) { return }
                if case .message(.controlCancel(let cancelled)) = event, prompts.remove(cancelled) != nil { promptOrder.removeAll { $0 == cancelled } }
                if case .exited = event { sawExit = true }
                ready.append(event)
            default:
                return
            }
        }

        private static func promptID(_ event: ProcessEvent) -> String? {
            if case .message(.controlRequest(let request)) = event, case .canUseTool = request.kind { return request.requestID }
            return nil
        }
    }
}

extension RemoteSessionTransport {
    /// `Workspace`'s transport factory for a Claude session of a project on `host`: the session is started in the daemon with the
    /// configuration the workspace built (no launch files, no token, no secret: the host makes its own).
    public static func claudeFactory(host: RemoteHost, root: URL) -> TransportFactory {
        { configuration in
            let tools = configuration.alloyTools ?? AlloyToolsRequest(mcp: false, hooks: false)
            return RemoteSessionTransport(host: host, root: root, sessionID: configuration.sessionID,
                                          launch: .claude(configuration, tools: tools))
        }
    }

    /// The same for an ACP agent: only the serialisable part of its configuration (`RemoteACPLaunch`) travels.
    public static func acpFactory(host: RemoteHost, root: URL) -> ACPTransportFactory {
        { configuration in
            let tools = configuration.alloyTools ?? AlloyToolsRequest(mcp: false, hooks: false)
            return RemoteSessionTransport(host: host, root: root, sessionID: configuration.sessionID,
                                          launch: .acp(RemoteACPLaunch(configuration), tools: tools))
        }
    }

    /// A transport that only attaches to the session when the host runs it (no launch): for a restored session found running.
    public static func attaching(host: RemoteHost, root: URL, sessionID: UUID) -> RemoteSessionTransport {
        RemoteSessionTransport(host: host, root: root, sessionID: sessionID, launch: nil)
    }
}
