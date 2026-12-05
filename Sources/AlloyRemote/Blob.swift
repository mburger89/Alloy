import Foundation

/// Large byte payloads (file contents, listings, process output) on mux channel `HostRPC.blobChannel` (2), so a multi-MB
/// answer never holds up small JSON-RPC calls on channel 1. A call carries a `HostRPC.BlobRef`; the peer `claim`s it.
///
/// Wire format, in `sendBinary` chunks (a byte stream: frames may split anywhere): a blob is a run of pieces
/// `[u64 id BE][u32 length BE][bytes]` ending in a piece of length 0. Pieces of different blobs interleave, so concurrent
/// sends share the channel fairly, and an empty blob is just the terminating piece. A piece is at most `Frame.maxPayload`.
///
/// Bounds (`cap` defaults to 64 MiB).
/// - Sender: `send` never waits on the peer's claims (a claim can depend on the very reply the send is part of). It bounds
///   this side's own in-progress outgoing blob bytes to `cap`: a send waits (cancellably) only for its own earlier sends to
///   finish reaching the mux. A single blob over `cap` throws `blobTooLarge`, so run/git output or a listing over 64 MiB
///   fails remotely. A send cancelled mid-blob finishes that blob (never leaves half of one on the wire), then throws.
/// - Receiver: the receive loop pauses reading channel 2 only while ready (complete, unclaimed) bytes are at or above `cap`;
///   the mux window then stalls the sender. A pause always heals: a claim, a discard or the TTL frees ready bytes, and the
///   end of the connection wakes it. Partial (in-progress) bytes never pause the loop (their blobs must be able to finish) but
///   above `cap` they are a protocol violation, since an honest sender never has more in progress. Hence ready < `cap` before
///   each read, partial <= `cap`, and a read adds at most the blobs it completes: ready + partial < 2 * `cap` + one frame.
/// - A blob nobody claims within `ttl` is dropped. Expiry is lazy (checked on each ingest and claim, against the oldest
///   entry only) plus one timer, armed only while an unclaimed blob exists; nothing runs when idle.
///
/// Claiming (for D1/C2): each RPC caller claims the blobs of its own response right after the response arrives, and calls
/// `discard` for any it will not claim. A claim that must wait fails with `blobMissing` at its own timeout (30 s default).

public actor BlobStore {
    static let headerSize = 12
    static let chunkSize = 128 * 1024
    /// Blobs received but not claimed (open or complete). Empty blobs cost no bytes, so they are counted too.
    static let maxEntries = 65_536
    /// Ids whose claim timed out or was cancelled: a late arrival is dropped. Older ones fall under the TTL instead.
    static let maxAbandoned = 4096
    public static let defaultTTL = Duration.seconds(60)

    private struct Waiter {
        var token: UInt64
        var continuation: CheckedContinuation<Data?, Never>
    }

    private let cap: Int
    private let ttl: Duration
    private let onViolation: (@Sendable () -> Void)?
    private var nextID: UInt64 = 1

    private var headerBytes = Data()
    private var bodyID: UInt64?
    private var bodyRemaining = 0
    private var partial: [UInt64: Data] = [:]
    private var ready: [UInt64: (data: Data, at: ContinuousClock.Instant)] = [:]
    private var readyBytes = 0
    private var partialBytes = 0
    private var readyOrder: [(id: UInt64, at: ContinuousClock.Instant)] = []
    private var readyHead = 0
    private var peakReady = 0
    private var peakPartial = 0
    private var sending = 0
    private var sendWaiters: [(token: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
    private var channelWatcher: Task<Void, Never>?
    private var waiters: [UInt64: Waiter] = [:]
    private var roomWaiters: [CheckedContinuation<Void, Never>] = []
    private var abandoned: Set<UInt64> = []
    private var abandonedOrder: [UInt64] = []
    private var nextToken: UInt64 = 0
    private var receiveTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var failure: (any Error)?

    /// `cap` bounds one blob and the unclaimed bytes held. `ttl` is how long an unclaimed blob is kept.
    /// `onViolation` runs once if the peer breaks the protocol.
    public init(cap: Int = 64 << 20, ttl: Duration = BlobStore.defaultTTL, onViolation: (@Sendable () -> Void)? = nil) {
        self.cap = cap
        self.ttl = ttl
        self.onViolation = onViolation
    }

    /// Sends `data` in chunks and returns the reference to put in the call. Returns once every chunk is on the wire. Waits
    /// (cancellably, throwing `CancellationError`) while this side's other in-progress sends plus `data` would pass `cap`.
    public func send(_ data: Data, over channel: MuxChannel) async throws -> HostRPC.BlobRef {
        guard data.count <= cap else { throw HostRPCError.blobTooLarge }
        while sending + data.count > cap {
            if let failure { throw failure }
            try Task.checkCancellation()
            nextToken += 1
            let token = nextToken
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                    sendWaiters.append((token, continuation))
                }
            } onCancel: {
                Task { await self.cancelSendWaiter(token) }
            }
        }
        if let failure { throw failure }
        sending += data.count
        defer {
            sending -= data.count
            let waiting = sendWaiters
            sendWaiters = []
            for waiter in waiting { waiter.continuation.resume() }
        }
        let id = nextID
        nextID += 1
        var offset = 0
        while offset < data.count {
            let count = min(Self.chunkSize, data.count - offset)
            var piece = Data(capacity: Self.headerSize + count)
            Self.appendBE(id, to: &piece)
            Self.appendBE(UInt32(count), to: &piece)
            let start = data.startIndex + offset
            piece.append(data[start..<(start + count)])
            try await channel.sendBinary(piece)
            offset += count
        }
        // The terminating piece (also the whole of an empty blob).
        var end = Data(capacity: Self.headerSize)
        Self.appendBE(id, to: &end)
        Self.appendBE(UInt32(0), to: &end)
        try await channel.sendBinary(end)
        // Cancelled meanwhile: the blob is complete on the wire, so nothing is orphaned half-sent.
        try Task.checkCancellation()
        return HostRPC.BlobRef(id: id, size: data.count)
    }

    private func cancelSendWaiter(_ token: UInt64) {
        guard let index = sendWaiters.firstIndex(where: { $0.token == token }) else { return }
        sendWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    /// Runs the reassembly loop over `channel` until the peer ends it, then closes the channel (so its id can be reused).
    /// Call once per connection, before any `claim`.
    public func receive(from channel: MuxChannel) {
        precondition(receiveTask == nil, "BlobStore.receive(from:) runs once")
        // A connection that ends while the loop is paused must wake it (nothing reads the stream meanwhile).
        channelWatcher = Task { [weak self] in
            await channel.waitClosed()
            await self?.fail(MuxError.closed, purge: false)
        }
        receiveTask = Task { [weak self] in
            for await chunk in channel.binary {
                guard await self?.ingest(chunk) == true else { break }
                await self?.waitForRoom()
            }
            await channel.close()
            await self?.fail(MuxError.closed, purge: false)
        }
    }

    /// The bytes of `ref`, once they have arrived. Throws `HostRPCError.blobMissing` after `timeout` seconds, when the size
    /// differs from `ref.size`, when it was discarded, or when the connection ended without it. A blob can be claimed once;
    /// a second concurrent claim of the same id throws at once.
    public func claim(_ ref: HostRPC.BlobRef, timeout: Double = 30) async throws -> Data {
        expireStale()
        if let entry = ready.removeValue(forKey: ref.id) { return try handedOver(entry.data, expected: ref.size) }
        if let failure { throw failure }
        guard waiters[ref.id] == nil else { throw HostRPCError.blobMissing }
        nextToken += 1
        let token = nextToken
        let id = ref.id
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            await self?.expire(id, token: token)
        }
        let data: Data? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                if Task.isCancelled { abandon(id); continuation.resume(returning: nil); return }
                waiters[id] = Waiter(token: token, continuation: continuation)
            }
        } onCancel: {
            Task { await self.expire(id, token: token) }
        }
        timer.cancel()
        guard let data else {
            if let failure { throw failure }
            throw HostRPCError.blobMissing
        }
        guard data.count == ref.size else { throw HostRPCError.blobMissing }
        return data
    }

    /// Drops a blob nobody will claim (a failed call), now or when it arrives. A claim already waiting for it throws.
    public func discard(_ ref: HostRPC.BlobRef) {
        if let entry = ready.removeValue(forKey: ref.id) {
            readyBytes -= entry.data.count
            roomFreed()
        } else {
            abandon(ref.id)
            if let waiter = waiters.removeValue(forKey: ref.id) { waiter.continuation.resume(returning: nil) }
        }
    }

    /// Unclaimed bytes held, for tests.
    var receivedOutstanding: Int { readyBytes + partialBytes }
    var readyOutstanding: Int { readyBytes }
    var peaks: (ready: Int, partial: Int) { (peakReady, peakPartial) }
    /// Claims waiting for their blob, for tests.
    var waitingClaims: Int { waiters.count }
    /// Sends waiting at the in-progress cap, for tests.
    var waitingSenders: Int { sendWaiters.count }
    /// Bytes of in-progress outgoing blobs, for tests.
    var sendingBytes: Int { sending }

    // MARK: - Receiving

    /// Parses a piece of the byte stream. False: protocol violation (the store has failed).
    private func ingest(_ chunk: Data) -> Bool {
        guard failure == nil else { return false }
        expireStale()
        var i = chunk.startIndex
        while i < chunk.endIndex {
            if let id = bodyID {
                let n = min(bodyRemaining, chunk.endIndex - i)
                guard accept(id, chunk[i..<(i + n)]) else { return false }
                i += n
                bodyRemaining -= n
                if bodyRemaining == 0 { bodyID = nil }
            } else {
                let n = min(Self.headerSize - headerBytes.count, chunk.endIndex - i)
                headerBytes.append(chunk[i..<(i + n)])
                i += n
                guard headerBytes.count == Self.headerSize else { continue }
                let id = Self.readBE64(headerBytes, at: 0)
                let length = Int(Self.readBE32(headerBytes, at: 8))
                headerBytes = Data()
                guard length <= Frame.maxPayload else { violation(); return false }
                if length == 0 {
                    guard complete(id) else { return false }
                } else {
                    bodyID = id
                    bodyRemaining = length
                }
            }
        }
        return true
    }

    private func accept(_ id: UInt64, _ bytes: Data) -> Bool {
        if partial[id] == nil {
            guard ready[id] == nil, partial.count + ready.count < Self.maxEntries else { violation(); return false }
            partial[id] = Data()
        }
        guard partialBytes + bytes.count <= cap else { violation(); return false }
        partial[id]?.append(bytes)
        partialBytes += bytes.count
        peakPartial = max(peakPartial, partialBytes)
        return true
    }

    private func complete(_ id: UInt64) -> Bool {
        let data = partial.removeValue(forKey: id) ?? Data()
        partialBytes -= data.count
        guard ready[id] == nil, partial.count + ready.count < Self.maxEntries else { violation(); return false }
        if abandoned.remove(id) != nil {
            abandonedOrder.removeAll { $0 == id }
        } else if let waiter = waiters.removeValue(forKey: id) {
            waiter.continuation.resume(returning: data)
        } else {
            let now = ContinuousClock.now
            ready[id] = (data, now)
            readyOrder.append((id, now))
            readyBytes += data.count
            peakReady = max(peakReady, readyBytes)
            scheduleExpiry()
        }
        return true
    }

    private func handedOver(_ data: Data, expected: Int) throws -> Data {
        readyBytes -= data.count
        roomFreed()
        guard data.count == expected else { throw HostRPCError.blobMissing }
        return data
    }

    private func expire(_ id: UInt64, token: UInt64) {
        guard let waiter = waiters[id], waiter.token == token else { return }
        waiters.removeValue(forKey: id)
        abandon(id)
        waiter.continuation.resume(returning: nil)
    }

    private func abandon(_ id: UInt64) {
        guard abandoned.insert(id).inserted else { return }
        abandonedOrder.append(id)
        if abandonedOrder.count > Self.maxAbandoned { abandoned.remove(abandonedOrder.removeFirst()) }
    }

    // MARK: - TTL

    /// The arrival time of the oldest unclaimed blob, dropping queue entries already claimed or discarded.
    private func oldestReady() -> ContinuousClock.Instant? {
        while readyHead < readyOrder.count {
            let entry = readyOrder[readyHead]
            if let current = ready[entry.id], current.at == entry.at { return entry.at }
            readyHead += 1
        }
        readyOrder.removeAll(keepingCapacity: true)
        readyHead = 0
        return nil
    }

    /// Drops unclaimed blobs older than `ttl`: looks at the oldest entry only, then stops.
    private func expireStale() {
        let now = ContinuousClock.now
        var freed = false
        while let oldest = oldestReady(), oldest + ttl <= now {
            let id = readyOrder[readyHead].id
            if let entry = ready.removeValue(forKey: id) { readyBytes -= entry.data.count }
            readyHead += 1
            freed = true
        }
        if readyHead > 1024, readyHead * 2 > readyOrder.count {
            readyOrder.removeFirst(readyHead)
            readyHead = 0
        }
        if freed { roomFreed() }
    }

    /// One timer for the oldest unclaimed blob; none while there is none.
    private func scheduleExpiry() {
        guard expiryTask == nil, failure == nil, let oldest = oldestReady() else { return }
        let deadline = oldest + ttl
        expiryTask = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            await self?.expiryFired()
        }
    }

    private func expiryFired() {
        expiryTask = nil
        expireStale()
        scheduleExpiry()
    }

    // MARK: - Backpressure

    /// Suspends the receive loop while ready (complete, unclaimed) bytes are at the cap. Bytes of blobs in progress never
    /// pause it, so a stalled peer cannot switch the pause off or on.
    private func waitForRoom() async {
        while readyBytes >= cap, failure == nil {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in roomWaiters.append(continuation) }
        }
    }

    private func roomFreed() {
        guard readyBytes < cap else { return }
        let waiting = roomWaiters
        roomWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    // MARK: - Failure

    private func violation() {
        guard failure == nil else { return }
        fail(MuxError.protocolViolation, purge: true)
        onViolation?()
    }

    /// Ends the store: pending claims fail with `error`. With `purge`, received blobs are dropped too (after a clean end they
    /// stay claimable until their TTL).
    private func fail(_ error: any Error, purge: Bool) {
        if failure == nil { failure = error }
        if purge {
            partial = [:]
            ready = [:]
            readyOrder = []
            readyHead = 0
            readyBytes = 0
            partialBytes = 0
            expiryTask?.cancel()
            expiryTask = nil
        }
        let claimants = waiters
        waiters = [:]
        for waiter in claimants.values { waiter.continuation.resume(returning: nil) }
        let waiting = roomWaiters
        roomWaiters = []
        for waiter in waiting { waiter.resume() }
        let senders = sendWaiters
        sendWaiters = []
        for waiter in senders { waiter.continuation.resume(throwing: failure ?? error) }
    }

    private static func appendBE(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 56, through: 0, by: -8) { data.append(UInt8(truncatingIfNeeded: value >> UInt64(shift))) }
    }

    private static func appendBE(_ value: UInt32, to data: inout Data) { Frame.appendBE(value, to: &data) }

    private static func readBE64(_ data: Data, at i: Int) -> UInt64 {
        var value: UInt64 = 0
        for k in 0..<8 { value = value << 8 | UInt64(data[data.startIndex + i + k]) }
        return value
    }

    private static func readBE32(_ data: Data, at i: Int) -> UInt32 {
        var value: UInt32 = 0
        for k in 0..<4 { value = value << 8 | UInt32(data[data.startIndex + i + k]) }
        return value
    }
}
