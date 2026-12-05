import AlloyCore
import Foundation

/// The client end of a daemon-owned resumable stream (a terminal, or an agent session): `RemoteHost.attachStream`.
///
/// `items` yields the stream's items in order, each seq at most once, whatever happens to the link: on a reconnect
/// (`RemoteHost.replace(link:)`) the stream attaches again from `lastSeq` on the new link and the same `items` carries on.
/// The consumer pulls: the next frame is read from the channel only when `items` is asked for its next element, so a slow
/// consumer stalls the mux channel's flow control instead of growing a buffer here. Nothing is queued in this class.
///
/// Acks: `stream.ack {through: lastSeq}` goes out after every 64 KiB or 256 items delivered (and at once for the end item),
/// whichever comes first, with no timer. At most one ack is in flight; items delivered meanwhile are covered by one more.
///
/// An end item (`StreamItem.endKind`) is the last element: `items` finishes after it. When the daemon no longer has the stream
/// (it restarted, or dropped it) a re-attach ends `items` with a synthetic end item (status -1).
///
/// Like a watch, a stream follows its `root`. When another Mac takes the root over the stream parks: `items` stays open and
/// delivers nothing (consumers learn of the takeover from `RemoteHost.takenOver`). When this Mac attaches the root again
/// (`RemoteHost.attach(root:)`, "Reopen here") the stream attaches from `lastSeq` and carries on. A re-attach that fails for a
/// transient reason (a timeout, an unavailable link) is retried with the watches' backoff while its link is current. Consumers
/// never re-attach themselves. Call `close()` when done: it detaches from the daemon and frees the channel. It never kills the
/// stream.
public final class RemoteStream: @unchecked Sendable {
    /// Delivered bytes (header included) after which the consumer's position is acknowledged.
    static let ackBytes = 64 << 10
    /// Delivered items after which the consumer's position is acknowledged.
    static let ackItems = 256

    public let id: UUID
    public let epoch: UInt64
    public let kind: HostRPC.StreamKind
    /// The project root the stream follows, as the app spells it (what `RemoteHost.attach(root:)` was given).
    public let root: String
    /// The items, in order. Single consumer.
    public let items: AsyncStream<StreamItem>

    /// The seq of the last item delivered to the consumer (0 before the first).
    public var lastSeq: UInt64 { lock.withLock { state.lastSeq } }

    /// What the newest attach answered (the daemon's `lastSeq` then, `gap`, `atBoundary`); nil before the first attach binds. Set
    /// before the attach's items can be read, so a consumer that sees a note item finds the answer that produced it.
    public var lastAttachResult: HostRPC.StreamAttachResult? { lock.withLock { state.attachResult } }

    /// Whether the stream reads from a channel now (false while parked, between links, or after it ended).
    var isBound: Bool { lock.withLock { state.binding != nil } }

    private final class IteratorBox: @unchecked Sendable {
        var iterator: AsyncStream<Data>.Iterator
        init(_ iterator: AsyncStream<Data>.Iterator) { self.iterator = iterator }
        func next() async -> Data? { await iterator.next() }
    }

    private final class Weak: @unchecked Sendable { weak var value: RemoteStream? }

    private typealias Binding = (box: IteratorBox, generation: UInt64)

    private struct State {
        var lastSeq: UInt64
        var acksRequested = 0
        var channel: MuxChannel?
        var binding: Binding?
        var generation: UInt64 = 0
        var waiters: [UInt64: CheckedContinuation<Binding?, Never>] = [:]
        var nextWaiter: UInt64 = 0
        /// No more items will be read (closed, ended, or lost).
        var finished = false
        var pendingEnd: StreamItem?
        var unackedBytes = 0
        var unackedItems = 0
        var ackInFlight = false
        var ackDirty = false
        /// Counts re-attach requests: only the newest one's retry loop may go on (a takeover, or a newer request, ends the rest).
        var resumeToken: UInt64 = 0
        /// The newest link generation a channel was installed from: a bind from an older link is refused (a bind that was
        /// descheduled across a reconnect must not replace the new link's channel). Kept here, under this lock, so no check
        /// needs the host's lock together with this one.
        var boundConnection: UInt64 = 0
        /// A heal (re-attach after the daemon closed our channel on a live link) is scheduled; one at a time.
        var healPending = false
        /// Heals since an item last arrived: the backoff step, so a daemon that keeps closing the channel is not hammered.
        var healStreak = 0
        var resumeTask: Task<Void, Never>?
        /// The answer to the newest `stream.attach` this stream bound from.
        var attachResult: HostRPC.StreamAttachResult?
    }

    /// Lock order: never held together with `RemoteHost.lock` (neither nests inside the other).
    private let lock = NSLock()
    private var state: State
    private weak var host: RemoteHost?

    init(host: RemoteHost, id: UUID, epoch: UInt64, kind: HostRPC.StreamKind, root: String, after: UInt64?) {
        self.host = host
        self.root = root
        self.id = id
        self.epoch = epoch
        self.kind = kind
        state = State(lastSeq: after ?? 0)
        let me = Weak()
        items = AsyncStream(unfolding: { await me.value?.next() })
        me.value = self
    }

    // MARK: Consuming

    private func next() async -> StreamItem? {
        while true {
            // A cancelled consumer (a window that closed, a session that stopped) must not stay suspended here holding the host.
            if Task.isCancelled { return nil }
            guard let binding = await bound() else { return lock.withLock { state.pendingEnd.take() } }
            guard let data = await binding.box.next() else {
                if Task.isCancelled { return nil }
                // The channel ended (the link died, or the daemon closed it): wait for the next attach.
                let orphaned = lock.withLock { () -> Bool in
                    guard state.generation == binding.generation else { return false }
                    state.binding = nil; state.channel = nil
                    return !state.finished
                }
                // On a live link this is an orphaned channel (the daemon keeps one subscriber per stream, so a second attach
                // closed ours): attach again, outside this stream's lock.
                if orphaned { host?.healStream(self) }
                continue
            }
            if let item = accept(data, generation: binding.generation) { return item }
        }
    }

    /// The channel to read now, waiting while there is none; nil once the stream is finished or the waiting task is cancelled.
    private func bound() async -> Binding? {
        let key = lock.withLock { () -> UInt64 in defer { state.nextWaiter += 1 }; return state.nextWaiter }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Binding?, Never>) in
                let immediate: Binding?? = lock.withLock {
                    if state.finished { return .some(nil) }
                    if let binding = state.binding { return .some(binding) }
                    state.waiters[key] = continuation
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate); return }
                // Cancelled before the waiter was in the table (the handler below found nothing to resume): resume it here.
                if Task.isCancelled, let waiter = lock.withLock({ state.waiters.removeValue(forKey: key) }) { waiter.resume(returning: nil) }
            }
        } onCancel: {
            // Resumed once: whoever removes the waiter from the table resumes it.
            let waiter = lock.withLock { state.waiters.removeValue(forKey: key) }
            waiter?.resume(returning: nil)
        }
    }

    /// Decodes one frame; the item to hand the consumer, or nil for a frame to skip (stale channel, repeat, malformed).
    private func accept(_ data: Data, generation: UInt64) -> StreamItem? {
        guard let item = StreamFrame.decode(data) else { return nil }
        enum Outcome { case skip, deliver(ack: Bool, ended: Bool) }
        let outcome = lock.withLock { () -> Outcome in
            guard state.generation == generation, !state.finished else { return .skip }
            if item.kind == StreamItem.noteKind {
                // A note the daemon sends for this attach alone (a gap, a skipped replay) carries a seq at or behind the cursor, or one
                // the attach moves the cursor to: it is delivered. A note the stream itself holds in its ring has a seq of its own past the
                // cursor: it advances the cursor and counts for acks like any item, so a re-attach does not replay it.
                guard item.seq > state.lastSeq else { return .deliver(ack: false, ended: false) }
            } else {
                guard item.seq > state.lastSeq else { return .skip }
            }
            state.lastSeq = item.seq
            state.healStreak = 0
            state.unackedBytes += item.payload.count + StreamFrame.headerSize
            state.unackedItems += 1
            let ended = item.kind == StreamItem.endKind
            if ended { state.finished = true }
            return .deliver(ack: ended || state.unackedBytes >= Self.ackBytes || state.unackedItems >= Self.ackItems, ended: ended)
        }
        guard case .deliver(let ack, let ended) = outcome else { return nil }
        if ack { requestAck() }
        if ended { release() }
        return item
    }

    // MARK: Acks

    /// Acknowledges the stream's position now and waits for the daemon's answer, without waiting for the usual item or byte count. A
    /// stream attached live (`after: nil`) stands at the daemon's last seq, so this is how an ended stream is let go without reading its
    /// ring (the daemon drops an ended stream once its end item is acknowledged). Best effort: false when it did not reach the daemon.
    @discardableResult
    public func acknowledge() async -> Bool {
        guard let host else { return false }
        let through = lock.withLock { () -> UInt64 in
            state.unackedBytes = 0
            state.unackedItems = 0
            return state.lastSeq
        }
        let reply: HostRPC.Empty? = try? await host.call(.streamAck, HostRPC.StreamAckParams(streamID: id, through: through), timeout: .seconds(10))
        return reply != nil
    }

    /// How many times delivery asked for an acknowledgement (tests: that none was asked for before the threshold).
    var acksRequested: Int { lock.withLock { state.acksRequested } }

    private func requestAck() {
        let through = lock.withLock { () -> UInt64? in
            state.acksRequested += 1
            if state.ackInFlight { state.ackDirty = true; return nil }
            state.ackInFlight = true
            state.unackedBytes = 0
            state.unackedItems = 0
            return state.lastSeq
        }
        guard var through else { return }
        Task { [weak self] in
            while true {
                guard let self, let host = self.host else { return self?.endAcks() ?? () }
                // Best effort: an ack that fails (the link is down) is covered by the next one or by the re-attach.
                let _: HostRPC.Empty? = try? await host.call(.streamAck, HostRPC.StreamAckParams(streamID: self.id, through: through),
                                                              timeout: .seconds(10))
                let again = self.lock.withLock { () -> UInt64? in
                    guard self.state.ackDirty else { self.state.ackInFlight = false; return nil }
                    self.state.ackDirty = false
                    self.state.unackedBytes = 0
                    self.state.unackedItems = 0
                    return self.state.lastSeq
                }
                guard let again else { return }
                through = again
            }
        }
    }

    private func endAcks() { lock.withLock { state.ackInFlight = false } }

    // MARK: Input and closing

    /// Sends stream input (a terminal's keystrokes) to the daemon. Throws `HostUnavailable` while the stream has no channel
    /// (between a link's loss and its re-attach) or after it ended.
    public func send(_ input: Data) async throws {
        guard let channel = lock.withLock({ state.channel }) else { throw HostUnavailable() }
        do { try await channel.sendBinary(input) } catch { throw HostUnavailable() }
    }

    /// Detaches this client from the stream and ends `items`. The stream itself keeps running on the daemon.
    public func close() {
        let (channel, waiters, wasFinished) = lock.withLock { () -> (MuxChannel?, [CheckedContinuation<Binding?, Never>], Bool) in
            let was = state.finished
            state.finished = true
            defer { state.channel = nil; state.binding = nil; state.waiters = [:] }
            return (state.channel, Array(state.waiters.values), was)
        }
        for waiter in waiters { waiter.resume(returning: nil) }
        host?.unregisterStream(self)
        let id = id, host = host
        Task {
            if !wasFinished { let _: HostRPC.Empty? = try? await host?.call(.streamClose, HostRPC.StreamCloseParams(streamID: id, channel: channel?.id), timeout: .seconds(5)) }
            await channel?.close()
        }
    }

    /// The end item was delivered: the stream is over for this client.
    private func release() {
        let channel = lock.withLock { () -> MuxChannel? in defer { state.channel = nil; state.binding = nil }; return state.channel }
        host?.unregisterStream(self)
        if let channel { Task { await channel.close() } }
    }

    // MARK: Attaching

    /// `stream.attach` on `connection` and reads from the channel it answers with. `after` is the seq the client has seen
    /// (nil: live only).
    /// `requireCurrent: false` is for tests, which drive binds from connections the host no longer calls current.
    @discardableResult
    func bind(on connection: RemoteHost.Connection, after: UInt64?, requireCurrent: Bool = true) async throws -> Bool {
        guard let host else { throw HostUnavailable() }
        let result: HostRPC.StreamAttachResult = try await host.call(
            .streamAttach, HostRPC.StreamAttachParams(streamID: id, epoch: epoch, after: after), on: connection,
            timeout: RemoteHost.attachTimeout)
        let channel = await connection.link.mux.open(result.channel)
        let box = IteratorBox(channel.binary.makeAsyncIterator())
        // Read before taking this stream's lock: the host's lock is never held while a stream's is taken, nor the reverse.
        let isCurrent = !requireCurrent || host.isCurrent(connection)
        let generationOfConnection = connection.generation
        let outcome = lock.withLock { () -> (accepted: Bool, waiters: [CheckedContinuation<Binding?, Never>], old: MuxChannel?) in
            // Closed meanwhile, or a newer link took over: this channel is not needed.
            guard !state.finished, isCurrent, generationOfConnection >= state.boundConnection else { return (false, [], nil) }
            state.boundConnection = generationOfConnection
            state.generation += 1
            let old = state.channel
            state.channel = channel
            state.attachResult = result
            state.binding = (box, state.generation)
            if after == nil { state.lastSeq = result.lastSeq }
            // The ring no longer reaches back to what the consumer saw. A pty continues from what the ring holds; an agent stream's
            // daemon skips the ring and goes on live from its end (the consumer reloads the transcript on a gap, C10).
            if result.gap { state.lastSeq = max(state.lastSeq, kind == .agent ? result.lastSeq : result.oldest &- 1) }
            defer { state.waiters = [:] }
            return (true, Array(state.waiters.values), old)
        }
        guard outcome.accepted else { await channel.close(); return false }
        if let old = outcome.old { Task { await old.close() } }
        for waiter in outcome.waiters { waiter.resume(returning: (box, lock.withLock { state.generation })) }
        return true
    }

    enum RebindOutcome: Sendable { case attached, gone, parked, retry }

    /// Attach again on `connection` from `lastSeq` (a reconnect, or "Reopen here"). A stream the daemon no longer has ends
    /// `items`. `parked`: nothing to do until the root is attached again (another Mac owns it, or the link is no longer
    /// current). `retry`: a transient failure.
    func rebind(on connection: RemoteHost.Connection) async -> RebindOutcome {
        if lock.withLock({ state.finished }) { return .gone }
        #if DEBUG
        if host?.consumeStreamAttachFault() == true { return .retry }
        #endif
        do {
            return try await bind(on: connection, after: lastSeq) ? .attached : .parked
        } catch let error as NSError where error.domain == "AlloyRemote" && error.code == HostRPC.ErrorCode.unknownStream.rawValue {
            lost()
            return .gone
        } catch HostAccessError.takenOver {
            return .parked
        } catch {
            AlloyLog.logger(.remote).notice("stream re-attach failed: \(String(describing: error), privacy: .private)")
            return .retry
        }
    }

    /// Starts a re-attach request: it supersedes (and cancels the retry loop of) every earlier one, so a request can never be
    /// swallowed by a loop that was already on its way out.
    func beginResume() -> UInt64 {
        lock.withLock {
            state.resumeToken += 1
            state.resumeTask?.cancel()
            state.resumeTask = nil
            return state.resumeToken
        }
    }

    /// The newest link generation this stream was bound from (for tests).
    var boundConnectionGeneration: UInt64 { lock.withLock { state.boundConnection } }

    func isResumeCurrent(_ token: UInt64) -> Bool { lock.withLock { state.resumeToken == token } }

    /// Hands over the retry loop of request `token` (cancelled at once when the request has been superseded meanwhile).
    func setResumeTask(_ task: Task<Void, Never>, token: UInt64) {
        let stale = lock.withLock { () -> Bool in
            guard state.resumeToken == token else { return true }
            state.resumeTask = task
            return false
        }
        if stale { task.cancel() }
    }

    var isFinished: Bool { lock.withLock { state.finished } }

    /// Claims the one pending heal: nil when one is already scheduled or the stream is over, else the wait before it runs
    /// (none for the first, then the backoff `delays`).
    func beginHeal(delays: [Duration]) -> Duration? {
        lock.withLock {
            guard !state.finished, !state.healPending else { return nil }
            state.healPending = true
            defer { state.healStreak += 1 }
            return state.healStreak == 0 ? .zero : delays[min(state.healStreak - 1, delays.count - 1)]
        }
    }

    func endHeal() { lock.withLock { state.healPending = false } }

    /// The resume token now (a takeover notes it before it collects the streams, then cancels only if it is unchanged).
    var currentResumeToken: UInt64 { lock.withLock { state.resumeToken } }

    /// The root was taken over: no re-attach (running or retrying) of a request made up to `token` goes on. A request begun
    /// since (the root attached again meanwhile) is newer than the takeover and is left alone.
    func cancelResume(ifToken token: UInt64) {
        lock.withLock {
            guard state.resumeToken == token else { return }
            state.resumeToken += 1
            state.resumeTask?.cancel()
            state.resumeTask = nil
        }
    }

    private func lost() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Binding?, Never>] in
            guard !state.finished else { return [] }
            state.finished = true
            let detail = "the stream is gone from the host"
            state.pendingEnd = StreamItem(seq: state.lastSeq, kind: StreamItem.endKind,
                                          payload: (try? JSONEncoder().encode(StreamItem.End(status: -1, detail: detail))) ?? Data())
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: nil) }
        release()
    }
}

extension Optional {
    fileprivate mutating func take() -> Wrapped? {
        defer { self = nil }
        return self
    }
}

extension RemoteHost {
    /// Attaches to the daemon's stream `id` (created by whoever owns the pty or agent; `epoch` is its epoch), which belongs to
    /// the project `root` this Mac has attached. `after` is the seq the caller has already seen: the default 0 replays
    /// everything the daemon still holds (a fresh stream loses nothing produced before this call); nil is live only. The returned
    /// stream follows its root and re-attaches itself on every reconnect and take-back (see `RemoteStream`). A stream already
    /// open for `id` is returned as it is (never a second one, even for concurrent calls), whatever `after` says. That is one object with
    /// one single-consumer `items`: callers sharing it must not both iterate it. A caller that gets the existing stream while the
    /// first attach is still binding gets it unbound; it carries on once the bind lands, and is lost with it if the bind fails.
    public func attachStream(id: UUID, epoch: UInt64, kind: HostRPC.StreamKind, root: URL, after: UInt64? = 0) async throws -> RemoteStream {
        // One open stream per id: a second attach of the same id (a restore finding a pane already attached) returns it.
        var stream: RemoteStream
        while true {
            let found = streamForAttach(id: id) { RemoteStream(host: self, id: id, epoch: epoch, kind: kind, root: Self.plain(root.path), after: after) }
            stream = found.stream
            if found.created { break }
            // The stream's own lock is taken here, outside the host's. A closed one that has not left the table yet is replaced.
            if !stream.isFinished { return stream }
            unregisterStream(stream)
        }
        do { try await stream.bind(on: currentConnection, after: after) } catch {
            // Finished, not just forgotten: a caller that was handed this stream while its first bind was in flight must see its
            // `items` end, not wait on a stream nothing will ever bind.
            stream.close()
            throw error
        }
        return stream
    }

    /// After a reconnect: every open stream attaches again on the new link, `reattachParallelism` at a time.
    func reattachStreams(on connection: Connection) async {
        await Self.forEach(openStreams(), limit: Self.reattachParallelism) { [self] in await resumeStream($0, on: connection) }
    }

    /// A stream's channel ended while unfinished. When it was bound on the current, live link and its root is still ours, attach
    /// it again (after the retry backoff when this keeps happening). Never under a lock; a link's loss, a takeover or a closed
    /// stream is left to `replace`, `attach(root:)` and `close`.
    func healStream(_ stream: RemoteStream) {
        let connection = currentConnection
        guard !connection.ended, stream.boundConnectionGeneration == connection.generation, !isLost(root: stream.root),
              let delay = stream.beginHeal(delays: watchRetryDelays) else { return }
        Task { [weak self] in
            let waited: Bool
            if delay == .zero { waited = true } else { waited = await connection.sleep(for: delay) }
            stream.endHeal()
            guard waited, let self, !stream.isBound, !stream.isFinished, isCurrent(connection), !connection.ended,
                  !isLost(root: stream.root) else { return }
            await resumeStream(stream, on: connection)
        }
    }

    /// One attempt now; when it fails for a transient reason, a background loop retries after `watchRetryDelays` for as long as
    /// `connection` is current (and until the root is lost to another Mac, or the stream is gone).
    func resumeStream(_ stream: RemoteStream, on connection: Connection) async {
        let token = stream.beginResume()
        guard await attemptStream(stream, on: connection) == .retry, stream.isResumeCurrent(token) else { return }
        let delays = watchRetryDelays
        let task = Task { [weak self, connection] in
            var attempt = 0
            while !Task.isCancelled, stream.isResumeCurrent(token) {
                let delay = delays[min(attempt, delays.count - 1)]
                attempt += 1
                guard await connection.sleep(for: delay), let self, stream.isResumeCurrent(token) else { break }
                if await attemptStream(stream, on: connection) != .retry { break }
            }
        }
        stream.setResumeTask(task, token: token)
    }

    private func attemptStream(_ stream: RemoteStream, on connection: Connection) async -> RemoteStream.RebindOutcome {
        guard isCurrent(connection), !connection.ended, !isLost(root: stream.root) else { return .parked }
        return await stream.rebind(on: connection)
    }
}
