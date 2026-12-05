import AlloyRPC
import Foundation

public enum MuxError: Error, Equatable { case closed, protocolViolation }

/// Why a mux ended, so the owner can choose between reconnecting and failing.
public enum MuxCloseReason: Sendable, Equatable {
    /// `close()`, or the byte stream ended.
    case clean
    /// The byte stream did not decode as frames.
    case decodeError
    /// The peer broke the protocol (over its credit, an unknown control type, too many unopened channels, a control flood).
    case protocolViolation
    /// Writing to the wire failed.
    case sendFailure
}

/// Many logical channels over one byte stream. Channel 0 carries control frames; user channels are 1...
///
/// Channels 1 (control JSON-RPC) and 2 (blobs) are reserved and opened with `open(_:)` by both sides. Every other channel is
/// allocated by `openNew()`: ids count up from 3 (client, odd) or 4 (daemon, even) and are never reused, so a late frame for a
/// closed channel can never reach a newer one.
///
/// Control frames (kind `.control`, channel 0) start with a type byte, then the channel id (UInt32 BE):
/// - 1 grant: + amount (UInt32 BE), 9 bytes. Credit for the channel's sender.
/// - 2 close: 5 bytes. Ends the channel at the peer: its readers see EOF and its pending sends fail with `.closed`.
/// - 3 close-ack: type, channel, flag byte, 6 bytes. The peer's answer to every close it receives (also for an id it knows
///   nothing about). An ack is never itself acked. Flag 1 means the peer still holds the channel open and will send its own
///   close; flag 0 means it holds nothing. On flag 0 the closer frees the channel's state at once; on flag 1 it keeps the
///   closed state until the peer's close arrives, so an id can never be reopened while the peer is half-open (its data would be
///   dropped and its later close would end the new channel).
/// Dynamic ids (3 and up, our parity) come only from `openNew()` and are never reopened. `open(_:)` takes reserved ids and
/// ids the peer allocated.
/// Any other type, or a wrong length, is a protocol violation.
///
/// Flow control is per channel: a sender may have at most the peer's receive window outstanding, and the receiver grants bytes
/// back as the consumer takes them off the channel's streams, in one grant per half window consumed. The scheduler sends one
/// frame per ready channel per turn, so a bulk transfer cannot starve a small message on another channel.
public actor Mux {
    public static let initialCredit = 256 * 1024
    /// Channel ids a peer may send on before we `open` them. More than this is a protocol violation.
    public static let maxUnopenedChannels = 64
    /// Queued control frames (grants, closes, acks) not yet written. More than this is a protocol violation: a peer cannot make
    /// us buffer without limit by flooding closes while the wire is stalled.
    public static let maxPendingControl = 4096

    private enum ControlType: UInt8 { case grant = 1, close = 2, closeAck = 3 }

    private struct Outgoing {
        var kind: FrameKind
        var data: Data
        var offset = 0
        var done: CheckedContinuation<Void, Error>
    }

    private struct Waiter {
        var id: UInt64
        var continuation: CheckedContinuation<Data?, Never>
    }

    private struct ChannelState {
        /// Bytes we may still send: starts at the peer's receive window for this channel.
        var credit: Int
        /// Bytes consumed here but not yet granted back (granted once it reaches half the window).
        var ungranted = 0
        var out: [Outgoing] = []
        var jsonInbox: [Data] = []
        var binaryInbox: [Data] = []
        /// Bytes in the two inboxes, not yet consumed.
        var inboxBytes = 0
        var jsonWaiter: Waiter?
        var binaryWaiter: Waiter?
        var closed = false
        /// This side called `close()` (state is freed when the peer's ack arrives) / the peer sent a close.
        var localClosed = false
        var remoteClosed = false
        /// Our close was acked with "the peer still holds it": freed when the peer's close arrives.
        var awaitingPeerClose = false
    }

    private let sendFrame: @Sendable (Data) async throws -> Void
    private let localWindow: Handshake.Windows
    private let peerWindow: Handshake.Windows
    /// What the peer receives per channel kind (its handshake window): the most this side may send before the peer consumes.
    public nonisolated var peerWindows: Handshake.Windows { peerWindow }
    private var channels: [UInt32: ChannelState] = [:]
    private var handles: [UInt32: MuxChannel] = [:]
    /// Channels with queued output, in turn order.
    private var order: [UInt32] = []
    private var pendingControl: [Frame] = []
    private var nextLocalID: UInt32
    private var draining = false
    private var unopenedCount = 0
    private var closed = false
    private let onClose: (@Sendable (MuxCloseReason) -> Void)?
    private var nextWaiterID: UInt64 = 0
    private var closeWatchers: [UInt32: [CheckedContinuation<Void, Never>]] = [:]
    // Set once in `init`, cancelled in `finish`.
    private nonisolated(unsafe) var readTask: Task<Void, Never>?

    /// `localWindow` is what this side receives per channel (it bounds our buffering), `peerWindow` what the peer receives
    /// (our initial credit); take both from the handshake (no defaults: a mismatch with what was advertised breaks flow control).
    /// `onClose` runs once when the mux ends for any reason, with the reason, so the owner of the underlying descriptor can
    /// release it even when the read loop stopped without seeing EOF.
    public init(send: @escaping @Sendable (Data) async throws -> Void, incoming: AsyncStream<Data>,
                role: Handshake.Role = .client, localWindow: Handshake.Windows,
                peerWindow: Handshake.Windows, onClose: (@Sendable (MuxCloseReason) -> Void)? = nil) {
        sendFrame = send
        self.localWindow = localWindow
        self.peerWindow = peerWindow
        self.onClose = onClose
        nextLocalID = role == .client ? 3 : 4
        readTask = Task { [weak self] in
            var decoder = FrameDecoder()
            var reason = MuxCloseReason.clean
            for await chunk in incoming {
                guard let frames = try? decoder.append(chunk) else { reason = .decodeError; break }
                for frame in frames { await self?.receive(frame) }
            }
            await self?.finish(reason, error: reason == .clean ? MuxError.closed : MuxError.protocolViolation)
        }
    }

    /// Opens a channel by id: for the reserved channels (1, 2), or to claim an id the peer allocated. Our own dynamic ids come
    /// only from `openNew()`.
    public func open(_ channel: UInt32) -> MuxChannel {
        precondition(channel != 0, "channel 0 is reserved for control frames")
        precondition(channel < 3 || channel % 2 != nextLocalID % 2, "dynamic channel ids of our own parity come from openNew()")
        return makeChannel(channel)
    }

    private func makeChannel(_ channel: UInt32) -> MuxChannel {
        if let existing = handles[channel] { return existing }
        let handle = MuxChannel(mux: self, id: channel)
        // An ended mux keeps nothing: a stored handle would hold the mux alive through its streams.
        if closed { return handle }
        handles[channel] = handle
        if channels[channel] == nil {
            channels[channel] = ChannelState(credit: peerWindow.size(for: channel))
        } else {
            unopenedCount -= 1
        }
        return handle
    }

    /// Opens a channel on a fresh id of ours (odd for the client, even for the daemon, from 3 up). Ids are never reused.
    public func openNew() -> MuxChannel {
        let id = nextLocalID
        precondition(id <= UInt32.max - 2, "channel ids exhausted")
        nextLocalID += 2
        return makeChannel(id)
    }

    /// Returns once the channel is closed (here, by the peer, or by the mux ending); at once if it is already, or unknown.
    func waitClosed(_ channel: UInt32) async {
        guard channels[channel]?.closed == false else { return }
        await withCheckedContinuation { closeWatchers[channel, default: []].append($0) }
    }

    /// Bytes received on `channel` and not yet consumed. For tests.
    func inboxBytes(_ channel: UInt32) -> Int { channels[channel]?.inboxBytes ?? 0 }

    /// Channels with state here (open, or closed and waiting for the peer's ack). For tests.
    var channelCount: Int { channels.count }

    public func close() { finish(.clean, error: MuxError.closed) }

    /// Ends the mux once: fails every channel with `error`, drops all state (so channel handles are released), tells the owner.
    private func finish(_ reason: MuxCloseReason, error: any Error) {
        guard !closed else { return }
        closed = true
        readTask?.cancel()
        readTask = nil
        for id in Array(channels.keys) { closeChannel(id, error: error) }
        channels = [:]
        handles = [:]
        order = []
        pendingControl = []
        onClose?(reason)
    }

    // MARK: - Channel side

    func enqueue(_ channel: UInt32, kind: FrameKind, data: Data) async throws {
        guard !closed, channels[channel]?.closed == false else { throw MuxError.closed }
        guard !data.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            channels[channel]?.out.append(Outgoing(kind: kind, data: data, done: continuation))
            if !order.contains(channel) { order.append(channel) }
            kick()
        }
    }

    func next(_ channel: UInt32, kind: FrameKind) async -> Data? {
        if let data = take(channel, kind: kind) { return data }
        guard channels[channel]?.closed == false else { return nil }
        nextWaiterID += 1
        let id = nextWaiterID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                if Task.isCancelled { continuation.resume(returning: nil); return }
                let waiter = Waiter(id: id, continuation: continuation)
                if kind == .json { channels[channel]?.jsonWaiter = waiter } else { channels[channel]?.binaryWaiter = waiter }
            }
        } onCancel: {
            Task { await self.cancelWaiter(channel, kind: kind, id: id) }
        }
    }

    func closeChannel(_ id: UInt32, error: any Error = MuxError.closed) {
        guard var state = channels[id], !state.closed else { return }
        state.closed = true
        let watchers = closeWatchers.removeValue(forKey: id) ?? []
        for watcher in watchers { watcher.resume() }
        let out = state.out
        state.out = []
        state.jsonInbox = []
        state.binaryInbox = []
        state.inboxBytes = 0
        state.ungranted = 0
        let waiters = [state.jsonWaiter, state.binaryWaiter]
        state.jsonWaiter = nil
        state.binaryWaiter = nil
        channels[id] = state
        order.removeAll { $0 == id }
        for item in out { item.done.resume(throwing: error) }
        for waiter in waiters { waiter?.continuation.resume(returning: nil) }
    }

    private func cancelWaiter(_ channel: UInt32, kind: FrameKind, id: UInt64) {
        if kind == .json, channels[channel]?.jsonWaiter?.id == id {
            channels[channel]?.jsonWaiter?.continuation.resume(returning: nil)
            channels[channel]?.jsonWaiter = nil
        } else if kind == .binary, channels[channel]?.binaryWaiter?.id == id {
            channels[channel]?.binaryWaiter?.continuation.resume(returning: nil)
            channels[channel]?.binaryWaiter = nil
        }
    }

    /// Takes a queued payload off the channel and grants its bytes back to the sender.
    private func take(_ channel: UInt32, kind: FrameKind) -> Data? {
        guard channels[channel] != nil else { return nil }
        let data: Data
        if kind == .json {
            guard channels[channel]?.jsonInbox.isEmpty == false, let first = channels[channel]?.jsonInbox.removeFirst() else { return nil }
            data = first
        } else {
            guard channels[channel]?.binaryInbox.isEmpty == false, let first = channels[channel]?.binaryInbox.removeFirst() else { return nil }
            data = first
        }
        channels[channel]?.inboxBytes -= data.count
        channels[channel]?.ungranted += data.count
        // One grant per half window consumed, not one per frame.
        if let bytes = channels[channel]?.ungranted, bytes * 2 >= localWindow.size(for: channel) {
            channels[channel]?.ungranted = 0
            queueControl(.grant, channel: channel, amount: UInt32(bytes))
        }
        return data
    }

    /// Queues a control frame (they go out before data). A peer that makes us queue more than `maxPendingControl` while the
    /// wire is stalled is in violation.
    private func queueControl(_ type: ControlType, channel: UInt32, amount: UInt32? = nil, flag: Bool? = nil) {
        guard !closed else { return }
        guard pendingControl.count < Self.maxPendingControl else { finish(.protocolViolation, error: MuxError.protocolViolation); return }
        var payload = Data(capacity: 9)
        payload.append(type.rawValue)
        Frame.appendBE(channel, to: &payload)
        if let amount { Frame.appendBE(amount, to: &payload) }
        if let flag { payload.append(flag ? 1 : 0) }
        pendingControl.append(Frame(channel: 0, kind: .control, payload: payload))
        kick()
    }

    /// Closes a channel from this side and tells the peer. The state stays (so late frames are still discarded, not mistaken
    /// for a new channel) until the peer's ack arrives. Only the handle that opened the channel can close it.
    func closeLocally(_ id: UInt32, handle: MuxChannel) {
        guard !closed, handles[id] === handle, let state = channels[id], !state.localClosed else { return }
        channels[id]?.localClosed = true
        closeChannel(id)
        // No credit grants after this frame (see `receive`): the peer fails its pending sends on the close.
        queueControl(.close, channel: id)
    }

    /// The peer closed a channel: ack it (always, even for an id we know nothing about), then end it here. An id that only got
    /// data (never opened here) is dropped and its unopened slot released. A channel we opened stays until our own `close()`.
    private func remoteClose(_ id: UInt32) {
        // Flag: do we still hold the channel open (so our own close is yet to come)?
        let holding = handles[id] != nil && channels[id]?.localClosed == false
        queueControl(.closeAck, channel: id, flag: holding)
        guard !closed, channels[id] != nil else { return }
        if handles[id] == nil {
            channels.removeValue(forKey: id)
            unopenedCount -= 1
            return
        }
        channels[id]?.remoteClosed = true
        closeChannel(id)
        if channels[id]?.awaitingPeerClose == true { forget(id) }
    }

    /// The peer acknowledged our close: nothing more can arrive for the channel, so forget it. (An ack is never acked.)
    private func closeAcknowledged(_ id: UInt32, peerHolds: Bool) {
        guard channels[id]?.localClosed == true else { return }
        if peerHolds && channels[id]?.remoteClosed == false {
            channels[id]?.awaitingPeerClose = true
            return
        }
        forget(id)
    }

    private func forget(_ id: UInt32) {
        channels.removeValue(forKey: id)
        handles.removeValue(forKey: id)
        order.removeAll { $0 == id }
    }

    // MARK: - Wire side

    private func receive(_ frame: Frame) {
        guard !closed else { return }
        switch frame.kind {
        case .control:
            receiveControl(frame)
        case .json, .binary:
            guard frame.channel != 0, !frame.payload.isEmpty else { return }
            if channels[frame.channel] == nil {
                guard unopenedCount < Self.maxUnopenedChannels else { violation(); return }
                unopenedCount += 1
                channels[frame.channel] = ChannelState(credit: peerWindow.size(for: frame.channel))
            }
            // Discarded without a grant: the peer fails its pending sends on our close, and a grant sent now could reach it after
            // it reclaimed and reopened the id, inflating the new channel's credit.
            guard channels[frame.channel]?.closed == false, let inboxBytes = channels[frame.channel]?.inboxBytes else { return }
            // A peer may only have one receive window of bytes unconsumed on a channel (grants follow consumption).
            guard inboxBytes + frame.payload.count <= localWindow.size(for: frame.channel) else {
                violation()
                return
            }
            channels[frame.channel]?.inboxBytes += frame.payload.count
            if frame.kind == .json {
                if let waiter = channels[frame.channel]?.jsonWaiter {
                    channels[frame.channel]?.jsonWaiter = nil
                    channels[frame.channel]?.jsonInbox.append(frame.payload)
                    waiter.continuation.resume(returning: take(frame.channel, kind: .json))
                } else {
                    channels[frame.channel]?.jsonInbox.append(frame.payload)
                }
            } else {
                if let waiter = channels[frame.channel]?.binaryWaiter {
                    channels[frame.channel]?.binaryWaiter = nil
                    channels[frame.channel]?.binaryInbox.append(frame.payload)
                    waiter.continuation.resume(returning: take(frame.channel, kind: .binary))
                } else {
                    channels[frame.channel]?.binaryInbox.append(frame.payload)
                }
            }
        }
    }

    private func violation() { finish(.protocolViolation, error: MuxError.protocolViolation) }

    private func receiveControl(_ frame: Frame) {
        let payload = frame.payload
        guard frame.channel == 0, let raw = payload.first, let type = ControlType(rawValue: raw) else { violation(); return }
        switch type {
        case .grant:
            guard payload.count == 9 else { violation(); return }
            let target = Self.readBE(payload, at: 1)
            let amount = Int(Self.readBE(payload, at: 5))
            // A grant for a channel already forgotten here is stale, not an error. Credit never exceeds the peer's window.
            guard let credit = channels[target]?.credit else { return }
            channels[target]?.credit = min(credit + amount, peerWindow.size(for: target))
            kick()
        case .close, .closeAck:
            guard payload.count == (type == .close ? 5 : 6) else { violation(); return }
            let target = Self.readBE(payload, at: 1)
            guard target != 0 else { violation(); return }
            if type == .close { remoteClose(target) } else { closeAcknowledged(target, peerHolds: payload[payload.startIndex + 5] != 0) }
        }
    }

    private static func readBE(_ data: Data, at i: Int) -> UInt32 {
        let b = data.startIndex + i
        return UInt32(data[b]) << 24 | UInt32(data[b + 1]) << 16 | UInt32(data[b + 2]) << 8 | UInt32(data[b + 3])
    }

    private func kick() {
        guard !draining, !closed else { return }
        draining = true
        Task { await self.drain() }
    }

    private func drain() async {
        while !closed, let (frame, completion) = nextFrame() {
            do { try await sendFrame(frame.encoded()) } catch {
                completion?.resume(throwing: error)
                draining = false
                finish(.sendFailure, error: error)
                return
            }
            completion?.resume()
        }
        draining = false
    }

    /// Control frames first; then the next channel in turn that has output and credit, one frame (at most `maxPayload`
    /// bytes and at most the channel's credit; a binary message of at most half the window is never cut by the credit).
    private func nextFrame() -> (Frame, CheckedContinuation<Void, Error>?)? {
        if !pendingControl.isEmpty { return (pendingControl.removeFirst(), nil) }
        for (index, id) in order.enumerated() {
            guard var state = channels[id], state.credit > 0, !state.out.isEmpty else { continue }
            let item = state.out[0]
            // A binary message of at most half the peer's window (and one frame) goes out in one frame, so the reader sees it as
            // one delivery (stream items are decoded one delivery at a time): it waits for the credit instead of being cut by
            // it. (Stream channels only: the blob channel is bulk data and fills its window exactly.) Half the window is what is always granted back once the reader has consumed everything (grants come per half
            // window), so the wait ends. A longer one (bulk data) is cut as before.
            let remaining = item.data.count - item.offset
            if item.kind == .binary, id != Handshake.controlChannel, id != Handshake.blobChannel, item.offset == 0, remaining <= min(Frame.maxPayload, peerWindow.size(for: id) / 2),
               state.credit < remaining {
                continue
            }
            let count = min(item.data.count - item.offset, state.credit, Frame.maxPayload)
            let start = item.data.startIndex + item.offset
            let payload = Data(item.data[start..<(start + count)])
            state.credit -= count
            var completion: CheckedContinuation<Void, Error>?
            if item.offset + count == item.data.count {
                completion = item.done
                state.out.removeFirst()
            } else {
                state.out[0].offset += count
            }
            channels[id] = state
            order.remove(at: index)
            if !state.out.isEmpty { order.append(id) }
            return (Frame(channel: id, kind: item.kind, payload: payload), completion)
        }
        return nil
    }
}

/// One logical channel of a `Mux`. `send` carries JSON-RPC bytes (the `RPCByteChannel` side); `sendBinary` carries bulk data.
///
/// Each of the two inbound streams (`incoming`, `binary`) has a single consumer: it can be read from once, and asking for it a
/// second time is a precondition failure (two readers would each see only part of the data).
public final class MuxChannel: RPCByteChannel, Sendable {
    private let mux: Mux
    public let id: UInt32
    private let claims = Claims()

    private final class Claims: @unchecked Sendable {
        private let lock = NSLock()
        private var json = false
        private var binary = false
        func claim(_ kind: FrameKind) -> Bool {
            lock.withLock {
                if kind == .json { defer { json = true }; return !json }
                defer { binary = true }
                return !binary
            }
        }
    }

    init(mux: Mux, id: UInt32) {
        self.mux = mux
        self.id = id
    }

    /// The JSON-RPC bytes. Single consumer.
    public var incoming: AsyncStream<Data> {
        let first = claims.claim(.json)
        precondition(first, "a mux channel's incoming stream has a single consumer")
        let mux = mux, id = id
        return AsyncStream(unfolding: { await mux.next(id, kind: .json) })
    }

    /// The bulk data. Single consumer.
    public var binary: AsyncStream<Data> {
        let first = claims.claim(.binary)
        precondition(first, "a mux channel's binary stream has a single consumer")
        let mux = mux, id = id
        return AsyncStream(unfolding: { await mux.next(id, kind: .binary) })
    }

    /// Returns once every byte has been handed to the wire (so a slow peer slows the caller).
    public func send(_ data: Data) async throws {
        try await mux.enqueue(id, kind: .json, data: data)
    }

    /// Chunked to `Frame.maxPayload`.
    public func sendBinary(_ data: Data) async throws {
        try await mux.enqueue(id, kind: .binary, data: data)
    }

    /// Returns once the channel has ended (by either side, or with the mux).
    public func waitClosed() async { await mux.waitClosed(id) }

    /// Ends the channel here and at the peer: its readers see EOF there too, and its pending sends fail with `.closed`.
    public func close() async {
        await mux.closeLocally(id, handle: self)
    }
}
