import AlloyCore
import AlloyRemote
import Foundation

/// One daemon-owned, resumable output stream (a pty or an agent session). It belongs to the daemon process, not to any
/// connection: a client attaches (`StreamRegistry.attach`), reads its items on a dynamic mux channel, loses its link, and
/// attaches again from the last seq it saw.
///
/// Items are binary frames `seq: UInt64 BE | kind: UInt8 | payload` (`StreamFrame`). Every item goes into a `ReplayRing` first
/// (that ring is the only queue: it has a byte cap, and a subscriber that falls further behind than the ring holds gets a note
/// and the oldest retained items instead of everything). A subscriber's pump sends the ring's items after its cursor in order,
/// so replay always precedes live items and a new subscriber gets nothing until its replay is queued (`ready`).
///
/// Work counting: the stream is `Idle` work from `StreamRegistry.create` until `end` (exactly once each).
final class HostStream: @unchecked Sendable {
    /// The largest payload of one data item. Longer payloads are split, so every item fits a mux frame and the ring.
    static let maxChunk = 64 << 10
    /// The longest item of a stream that carries messages (an agent's): half a stream channel's receive window, with the item
    /// header. The mux sends a binary message of at most that size in one frame (`Mux.nextFrame`), and a reader decodes one
    /// delivery at a time, so an item must never be longer. Longer messages go out as continued items (`publishMessage`).
    static let maxMessageItem = Handshake.Windows.otherDefault / 2 - StreamFrame.headerSize

    /// The longest payload of one item of this stream.
    var itemLimit: Int { maxPayload }
    /// The smallest ring a stream accepts (a note and an end item must always fit).
    static let minimumRingCap = 4096

    let id: UUID
    let epoch: UInt64
    let kind: HostRPC.StreamKind
    /// The real root the stream belongs to: a takeover of this root detaches the stream's subscriber.
    let root: String

    /// What a stream's owner (the pty or agent that produces it) receives from the client: raw input bytes.
    ///
    /// The handler is awaited: the channel's next frame is taken only after it returns, so the mux credit of a frame is not
    /// returned until its owner has dealt with it (a pty: until the pty accepted the bytes). That is the back-pressure from a
    /// child that does not read all the way to the client. A handler that must keep one frame in flight across subscribers (a
    /// pty's) serialises itself: this loop is per subscriber, so a replaced subscriber's frame can still be in flight.
    var onInput: (@Sendable (Data) async -> Void)? {
        get { lock.withLock { input } }
        set { lock.withLock { input = newValue } }
    }

    /// Runs once, after the stream has ended, whoever ended it (its producer, or `StreamRegistry.drop`). Assigning a hook to a
    /// stream that has already ended runs it at once (and keeps nothing).
    var onEnd: (@Sendable () -> Void)? {
        get { lock.withLock { endHook } }
        set {
            let now = lock.withLock { () -> (@Sendable () -> Void)? in
                if ended { return newValue }
                endHook = newValue
                return nil
            }
            now?()
        }
    }

    /// A copy of the ring (a value type), for tests.
    var ring: ReplayRing { lock.withLock { replay } }
    var hasEnded: Bool { lock.withLock { ended } }
    var hasSubscriber: Bool { lock.withLock { subscriber != nil } }

    final class Subscriber: @unchecked Sendable {
        let connection: HostConnection
        let clientID: UUID
        let channel: MuxChannel
        /// The seq of the last item sent (or, before the first send, the seq the replay starts after).
        var cursor: UInt64
        /// False until the attach reply is queued: the pump does not run before.
        var ready = false
        var pumping = false
        /// An agent stream's attach that found a gap: the note is sent first (carrying this seq), and the subscriber goes on live
        /// from its cursor, which is the ring's end at attach. The client reloads the transcript on a gap, so the ring's
        /// items would only be skipped (C10). Nil for every other attach.
        var pendingNote: UInt64?
        var inputTask: Task<Void, Never>?
        init(connection: HostConnection, clientID: UUID, channel: MuxChannel, cursor: UInt64) {
            self.connection = connection; self.clientID = clientID; self.channel = channel; self.cursor = cursor
        }
    }

    private let lock = NSLock()
    private var replay: ReplayRing
    private let maxPayload: Int
    private var subscriber: Subscriber?
    private var ended = false
    private var input: (@Sendable (Data) async -> Void)?
    private var endHook: (@Sendable () -> Void)?
    /// Set when `end` has appended its item; the registry drops the stream once that item is acknowledged.
    private var endSeq: UInt64?
    private var workFinished = false
    /// Set by `discardReplay`: the stream left the registry and its ring is gone, so nobody may subscribe (they would wait for an end
    /// item that was released with the ring).
    private var discarded = false
    /// Runs of continued items that were closed, as (first continued seq, closing data seq), the newest last; and the first
    /// seq of the run still open. They answer "does a reader that has seen up to `cursor` stand inside a message?". A run is dropped
    /// only when the ring has dropped its end (`appendLocked`), never by count, so the ring alone bounds them (a run is at least two
    /// items, and the ring holds at most its cap in items).
    private var closedRuns: [(start: UInt64, end: UInt64)] = []
    private var openRun: UInt64?

    /// Only `StreamRegistry.create` makes streams: it counts the stream as work, which `end` later gives back.
    fileprivate init(id: UUID = UUID(), kind: HostRPC.StreamKind, root: String, ringCap: Int, maxItemBytes: Int = HostStream.maxChunk) {
        self.id = id
        self.kind = kind
        self.root = root
        epoch = UInt64.random(in: 1 ..< (1 << 53))  // exact through JSON doubles, like a watch's
        let cap = max(ringCap, Self.minimumRingCap)
        replay = ReplayRing(byteCap: cap)
        // A chunk, its header and the ring's per-entry cost must fit a quarter of the ring, so the ring always holds several.
        maxPayload = min(maxItemBytes, cap / 4 - StreamFrame.headerSize - ReplayRing.entryOverhead)
    }

    // MARK: Producing

    /// Appends one item and sends it to the subscriber when there is one. A `data` payload over `maxChunk` becomes several
    /// items. Ignored once the stream has ended.
    func publish(_ kind: UInt8, _ payload: Data) {
        // The end item is `end`'s alone (it also stops the work count).
        guard kind == StreamItem.dataKind || kind == StreamItem.noteKind || kind == StreamItem.continuedKind else {
            assertionFailure("publish takes data, note and continued items; use end() to end the stream")
            return
        }
        var start = payload.startIndex
        repeat {
            let stop = payload.index(start, offsetBy: maxPayload, limitedBy: payload.endIndex) ?? payload.endIndex
            let chunk = payload[start ..< stop]
            let (accepted, sub) = lock.withLock { () -> (Bool, Subscriber?) in
                guard !ended else { return (false, nil) }
                appendLocked(kind, chunk)
                return (true, startPumpLocked())
            }
            guard accepted else { return }
            if let sub { Self.pump(sub, of: self) }
            start = stop
        } while start < payload.endIndex
    }

    /// Publishes one message (an agent's event) so a reader can always put it back together: up to one item as a single data
    /// item; a longer one as continued items of at most `maxPayload` bytes, then a data item that completes it. All of a message's
    /// items are appended under one hold of the stream's lock, so two tasks publishing at once (the event pump and an approval)
    /// can never interleave the items of their messages.
    func publishMessage(_ payload: Data) {
        let sub = lock.withLock { () -> Subscriber? in
            guard !ended else { return nil }
            var start = payload.startIndex
            while payload.endIndex - start > maxPayload {
                let stop = payload.index(start, offsetBy: maxPayload)
                appendLocked(StreamItem.continuedKind, payload[start ..< stop])
                start = stop
            }
            appendLocked(StreamItem.dataKind, payload[start...])
            return startPumpLocked()
        }
        if let sub { Self.pump(sub, of: self) }
    }

    /// Ends the stream (the process exited): appends the end item, stops counting as work. Only the first call does anything.
    func end(status: Int32, detail: String) {
        // The record must fit the ring whatever the caller passes.
        let record = (try? JSONEncoder().encode(StreamItem.End(status: status, detail: String(detail.prefix(512))))) ?? Data()
        let (sub, first) = lock.withLock { () -> (Subscriber?, Bool) in
            guard !ended else { return (nil, false) }
            ended = true
            endSeq = appendLocked(StreamItem.endKind, record)
            let first = !workFinished
            workFinished = true
            return (startPumpLocked(), first)
        }
        if let sub { Self.pump(sub, of: self) }
        if first {
            Idle.workFinished()
            let hook = lock.withLock { () -> (@Sendable () -> Void)? in defer { endHook = nil }; return endHook }
            hook?()
        }
    }

    @discardableResult
    private func appendLocked(_ kind: UInt8, _ payload: Data) -> UInt64 {
        let seq = replay.append(StreamFrame.encode(seq: replay.lastSeq + 1, kind: kind, payload: payload))
        if kind == StreamItem.continuedKind {
            if openRun == nil { openRun = seq }
        } else if kind == StreamItem.dataKind, let start = openRun {
            closedRuns.append((start, seq))
            // A run that ended before the ring's oldest item can hold no reader's cursor any more.
            while let first = closedRuns.first, first.end < replay.oldestSeq { closedRuns.removeFirst() }
            openRun = nil
        }
        return seq
    }

    /// Whether a reader that has seen everything up to `cursor` is between messages.
    func isAtBoundary(cursor: UInt64) -> Bool { lock.withLock { atBoundaryLocked(cursor: cursor) } }

    /// With the lock held: whether a reader that has seen everything up to `cursor` is between messages.
    private func atBoundaryLocked(cursor: UInt64) -> Bool {
        if let openRun, cursor >= openRun { return false }
        return !closedRuns.contains { $0.start <= cursor && cursor < $0.end }
    }

    /// With the lock held: marks the subscriber as pumping and returns it when a pump must start.
    private func startPumpLocked() -> Subscriber? {
        guard let sub = subscriber, sub.ready, !sub.pumping, sub.cursor < replay.lastSeq || sub.pendingNote != nil else { return nil }
        sub.pumping = true
        return sub
    }

    // MARK: Subscribing

    /// Makes `sub` the stream's only subscriber, replacing (and detaching) the previous one. Returns the answer for the client, or nil
    /// when the stream was discarded (dropped from the registry) meanwhile.
    func subscribe(connection: HostConnection, clientID: UUID, channel: MuxChannel, after: UInt64?) -> (HostRPC.StreamAttachResult, Subscriber)? {
        let sub = Subscriber(connection: connection, clientID: clientID, channel: channel, cursor: 0)
        // Input arrives on the same channel; a stream that takes none (an agent's) just drains it. Set before the subscriber
        // is published, so a concurrent `release` always sees it.
        sub.inputTask = Task { [weak self] in
            for await data in channel.binary {
                if let handler = self?.onInput { await handler(data) }
            }
        }
        let attached = lock.withLock { () -> (HostRPC.StreamAttachResult, Subscriber?)? in
            guard !discarded else { return nil }
            let old = subscriber
            var gap = false
            if let after, case .gapTooLarge = replay.resume(after: after) { gap = true }
            sub.cursor = after ?? replay.lastSeq
            // C10: an agent stream that cannot replay what the client missed does not replay the rest either: the client reloads the
            // transcript on a gap and would skip those items. It gets the note, then live items only. A pty replays what it holds.
            if gap, kind == .agent {
                sub.cursor = replay.lastSeq
                sub.pendingNote = replay.lastSeq
            }
            subscriber = sub
            return (HostRPC.StreamAttachResult(channel: channel.id, epoch: epoch, lastSeq: replay.lastSeq, gap: gap, oldest: replay.oldestSeq,
                                                    atBoundary: atBoundaryLocked(cursor: sub.cursor)), old)
        }
        guard let (result, old) = attached else {
            sub.inputTask?.cancel()
            return nil
        }
        if let old { Self.release(old) }
        return (result, sub)
    }

    /// Lets the subscriber receive: the attach reply is queued, so its replay and live items may follow.
    func activate(_ sub: Subscriber) {
        let start = lock.withLock { () -> Subscriber? in
            guard subscriber === sub, !sub.ready else { return nil }
            sub.ready = true
            return startPumpLocked()
        }
        if let start { Self.pump(start, of: self) }
    }

    /// Detaches `sub` if it is still the subscriber, and closes its channel.
    @discardableResult
    func unsubscribe(_ sub: Subscriber) -> Bool {
        let removed = lock.withLock { () -> Bool in
            guard subscriber === sub else { return false }
            subscriber = nil
            return true
        }
        if removed { Self.release(sub) }
        return removed
    }

    /// Releases the replay ring and the message-run bookkeeping (the stream left the registry: nobody can attach to it again), and
    /// detaches whoever is subscribed. All under one lock hold: a subscribe is ordered either before it (the subscriber is detached
    /// here, after the end item it may have been sent) or after it (refused: `discarded`), so an attach never stays subscribed to an
    /// emptied ring waiting for an end that was released with it.
    func discardReplay() {
        let sub = lock.withLock { () -> Subscriber? in
            discarded = true
            replay = ReplayRing(byteCap: Self.minimumRingCap)
            closedRuns = []
            openRun = nil
            defer { subscriber = nil }
            return subscriber
        }
        if let sub { Self.release(sub) }
    }

    /// Detaches whoever is subscribed (the stream was dropped).
    func detachSubscriber() {
        let sub = lock.withLock { () -> Subscriber? in
            defer { subscriber = nil }
            return subscriber
        }
        if let sub { Self.release(sub) }
    }

    /// The current subscriber, if its connection is `token`.
    func subscriber(of token: UInt64) -> Subscriber? {
        lock.withLock { subscriber?.connection.token == token ? subscriber : nil }
    }

    /// The current subscriber, if its client is `clientID`.
    func subscriber(ofClient clientID: UUID) -> Subscriber? {
        lock.withLock { subscriber?.clientID == clientID ? subscriber : nil }
    }

    /// Frees ring space up to `seq` for an agent stream. A pty's ring is its scrollback: a reattach (a reopened window, a second
    /// Mac, an adopted pane) replays all of it, so an ack never evicts from it (it stays bounded by its cap; an ended pty's ring
    /// goes when the stream is dropped). True when the stream has ended and this acknowledged its end item.
    func acknowledge(through seq: UInt64) -> Bool {
        lock.withLock {
            if kind != .pty { replay.acknowledge(through: seq) }
            if let endSeq { return seq >= endSeq }
            return false
        }
    }

    // MARK: Pump

    private static func release(_ sub: Subscriber) {
        sub.inputTask?.cancel()
        let channel = sub.channel
        Task { await channel.close() }
    }

    private enum Step {
        case note(seq: UInt64)
        case items([ReplayResume.Entry])
        case gap(oldest: UInt64)
    }

    /// Sends `sub` everything after its cursor, then returns (a later `publish` starts a new pump). One pump per subscriber.
    private static func pump(_ sub: Subscriber, of stream: HostStream) {
        Task {
            while true {
                let step = stream.lock.withLock { () -> Step? in
                    guard stream.subscriber === sub else { sub.pumping = false; return nil }
                    if let seq = sub.pendingNote { return .note(seq: seq) }
                    switch stream.replay.resume(after: sub.cursor) {
                    case .items(let entries):
                        if entries.isEmpty { sub.pumping = false; return nil }
                        return .items(entries)
                    case .gapTooLarge(let oldest):
                        return .gap(oldest: oldest)
                    }
                }
                guard let step else { return }
                do {
                    switch step {
                    case .note(let seq):
                        try await sub.channel.sendBinary(StreamFrame.encode(seq: seq, kind: StreamItem.noteKind,
                                                                           payload: Data(StreamItem.skippedNoteText.utf8)))
                        stream.lock.withLock { if stream.subscriber === sub { sub.pendingNote = nil } }
                    case .gap(let oldest):
                        // The ring dropped what this subscriber had not been sent: say so, then continue from what is left.
                        try await sub.channel.sendBinary(StreamFrame.encode(seq: oldest &- 1, kind: StreamItem.noteKind,
                                                                           payload: Data("earlier output trimmed".utf8)))
                        stream.lock.withLock { if stream.subscriber === sub { sub.cursor = oldest &- 1 } }
                    case .items(let entries):
                        for entry in entries {
                            guard stream.lock.withLock({ stream.subscriber === sub }) else { break }
                            try await sub.channel.sendBinary(entry.payload)
                            stream.lock.withLock { if stream.subscriber === sub { sub.cursor = entry.seq } }
                        }
                    }
                } catch {
                    // The channel (or the mux) is gone: the subscriber is too. A new attach starts afresh.
                    stream.lock.withLock {
                        if stream.subscriber === sub { stream.subscriber = nil }
                        sub.pumping = false
                    }
                    sub.inputTask?.cancel()
                    return
                }
            }
        }
    }
}

/// Every stream of the daemon process, by id. It outlives connections: a stream keeps running (and keeps its ring) while no
/// client is attached.
///
/// A stream is dropped when it has ended and its last item is acknowledged, when the daemon goes idle (an ended stream nobody
/// came back for; a running stream is `Idle` work, so the daemon is never idle while one runs), or by `drop`.
final class StreamRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [UUID: HostStream] = [:]
    private var hooked: Set<UInt64> = []
    private var removalObservers: [@Sendable (UUID) -> Void] = []
    #if DEBUG
    /// TEST ONLY: runs in `attachDeferred` after the stream was checked to be registered and before the subscribe, to land a drop there.
    var beforeSubscribe: (@Sendable () -> Void)?
    #endif

    /// `registerIdle` (the daemon passes `Idle.register`) is given the drop to run on idle entry; tests pass a closure that
    /// keeps it.
    init(registerIdle: ((@escaping @Sendable () -> Void) -> Void)? = nil) {
        registerIdle? { [weak self] in self?.dropEnded() }
    }

    /// A new stream, counted as work until it ends. `root` is resolved to its real path here (symbolic links followed, as
    /// `Projects` keys roots), so takeover and `list(root:)` match whatever spelling the creator used.
    func create(kind: HostRPC.StreamKind, root: String, ringCap: Int, maxItemBytes: Int = HostStream.maxChunk) -> HostStream {
        let stream = HostStream(kind: kind, root: Projects.resolve(Projects.normalize(root)), ringCap: ringCap, maxItemBytes: maxItemBytes)
        Idle.workStarted()  // outside the lock: idle entry runs `dropEnded` under Idle's lock
        lock.withLock { streams[stream.id] = stream }
        return stream
    }

    func stream(_ id: UUID) -> HostStream? { lock.withLock { streams[id] } }

    /// Registers `observer`, called (outside the registry's lock) with the id of every stream that leaves the registry.
    func addRemovalObserver(_ observer: @escaping @Sendable (UUID) -> Void) {
        lock.withLock { removalObservers.append(observer) }
    }

    /// Tells the observers (outside the lock; `dropEnded` runs under `Idle`'s lock, so none may call back into `Idle`).
    private func notifyRemoved(_ ids: [UUID]) {
        let observers = lock.withLock { removalObservers }
        for id in ids { for observer in observers { observer(id) } }
    }

    /// The live streams under `root` (a stream whose root is `root` or below it).
    func list(root: String) -> [HostStream] {
        lock.withLock { streams.values.filter { Projects.contains(root: root, path: $0.root) } }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    var count: Int { lock.withLock { streams.count } }

    /// Attaches `connection` as the stream's subscriber over a fresh mux channel and returns the answer. Throws
    /// `HostRPCError.unknownStream` for an unknown id or a stale epoch.
    func attach(_ id: UUID, epoch: UInt64, after: UInt64?, connection: HostConnection) async throws -> HostRPC.StreamAttachResult {
        let (result, activation) = try await attachDeferred(id, epoch: epoch, after: after, connection: connection, recheck: nil)
        activation()
        return result
    }

    /// `attach` that holds the replay and live items back until the returned activation runs (the service runs it after the
    /// reply is queued, so the answer precedes the first item). It activates exactly the subscriber this attach made.
    ///
    /// `recheck` runs once the subscriber is installed: the caller's ownership check ran before the attach, and a takeover that
    /// landed meanwhile would otherwise leave the old owner subscribed. If it throws, the subscriber is removed and the error
    /// is the attach's.
    func attachDeferred(_ id: UUID, epoch: UInt64, after: UInt64?, connection: HostConnection, recheck: (() throws -> Void)? = nil) async throws
        -> (HostRPC.StreamAttachResult, @Sendable () -> Void) {
        guard let stream = stream(id), stream.epoch == epoch else { throw HostRPCError.unknownStream }
        guard let mux = connection.mux, let identity = connection.identity else { throw HostRPCError.notAttached }
        // The mux sends an item in one delivery only when it is at most half the reader's window (see `Mux.nextFrame`).
        guard mux.peerWindows.other / 2 >= stream.itemLimit + StreamFrame.headerSize else {
            throw JSONRPCErrors.invalid("the client's stream window (\(mux.peerWindows.other) bytes) is too small for this stream's items")
        }
        let channel = await mux.openNew()
        // Dropped (or the connection ended) while the channel was opening.
        guard self.stream(id) === stream, !connection.isClosed else {
            await channel.close()
            throw HostRPCError.unknownStream
        }
        #if DEBUG
        beforeSubscribe?()
        #endif
        // Dropped between the check above and here: the ring is gone with its end item, so say so instead of subscribing to nothing.
        guard let (result, sub) = stream.subscribe(connection: connection, clientID: identity.clientID, channel: channel, after: after) else {
            await channel.close()
            throw HostRPCError.unknownStream
        }
        hookClose(of: connection)
        do { try recheck?() } catch {
            stream.unsubscribe(sub)
            throw error
        }
        return (result, { stream.activate(sub) })
    }

    /// `stream.ack`: frees ring space; an ended stream whose end is acknowledged is dropped. Only the stream's subscriber may
    /// acknowledge (`notAttached` otherwise); an unknown stream is ignored.
    func acknowledge(_ id: UUID, through seq: UInt64, connection: HostConnection) throws {
        guard let stream = stream(id) else { return }
        guard stream.subscriber(of: connection.token) != nil else { throw HostRPCError.notAttached }
        if stream.acknowledge(through: seq) { drop(id) }
    }

    /// `stream.close`: closes this connection's channel of the stream. The stream goes on.
    func close(_ id: UUID, connection: HostConnection, channel: UInt32? = nil) {
        guard let stream = stream(id), let sub = stream.subscriber(of: connection.token) else { return }
        if let channel, sub.channel.id != channel { return }
        stream.unsubscribe(sub)
    }

    /// A connection ended: its streams lose their subscriber (their rings keep filling, bounded).
    func detach(connection: HostConnection) {
        let all = lock.withLock { Array(streams.values) }
        for stream in all {
            if let sub = stream.subscriber(of: connection.token) { stream.unsubscribe(sub) }
        }
    }

    /// `client` lost `root` to another client: its subscriptions to streams under `root` end, their channels close.
    func takeover(root: String, clientID: UUID) {
        let all = lock.withLock { Array(streams.values) }
        for stream in all where Projects.overlap(stream.root, root) {
            if let sub = stream.subscriber(ofClient: clientID) { stream.unsubscribe(sub) }
        }
    }

    /// Removes the stream. One that is still running is ended first (so its work stops counting).
    func drop(_ id: UUID) {
        guard let stream = lock.withLock({ streams.removeValue(forKey: id) }) else { return }
        stream.end(status: -1, detail: "stream dropped")
        stream.detachSubscriber()
        stream.discardReplay()  // after the detach: a pump still running must not see an emptied ring
        notifyRemoved([id])
    }

    /// Drops every stream that has ended (idle entry, which holds `Idle`'s lock: nothing here may call back into `Idle`; an
    /// ended stream already stopped counting as work).
    func dropEnded() {
        let ended = lock.withLock { () -> [HostStream] in
            let ended = streams.values.filter(\.hasEnded)
            for stream in ended { streams[stream.id] = nil }
            return Array(ended)
        }
        for stream in ended {
            stream.detachSubscriber()
            stream.discardReplay()
        }
        notifyRemoved(ended.map(\.id))
    }

    /// Moves the registry's takeover handling onto `projects`: a root moving to another client detaches the old client's
    /// subscribers of the streams under it.
    func bind(to projects: Projects) {
        projects.onTakeover { [weak self] root, clientID in self?.takeover(root: root, clientID: clientID) }
    }

    private func hookClose(of connection: HostConnection) {
        let token = connection.token
        guard lock.withLock({ hooked.insert(token).inserted }) else { return }
        connection.onClose { [weak self, weak connection] in
            guard let self else { return }
            lock.withLock { _ = hooked.remove(token) }
            if let connection { detach(connection: connection) }
        }
    }
}
