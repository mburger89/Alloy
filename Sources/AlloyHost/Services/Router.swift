import AlloyCore
import AlloyRemote
import AlloyRPC
import Foundation

/// The daemon's method table: JSON-RPC method name -> handler. One router serves every connection; the handler receives the
/// `HostConnection` the request came in on.
///
/// ## Registering (what D2 uses)
///
///     router.register(.watch) { (connection, p: HostRPC.WatchStartParams) -> HostRPC.WatchStartResult in ... }
///     struct WatchService: HostService { func register(on router: RPCRouter) { router.register(.watch) { ... } } }
///
/// plus one line in `HostServices.register(on:projects:)`. Annotate the handler's params and result types and use the types
/// `HostRPC` documents for the method.
///
/// ## Notifications to the client (what D2 uses)
/// - `try await connection.notify(.watchBatch, batch)`: ordered and backpressured. It returns once the message is queued on the
///   connection, and waits while the connection's write queue is full. Messages sent one after another from one task arrive in
///   that order. Use this for `watch.batch` and `search.batch`, from one sequential task per watch or search.
/// - `connection.post(.takenOver, value)`: fire and forget, still in order, for rare events. A bounded queue (64) in front of
///   the same path; when it is full the newest message is dropped (returns false).
///
/// ## What the router does for every request
/// - Decodes params from the raw message with `Codable`, so integers above 2^53 (inodes, ids, sequence numbers) stay exact, and
///   encodes the result the same way. A missing `params` decodes as `{}`.
/// - Counts the request as work (`Idle.workStarted`) until its reply is queued on the connection; `countsAsWork: false` leaves
///   it out (`host.upgrade` must not wait for itself).
/// - Runs the handler in a task the connection can cancel: `$/cancelRequest` and the end of the connection cancel it.
/// - Discards the blobs the request carried (every `{id,size}` object in its params) when it fails, whether the params decoded
///   or not, so a failed call never leaves its blobs waiting for their TTL.
/// - Maps thrown errors to JSON-RPC errors (`RPCErrors.map`).
///
/// A handler claims its request's blobs right after decoding (`connection.blobs.claim`) and sends result blobs
/// (`connection.blobs.send(_, over: connection.blobChannel)`, or the `HostRPC` helpers) before it returns the result.
/// `RequestContext.afterReply { }` runs an action once the reply is queued.
final class RPCRouter: @unchecked Sendable {
    typealias RawHandler = @Sendable (HostConnection, Data) async throws -> Data

    private struct Entry {
        var countsAsWork: Bool
        var handler: RawHandler
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    /// Registers `handler` for `method`. A method registers once (a second registration is a programming error).
    func register<Params: Decodable & Sendable, Result: Encodable & Sendable>(
        _ method: HostRPC.Method, countsAsWork: Bool = true,
        _ handler: @escaping @Sendable (HostConnection, Params) async throws -> Result
    ) {
        register(name: method.rawValue, countsAsWork: countsAsWork, handler)
    }

    /// `register` for a method that is not part of `HostRPC.Method` (the test hooks).
    func register<Params: Decodable & Sendable, Result: Encodable & Sendable>(
        name method: String, countsAsWork: Bool = true,
        _ handler: @escaping @Sendable (HostConnection, Params) async throws -> Result
    ) {
        let raw: RawHandler = { connection, body in
            let params: Params
            do { params = try ParamsEnvelope<Params>.decode(from: body) } catch {
                throw JSONRPCError(code: -32602, message: "invalid params for \(method): \(error)")
            }
            return try HostConnection.encoder.encode(try await handler(connection, params))
        }
        lock.withLock {
            precondition(entries[method] == nil, "\(method) is registered twice")
            entries[method] = Entry(countsAsWork: countsAsWork, handler: raw)
        }
    }

    func dispatch(_ connection: HostConnection, _ request: RawRequest) async -> RawResponse {
        guard let entry = lock.withLock({ entries[request.method] }) else {
            return RawResponse(result: .failure(JSONRPCError(code: JSONRPCError.methodNotFoundCode, message: "unknown method \(request.method)")))
        }
        if entry.countsAsWork { Idle.workStarted() }
        let afterReply = AfterReply()
        // Whatever happens to the reply (queued, dropped because the connection is gone, never sent), the request stops counting
        // as work exactly once, and the after-reply action runs exactly once.
        let countsAsWork = entry.countsAsWork
        let finish = Once {
            if countsAsWork { Idle.workFinished() }
            afterReply.run()
        }
        let result: Result<Data, JSONRPCError> = await RequestContext.$afterReply.withValue(afterReply) {
            await connection.tracked(request.id) {
                do {
                    // A turn to run: at most `maxExecuting` handlers at once per connection (cancellable while it waits).
                    _ = try await connection.executing.acquire(1)
                    defer { connection.executing.release(1) }
                    return .success(try await entry.handler(connection, request.body))
                } catch {
                    for ref in BlobRefs.find(in: request.body) { await connection.blobs.discard(ref) }
                    return .failure(RPCErrors.map(error))
                }
            }
        }
        // After the reply is queued: work that ends here is work whose answer is on its way to the client.
        return RawResponse(result: result, onWritten: { finish.run() })
    }
}

/// Per-request context for handlers.
enum RequestContext {
    @TaskLocal static var afterReply: AfterReply?

    /// Runs `action` once the reply to the current request has been queued on its connection (or the connection ended first).
    static func afterReply(_ action: @escaping @Sendable () -> Void) { afterReply?.set(action) }
}

/// An action that runs once, however often `run` is called.
final class Once: @unchecked Sendable {
    private let action = Locked<(@Sendable () -> Void)?>(nil)
    init(_ action: @escaping @Sendable () -> Void) { self.action.withLock { $0 = action } }
    func run() { action.withLock { (current: inout (@Sendable () -> Void)?) -> (@Sendable () -> Void)? in defer { current = nil }; return current }?() }
}

final class AfterReply: @unchecked Sendable {
    private let action = Locked<(@Sendable () -> Void)?>(nil)
    func set(_ new: @escaping @Sendable () -> Void) { action.withLock { $0 = new } }
    func run() { action.withLock { (current: inout (@Sendable () -> Void)?) -> (@Sendable () -> Void)? in defer { current = nil }; return current }?() }
}

/// A group of methods registered together. D2 (watch, search) adds its own conforming types and one line in
/// `HostServices.register(on:projects:)`.
protocol HostService {
    func register(on router: RPCRouter)
}

/// `host.sessions` and `host.stopSessions`: every pty and agent session of this user, through the registered `SessionOwner`s.
struct SessionsService: HostService {
    let owners: SessionOwners

    func register(on router: RPCRouter) {
        let owners = owners
        router.register(.hostSessions) { (connection, _: HostRPC.Empty) -> HostRPC.SessionsResult in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            return HostRPC.SessionsResult(count: owners.count)
        }
        router.register(.hostStopSessions) { (connection, _: HostRPC.Empty) -> HostRPC.StopSessionsResult in
            guard connection.identity != nil else { throw JSONRPCErrors.invalid("hello first") }
            return HostRPC.StopSessionsResult(stopped: await owners.stopAll())
        }
    }
}

enum HostServices {
    /// Every service the daemon serves.
    static func register(on router: RPCRouter, projects: Projects, streams: StreamRegistry, owners: SessionOwners, tools: ToolService) {
        HostInfoService(projects: projects).register(on: router)
        ProjectService(projects: projects).register(on: router)
        FSService(projects: projects).register(on: router)
        ProcService(projects: projects).register(on: router)
        WatchEndpoint().register(on: router)
        SearchEndpoint().register(on: router)
        streams.bind(to: projects)
        StreamService(registry: streams, projects: projects).register(on: router)
        let ptys = PtyService(registry: streams, projects: projects)
        ptys.register(on: router)
        owners.register(ptys)
        let agents = AgentService(projects: projects, streams: streams)
        agents.register(on: router)
        owners.register(agents)
        tools.bind(roots: { agents.sessionRoot($0) })
        SessionsService(owners: owners).register(on: router)
        #if DEBUG
        if TestHooks.enabled { TestHooks(projects: projects, streams: streams).register(on: router) }
        #endif
    }
}

/// `{"params": <P>}` out of a whole request message.
private struct ParamsEnvelope<P: Decodable>: Decodable {
    var params: P?
    private enum CodingKeys: String, CodingKey { case params }
    init(from decoder: Decoder) throws {
        params = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(P.self, forKey: .params)
    }

    static func decode(from body: Data) throws -> P {
        if let params = try JSONDecoder().decode(ParamsEnvelope<P>.self, from: body).params { return params }
        return try JSONDecoder().decode(P.self, from: Data("{}".utf8))
    }
}

enum BlobRefs {
    /// Every `{id, size}` object in a JSON message: the blob references of a request, found without knowing its params type.
    static func find(in body: Data) -> [HostRPC.BlobRef] {
        guard let root = try? JSONSerialization.jsonObject(with: body) else { return [] }
        var found: [HostRPC.BlobRef] = []
        func walk(_ value: Any) {
            if let object = value as? [String: Any] {
                if object.count == 2, let id = object["id"] as? NSNumber, let size = object["size"] as? NSNumber {
                    found.append(HostRPC.BlobRef(id: id.uint64Value, size: size.intValue))
                } else {
                    for child in object.values { walk(child) }
                }
            } else if let array = value as? [Any] {
                for child in array { walk(child) }
            }
        }
        walk(root)
        return found
    }
}

/// Everything a handler needs to know about the connection it serves.
final class HostConnection: @unchecked Sendable {
    /// Requests running at once per connection.
    static let maxExecuting = 32
    /// Requests taken off the wire at once per connection (running plus waiting for a turn). The read loop stops reading
    /// channel 1 beyond it; below it a `$/cancelRequest` is always read.
    static let maxOutstanding = 64
    /// Requests to the client (`request`) in flight at once per connection; past it `request` throws at once. Never above what the
    /// client serves at once (`RemoteHost.maxClientRequests`), or the client would refuse with `clientBusy` what the daemon sent.
    static let maxClientRequests = RemoteHost.maxClientRequests
    /// Messages `post` may have waiting.
    static let maxPosted = 64

    /// The message of the `clientUnavailable` a request cancelled by a takeover throws (`isTakeoverCancel`).
    static let takeoverCancelMessage = "the project was taken over"
    /// The same for a request cancelled before it was queued for writing: the Mac never saw it, so it is not counted as maybe run.
    static let takeoverCancelUnsentMessage = "the project was taken over before the request was sent"
    /// Whether `error` is a request that was cancelled because its root was taken over (not a Mac that answered it could not serve now):
    /// the root has a new owner, so the request can be sent there (`ForwardRequest`).
    static func isTakeoverCancel(_ error: JSONRPCError) -> Bool {
        error.code == HostRPC.ErrorCode.clientUnavailable.rawValue && (error.message == takeoverCancelMessage || error.message == takeoverCancelUnsentMessage)
    }
    /// A takeover cancel that came before the request was sent: it is rerouted, but the Mac that lost the root cannot have run it.
    static func isUnsentTakeoverCancel(_ error: JSONRPCError) -> Bool {
        error.code == HostRPC.ErrorCode.clientUnavailable.rawValue && error.message == takeoverCancelUnsentMessage
    }

    let token: UInt64
    /// Blobs of this connection (receiving runs on `blobChannel` from the connection's start).
    let blobs: BlobStore
    let blobChannel: MuxChannel
    /// The connection's mux, for opening dynamic channels (streams). Nil in tests that build a connection without one.
    let mux: Mux?
    /// The read gate and the running limit (see `maxOutstanding`, `maxExecuting`).
    let outstanding = AsyncBudget(capacity: HostConnection.maxOutstanding)
    let executing = AsyncBudget(capacity: HostConnection.maxExecuting)

    struct Identity: Sendable, Equatable {
        var clientID: UUID
        var clientName: String
    }

    private struct State {
        var identity: Identity?
        var rpc: JSONRPCConnection?
        var closeHooks: [@Sendable () -> Void] = []
        var closed = false
        var drain: (@Sendable () async -> Void)?
        var tasks: [Int: Task<Result<Data, JSONRPCError>, Never>] = [:]
        var posted: [Data] = []
        var posting = false
        var clientRequests = 0
        var clientCalls: [UInt64: ClientCall] = [:]
        var nextClientCall: UInt64 = 0
    }

    /// A request to the client in flight, tagged with the project root it was sent for (so a takeover of that root can cancel it).
    private final class ClientCall: @unchecked Sendable {
        let root: String
        let task: Task<Data, any Error>
        var cancelledByTakeover = false
        init(root: String, task: Task<Data, any Error>) { self.root = root; self.task = task }
    }

    private let state = Locked(State())

    init(token: UInt64, blobs: BlobStore, blobChannel: MuxChannel, mux: Mux? = nil) {
        self.token = token
        self.blobs = blobs
        self.blobChannel = blobChannel
        self.mux = mux
    }

    /// True once the connection has ended (its close hooks run, or are about to).
    var isClosed: Bool { state.withLock { $0.closed } }

    /// Set by `host.hello`.
    var identity: Identity? {
        get { state.withLock { $0.identity } }
        set { state.withLock { $0.identity = newValue } }
    }

    func bind(rpc: JSONRPCConnection, drain: @escaping @Sendable () async -> Void) {
        state.withLock { $0.rpc = rpc; $0.drain = drain }
    }

    // MARK: Notifications

    /// Slashes stay unescaped, as everywhere else on the wire.
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }

    static func notificationBody(_ notification: HostRPC.Notification, _ params: some Encodable) throws -> Data {
        var body = Data("{\"jsonrpc\":\"2.0\",\"method\":\"\(notification.rawValue)\",\"params\":".utf8)
        body.append(try Self.encoder.encode(params))
        body.append(UInt8(ascii: "}"))
        return body
    }

    /// Queues a notification on the connection: ordered (one task's calls arrive in order) and backpressured (waits while the
    /// connection's write queue is full). Throws when the connection is gone.
    func notify(_ notification: HostRPC.Notification, _ params: some Encodable) async throws {
        guard let rpc = state.withLock({ $0.rpc }) else { throw JSONRPCError.connectionClosed }
        try await rpc.notify(encodedBody: try Self.notificationBody(notification, params))
    }

    /// Fire and forget, in order, through a bounded queue (`maxPosted`). False when dropped (queue full or connection gone).
    @discardableResult
    func post(_ notification: HostRPC.Notification, _ params: some Encodable) -> Bool {
        guard let body = try? Self.notificationBody(notification, params) else { return false }
        let start = state.withLock { s -> Bool? in
            guard !s.closed, s.rpc != nil, s.posted.count < Self.maxPosted else { return nil }
            s.posted.append(body)
            if s.posting { return false }
            s.posting = true
            return true
        }
        guard let start else { return false }
        if start { Task { await drainPosted() } }
        return true
    }

    private func drainPosted() async {
        while true {
            let next = state.withLock { s -> (Data, JSONRPCConnection)? in
                guard !s.posted.isEmpty, let rpc = s.rpc else { s.posted = []; s.posting = false; return nil }
                return (s.posted.removeFirst(), rpc)
            }
            guard let (body, rpc) = next else { return }
            try? await rpc.notify(encodedBody: body)
        }
    }

    // MARK: Requests

    /// Requests to the client waiting for their answer; for tests.
    var outstandingRequests: Int { state.withLock { $0.clientRequests } }

    private struct Reply<R: Decodable>: Decodable { var result: R }

    /// The message of the `clientUnavailable` a request throws when the connection was gone, or never had room, before it was queued.
    static let notSentMessage = "the client's connection was gone before the request was sent"

    /// Calls a client method (`HostRPC.ClientMethod`) on this connection and waits for its answer. Throws `JSONRPCError`: `timedOut` after
    /// `timeout` or `connectionClosed` for a link lost with the request in flight, `clientUnavailable` for one that never left (`notSentMessage`,
    /// or a takeover cancel), or the error the client answered with. The reply is read as soon as it arrives: nothing is queued on the
    /// daemon's side beyond the write queue's own bound.
    func request<P: Encodable, R: Decodable>(_ method: HostRPC.ClientMethod, _ params: P, timeout: Duration, root: String? = nil) async throws -> R {
        let rpc: JSONRPCConnection? = state.withLock { s in
            guard s.rpc != nil, s.clientRequests < Self.maxClientRequests else { return nil }
            s.clientRequests += 1
            return s.rpc
        }
        guard let rpc else {
            // Closed, or too many in flight: either way the caller falls back at once, nothing waits for a slot.
            throw state.withLock({ $0.rpc }) == nil ? JSONRPCError(code: HostRPC.ErrorCode.clientUnavailable.rawValue, message: Self.notSentMessage)
                : JSONRPCError(code: HostRPC.ErrorCode.clientBusy.rawValue, message: "too many requests to the client in flight")
        }
        defer { state.withLock { $0.clientRequests -= 1 } }
        let body = try JSONEncoder().encode(params)
        let name = method.rawValue
        let sent = Locked(false)
        let task = Task { try await rpc.requestRaw(name, paramsBody: body, timeout: timeout, onSent: { sent.withLock { $0 = true } }) }
        // `root` is the project's real root (the callers' own). A request sent for a root is cancelled when that root is taken over (`cancelClientRequests`): the Mac that lost it must not
        // go on being asked, or its answer applied, for the project.
        let call = root.map { ClientCall(root: $0, task: task) }
        let key: UInt64? = call.map { call in state.withLock { s in s.nextClientCall += 1; s.clientCalls[s.nextClientCall] = call; return s.nextClientCall } }
        defer { if let key { state.withLock { _ = $0.clientCalls.removeValue(forKey: key) } } }
        let reply: Data
        do {
            reply = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            // Cancelled by a takeover (not by the caller): the Mac cannot be asked any more, which is a link failure, so the caller
            // serves the request another way.
            if let call, state.withLock({ _ in call.cancelledByTakeover }), !Task.isCancelled {
                throw JSONRPCError(code: HostRPC.ErrorCode.clientUnavailable.rawValue,
                                   message: sent.withLock({ $0 }) ? Self.takeoverCancelMessage : Self.takeoverCancelUnsentMessage)
            }
            // The connection closed (or the write queue never had room) before the request was queued: the client never saw it, which is
            // not the same as a link that dropped with it in flight.
            if let failure = error as? JSONRPCError, failure == .connectionClosed || failure == .timedOut, !sent.withLock({ $0 }) {
                throw JSONRPCError(code: HostRPC.ErrorCode.clientUnavailable.rawValue, message: Self.notSentMessage)
            }
            throw error
        }
        return try JSONDecoder().decode(Reply<R>.self, from: reply).result
    }

    /// Cancels the requests in flight on this connection that were sent for a root overlapping `root` (it was taken over by another Mac).
    func cancelClientRequests(root: String) {
        let calls = state.withLock { s -> [ClientCall] in
            let hit = s.clientCalls.values.filter { Projects.overlap($0.root, root) }
            for call in hit { call.cancelledByTakeover = true }
            return Array(hit)
        }
        for call in calls { call.task.cancel() }
    }

    /// Runs `work` as a task the connection can cancel by request id (`$/cancelRequest`) or at its end.
    func tracked(_ id: JSONValue, _ work: @escaping @Sendable () async -> Result<Data, JSONRPCError>) async -> Result<Data, JSONRPCError> {
        let task = Task { await work() }
        let key = id.intValue
        let cancelNow = state.withLock { s -> Bool in
            if s.closed { return true }
            if let key { s.tasks[key] = task }
            return false
        }
        if cancelNow { task.cancel() }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if let key { state.withLock { _ = $0.tasks.removeValue(forKey: key) } }
        return result
    }

    /// `$/cancelRequest`: cancels the in-flight request with this id (a running `proc.run` child gets SIGTERM).
    func cancelRequest(_ id: Int) {
        state.withLock { $0.tasks[id] }?.cancel()
    }

    /// Waits until everything queued for the wire so far has been written (or the connection is gone).
    func drainWrites() async {
        if let drain = state.withLock({ $0.drain }) { await drain() }
    }

    /// Runs `hook` once when the connection ends (at once if it already has): where a service drops what it holds for it.
    func onClose(_ hook: @escaping @Sendable () -> Void) {
        let now = state.withLock { s -> Bool in
            if s.closed { return true }
            s.closeHooks.append(hook)
            return false
        }
        if now { hook() }
    }

    /// Called once by the connection's teardown.
    func closed() {
        let (hooks, tasks) = state.withLock { s -> ([@Sendable () -> Void], [Task<Result<Data, JSONRPCError>, Never>]) in
            s.closed = true
            s.rpc = nil
            s.drain = nil
            s.posted = []
            defer { s.closeHooks = []; s.tasks = [:] }
            return (s.closeHooks, Array(s.tasks.values))
        }
        outstanding.close()
        executing.close()
        for task in tasks { task.cancel() }
        for hook in hooks { hook() }
    }
}

/// Thrown errors -> JSON-RPC errors. `HostRPCError`s keep their wire codes (`HostRPC.ErrorCode`); other failures use
/// `serverError` with the error's description, and a file-system or POSIX error also carries its domain and code in `data`.
enum RPCErrors {
    static let serverError = -32000

    static func map(_ error: any Error) -> JSONRPCError {
        if let error = error as? JSONRPCError { return error }
        if let error = error as? HostRPCError { return JSONRPCError(code: error.code, message: "\(error)") }
        if error is CancellationError { return JSONRPCError(code: JSONRPCError.requestCancelled, message: "cancelled") }
        if error is DecodingError { return JSONRPCError(code: -32602, message: "invalid params: \(error)") }
        let ns = error as NSError
        return JSONRPCError(code: serverError, message: error.localizedDescription,
                            data: .object(["domain": .string(ns.domain), "code": .number(Double(ns.code))]))
    }
}
