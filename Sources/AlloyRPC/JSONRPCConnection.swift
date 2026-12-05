import AlloyCore
import Foundation

public protocol RPCByteChannel: Sendable {
    func send(_ data: Data) async throws
    var incoming: AsyncStream<Data> { get }
    func close() async
}

public struct JSONRPCError: Error, Equatable, Sendable {
    public var code: Int
    public var message: String
    public var data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public static let requestCancelled = -32800
    public static let methodNotFoundCode = -32601
    /// Local: the request got no response in time.
    public static let timedOut = JSONRPCError(code: -32001, message: "Request timed out")
    /// Local: the connection closed before a response arrived.
    public static let connectionClosed = JSONRPCError(code: -32099, message: "Connection closed")
    /// Local: the write queue is full and the connection's policy is `.fail`.
    public static let queueFull = JSONRPCError(code: -32098, message: "Write queue full")
}

/// What `notify` and `request` do when the write queue is at its limit.
public enum RPCOverflowPolicy: Sendable {
    /// Wait for room (the language-server default: the document sync coalesces what piles up behind the wait).
    case wait
    /// Throw `JSONRPCError.queueFull` at once.
    case fail
}

/// A request as it arrived, for `onRawRequest`: `body` is the whole JSON message, undecoded, so a handler can decode its
/// params with `Codable` and keep integers above 2^53 exact (`JSONValue` numbers are `Double`).
public struct RawRequest: Sendable {
    public var id: JSONValue
    public var method: String
    public var body: Data
    public init(id: JSONValue, method: String, body: Data) { self.id = id; self.method = method; self.body = body }
}

/// The answer to a `RawRequest`: the JSON text of the result (written as is, so exact), or an error. `onWritten` runs once the
/// reply has been handed to the channel (or when the connection ends first).
public struct RawResponse: Sendable {
    public var result: Result<Data, JSONRPCError>
    public var onWritten: (@Sendable () -> Void)?
    public init(result: Result<Data, JSONRPCError>, onWritten: (@Sendable () -> Void)? = nil) {
        self.result = result
        self.onWritten = onWritten
    }
}

public actor JSONRPCConnection {
    private struct Pending {
        var continuation: CheckedContinuation<JSONValue, Error>
        var timeoutTask: Task<Void, Never>
    }

    private let channel: any RPCByteChannel
    private let requestTimeout: Duration
    private var nextID = 1
    private var pending: [Int: Pending] = [:]
    private var notificationHandler: (@Sendable (String, JSONValue?) -> Void)?
    private var requestHandler: (@Sendable (String, JSONValue?) async -> Result<JSONValue, JSONRPCError>)?
    private var readTask: Task<Void, Never>?
    private var writeTask: Task<Void, Never>?
    private let outgoing: AsyncStream<Data>
    private let outgoingContinuation: AsyncStream<Data>.Continuation
    private var started = false
    private var closed = false

    /// Backpressure: bytes and messages handed to the writer but not yet written. While either is at its limit, `notify`
    /// and `request` wait (and so does the document sync's pump, which then coalesces what piles up behind it). A server
    /// that stops reading its stdin therefore cannot make this queue grow.
    private let maxQueuedBytes: Int
    private let maxQueuedMessages: Int
    private var queuedBytes = 0
    private var queuedMessages = 0
    private var roomWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private let overflow: RPCOverflowPolicy
    private var inboundGate: (@Sendable () async -> Void)?
    private var requestGate: (@Sendable () async -> Void)?
    private var rawRequestHandler: (@Sendable (RawRequest) async -> RawResponse)?
    private var pendingRaw: [Int: CheckedContinuation<Data, Error>] = [:]
    /// Replies counted in the order they are queued, so `RawResponse.onWritten` fires when its own reply has been handed to the
    /// channel (not before earlier messages are).
    private var enqueuedCount = 0
    private var writtenCount = 0
    private var writtenCallbacks: [(target: Int, action: @Sendable () -> Void)] = []

    public init(channel: any RPCByteChannel, requestTimeout: Duration = .seconds(10),
                maxQueuedBytes: Int = 1 << 20, maxQueuedMessages: Int = 256,
                overflow: RPCOverflowPolicy = .wait) {
        self.channel = channel
        self.requestTimeout = requestTimeout
        self.maxQueuedBytes = maxQueuedBytes
        self.maxQueuedMessages = maxQueuedMessages
        self.overflow = overflow
        (outgoing, outgoingContinuation) = AsyncStream.makeStream()
    }

    public func start() {
        guard !started, !closed else { return }
        started = true
        let channel = channel
        let outgoing = outgoing
        writeTask = Task { [weak self] in
            for await data in outgoing {
                do { try await channel.send(data) } catch {
                    await self?.shutdown(reason: "send failed: \(error)", drainWriter: false)
                    return
                }
                await self?.written(data.count)
            }
        }
        let incoming = channel.incoming
        readTask = Task { [weak self] in
            var decoder = RPCFrameDecoder()
            for await chunk in incoming {
                do {
                    for body in try decoder.append(chunk) {
                        if let gate = await self?.inboundGate { await gate() }
                        await self?.handle(body)
                    }
                } catch {
                    await self?.shutdown(reason: "framing error: \(error)", drainWriter: true)
                    return
                }
            }
            await self?.close()
        }
    }

    public func onNotification(_ handler: @escaping @Sendable (String, JSONValue?) -> Void) {
        notificationHandler = handler
    }

    /// Awaited before each incoming message is dispatched (the plugin host's rate limit).
    public func setInboundGate(_ gate: @escaping @Sendable () async -> Void) {
        inboundGate = gate
    }

    /// Serves requests from the raw message (see `RawRequest`). Takes the place of `onRequest`.
    public func onRawRequest(_ handler: @escaping @Sendable (RawRequest) async -> RawResponse) {
        rawRequestHandler = handler
    }

    /// Awaited by the read loop before each *request* (not notifications or replies) starts: a bound on requests in flight.
    /// While it waits, the channel is not read, so the sender is held back by its flow control.
    public func setRequestGate(_ gate: @escaping @Sendable () async -> Void) {
        requestGate = gate
    }

    public func onRequest(_ handler: @escaping @Sendable (String, JSONValue?) async -> Result<JSONValue, JSONRPCError>) {
        requestHandler = handler
    }

    public func request(_ method: String, _ params: JSONValue?, timeout: Duration? = nil) async throws -> JSONValue {
        if closed { throw JSONRPCError.connectionClosed }
        if Task.isCancelled { throw CancellationError() }
        // A request is as impatient as its own timeout: a server that has stopped reading cannot hold it up longer.
        try await waitForRoom(timeout: timeout ?? requestTimeout)
        if closed { throw JSONRPCError.connectionClosed }
        let id = nextID
        nextID += 1
        let limit = timeout ?? requestTimeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, Error>) in
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: limit)
                    guard !Task.isCancelled else { return }
                    await self?.timeOut(id: id)
                }
                pending[id] = Pending(continuation: continuation, timeoutTask: timeoutTask)
                enqueue(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": params ?? .null],
                        omitNullParams: params == nil)
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    /// Sends a request whose params are already JSON text (exact integers) and returns the whole reply message. A reply with an
    /// error throws it as `JSONRPCError`. Same waiting, timeout and cancellation rules as `request`. `onSent` runs once the request is queued
    /// for writing: an error thrown before it means the request never left.
    public func requestRaw(_ method: String, paramsBody: Data?, timeout: Duration? = nil, onSent: (@Sendable () -> Void)? = nil) async throws -> Data {
        if closed { throw JSONRPCError.connectionClosed }
        if Task.isCancelled { throw CancellationError() }
        let limit = timeout ?? requestTimeout
        try await waitForRoom(timeout: limit)
        if closed { throw JSONRPCError.connectionClosed }
        let id = nextID
        nextID += 1
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: limit)
                    guard !Task.isCancelled else { return }
                    await self?.timeOutRaw(id: id)
                }
                pendingRawTimers[id] = timeoutTask
                pendingRaw[id] = continuation
                var body = Data("{\"id\":\(id),\"jsonrpc\":\"2.0\",\"method\":".utf8)
                body.append((try? JSONEncoder().encode(method)) ?? Data("\"\"".utf8))
                if let paramsBody { body.append(Data(",\"params\":".utf8)); body.append(paramsBody) }
                body.append(UInt8(ascii: "}"))
                enqueue(frame: RPCFrame.encode(body))
                onSent?()
            }
        } onCancel: {
            Task { await self.cancelRaw(id: id) }
        }
    }

    private var pendingRawTimers: [Int: Task<Void, Never>] = [:]

    private func timeOutRaw(id: Int) {
        guard let continuation = pendingRaw.removeValue(forKey: id) else { return }
        pendingRawTimers.removeValue(forKey: id)
        enqueue(["jsonrpc": .string("2.0"), "method": .string("$/cancelRequest"), "params": .object(["id": .number(Double(id))])])
        continuation.resume(throwing: JSONRPCError.timedOut)
    }

    private func cancelRaw(id: Int) {
        guard let continuation = pendingRaw.removeValue(forKey: id) else { return }
        pendingRawTimers.removeValue(forKey: id)?.cancel()
        enqueue(["jsonrpc": .string("2.0"), "method": .string("$/cancelRequest"), "params": .object(["id": .number(Double(id))])])
        continuation.resume(throwing: CancellationError())
    }

    /// - Parameter urgent: skips the backpressure wait (for the `exit` of a server that may have stopped reading).
    public func notify(_ method: String, _ params: JSONValue?, urgent: Bool = false) async throws {
        if closed { throw JSONRPCError.connectionClosed }
        if !urgent { try await waitForRoom() }
        if closed { throw JSONRPCError.connectionClosed }
        enqueue(["jsonrpc": .string("2.0"), "method": .string(method), "params": params ?? .null], omitNullParams: params == nil)
    }

    /// Frames and writes an already-encoded notification body (encode once, fan out to many connections).
    public func notify(encodedBody: Data) async throws {
        if closed { throw JSONRPCError.connectionClosed }
        try await waitForRoom()
        if closed { throw JSONRPCError.connectionClosed }
        enqueue(frame: RPCFrame.encode(encodedBody))
    }

    /// Fails the pending request with `CancellationError` and tells the server to abandon it.
    public func cancel(id: Int) async {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.timeoutTask.cancel()
        enqueue(["jsonrpc": .string("2.0"), "method": .string("$/cancelRequest"), "params": .object(["id": .number(Double(id))])])
        entry.continuation.resume(throwing: CancellationError())
    }

    /// Why the connection closed on its own (framing error or send failure); nil after a normal close.
    public private(set) var closeReason: String?

    public func close() async {
        await shutdown(reason: nil, drainWriter: true)
    }

    private func shutdown(reason: String?, drainWriter: Bool) async {
        guard !closed else { return }
        closed = true
        closeReason = reason
        let all = pending
        pending = [:]
        for (_, entry) in all {
            entry.timeoutTask.cancel()
            entry.continuation.resume(throwing: JSONRPCError.connectionClosed)
        }
        let raws = pendingRaw
        pendingRaw = [:]
        for (id, continuation) in raws {
            pendingRawTimers.removeValue(forKey: id)?.cancel()
            continuation.resume(throwing: JSONRPCError.connectionClosed)
        }
        let callbacks = writtenCallbacks
        writtenCallbacks = []
        for callback in callbacks { callback.action() }
        outgoingContinuation.finish()
        let waiting = roomWaiters
        roomWaiters = []
        for waiter in waiting { waiter.continuation.resume(throwing: JSONRPCError.connectionClosed) }
        readTask?.cancel()
        // Let queued writes drain before the channel goes away.
        // The writer itself must not await its own task (a failed send shuts down from inside it).
        if drainWriter { await writeTask?.value }
        writeTask = nil
        await channel.close()
    }

    /// Test observability: what the writer has not written yet.
    var queuedByteCount: Int { queuedBytes }
    var queuedMessageCount: Int { queuedMessages }

    // MARK: - Internals

    private var hasRoom: Bool { queuedBytes < maxQueuedBytes && queuedMessages < maxQueuedMessages }

    /// Returns once the writer is below its limits; throws when the connection closes, the task is cancelled or `timeout`
    /// passes meanwhile.
    private func waitForRoom(timeout: Duration? = nil) async throws {
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        while !hasRoom {
            if closed { throw JSONRPCError.connectionClosed }
            if overflow == .fail { throw JSONRPCError.queueFull }
            if let deadline, ContinuousClock.now >= deadline { throw JSONRPCError.timedOut }
            let id = UUID()
            let timer = deadline.map { deadline in
                Task { [weak self] in
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    guard !Task.isCancelled else { return }
                    await self?.failRoomWaiter(id, JSONRPCError.timedOut)
                }
            }
            defer { timer?.cancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                    roomWaiters.append((id, continuation))
                }
            } onCancel: {
                Task { await self.failRoomWaiter(id, CancellationError()) }
            }
        }
    }

    private func failRoomWaiter(_ id: UUID, _ error: any Error) {
        guard let index = roomWaiters.firstIndex(where: { $0.id == id }) else { return }
        roomWaiters.remove(at: index).continuation.resume(throwing: error)
    }

    /// The writer finished one message.
    private func written(_ count: Int) {
        queuedBytes -= count
        queuedMessages -= 1
        writtenCount += 1
        while let first = writtenCallbacks.first, first.target <= writtenCount {
            writtenCallbacks.removeFirst()
            first.action()
        }
        guard hasRoom, !roomWaiters.isEmpty else { return }
        let waiting = roomWaiters
        roomWaiters = []
        for waiter in waiting { waiter.continuation.resume() }
    }

    private func timeOut(id: Int) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        enqueue(["jsonrpc": .string("2.0"), "method": .string("$/cancelRequest"), "params": .object(["id": .number(Double(id))])])
        entry.continuation.resume(throwing: JSONRPCError.timedOut)
    }

    private func enqueue(_ message: [String: JSONValue], omitNullParams: Bool = false) {
        var message = message
        if omitNullParams { message["params"] = nil }
        guard let body = Self.encode(.object(message)) else { return }
        enqueue(frame: RPCFrame.encode(body))
    }

    private func enqueue(frame: Data) {
        enqueuedCount += 1
        queuedBytes += frame.count
        queuedMessages += 1
        outgoingContinuation.yield(frame)
    }

    private static func encode(_ value: JSONValue) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return try? encoder.encode(value)
    }

    private func handle(_ body: Data) async {
        guard let message = JSONValue.parse(body), message.objectValue != nil else { return }
        let id = message["id"]
        if let method = message["method"]?.stringValue {
            let params = message["params"]
            if let id {
                if let gate = requestGate { await gate() }
                if let raw = rawRequestHandler {
                    let request = RawRequest(id: id, method: method, body: body)
                    Task { [weak self] in
                        let response = await raw(request)
                        // The connection may be gone by now: the handler's bookkeeping (`onWritten`) must still run.
                        guard let self else { response.onWritten?(); return }
                        await self.reply(id: id, raw: response)
                    }
                    return
                }
                guard let handler = requestHandler else {
                    reply(id: id, result: .failure(JSONRPCError(code: JSONRPCError.methodNotFoundCode, message: "Method not found: \(method)")))
                    return
                }
                Task { [weak self] in
                    let result = await handler(method, params)
                    await self?.reply(id: id, result: result)
                }
            } else {
                notificationHandler?(method, params)
            }
            return
        }
        if let requestID = id?.intValue, let continuation = pendingRaw.removeValue(forKey: requestID) {
            pendingRawTimers.removeValue(forKey: requestID)?.cancel()
            if let error = message["error"], error.objectValue != nil {
                continuation.resume(throwing: JSONRPCError(code: error["code"]?.intValue ?? -32603,
                                                           message: error["message"]?.stringValue ?? "", data: error["data"]))
            } else {
                continuation.resume(returning: body)
            }
            return
        }
        guard let requestID = id?.intValue, let entry = pending.removeValue(forKey: requestID) else { return }
        entry.timeoutTask.cancel()
        if let error = message["error"], error.objectValue != nil {
            entry.continuation.resume(throwing: JSONRPCError(
                code: error["code"]?.intValue ?? -32603,
                message: error["message"]?.stringValue ?? "",
                data: error["data"]))
        } else {
            entry.continuation.resume(returning: message["result"] ?? .null)
        }
    }

    private func reply(id: JSONValue, raw response: RawResponse) {
        guard !closed else { response.onWritten?(); return }
        switch response.result {
        case .success(let result):
            guard let idText = Self.encode(id) else { response.onWritten?(); return }
            var body = Data("{\"id\":".utf8)
            body.append(idText)
            body.append(Data(",\"jsonrpc\":\"2.0\",\"result\":".utf8))
            body.append(result)
            body.append(UInt8(ascii: "}"))
            enqueue(frame: RPCFrame.encode(body))
        case .failure(let error):
            var e: [String: JSONValue] = ["code": .number(Double(error.code)), "message": .string(error.message)]
            if let data = error.data { e["data"] = data }
            enqueue(["jsonrpc": .string("2.0"), "id": id, "error": .object(e)])
        }
        if let action = response.onWritten { writtenCallbacks.append((enqueuedCount, action)) }
    }

    private func reply(id: JSONValue, result: Result<JSONValue, JSONRPCError>) {
        guard !closed else { return }
        var message: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": id]
        switch result {
        case .success(let value): message["result"] = value
        case .failure(let error):
            var e: [String: JSONValue] = ["code": .number(Double(error.code)), "message": .string(error.message)]
            if let data = error.data { e["data"] = data }
            message["error"] = .object(e)
        }
        enqueue(message)
    }
}
