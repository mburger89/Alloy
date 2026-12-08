import AlloyCore
import AlloyRemote
import AlloyRPC
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The first line of a tool connection: what `alloy-host mcp` and `alloy-host hook` send instead of a `Handshake`.
/// `{"tool":"mcp"|"hook","session":"<uuid>","token":"<64 hex>"}`.
struct ToolHello: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case mcp, hook }
    var tool: Kind
    var session: String
    var token: String

    /// Nil unless the line is exactly such a hello (a `Handshake` line is not).
    static func decode(_ line: Data) -> ToolHello? { try? JSONDecoder().decode(ToolHello.self, from: line) }

    /// A JSON object with a `tool` member: whoever sends one means to be a tool connection, whatever else is wrong with it.
    static func isToolLine(_ line: Data) -> Bool {
        guard let json = JSONValue.parse(line), case .object = json else { return false }
        return json["tool"] != nil
    }

    func line() -> Data { ((try? JSONEncoder().encode(self)) ?? Data()) + Data([0x0A]) }
}

/// Alloy's tools for an agent that runs in this daemon: `alloy-host mcp --session <id>` (the agent's stdio MCP server) and
/// `alloy-host hook --session <id>` (its command hooks) connect to the daemon's socket, prove they belong to the session with the
/// token in its 0600 launch file, and the daemon forwards each message to the laptop that owns the session's project
/// (`mcp.call`, `hook.call`). The tools themselves live on the laptop; this is only the tunnel.
///
/// A wrong token, an unknown session or a malformed hello closes the connection without a word. Tokens are compared in constant
/// time and are never logged. While the laptop cannot be reached (nobody owns the root, the connection is gone, it is past its
/// request cap, or it fails) MCP is answered locally and a hook with `{}`, so the agent never waits on a missing laptop.
///
/// Bounded: a message line is at most `maxLine` bytes (more ends the connection), at most `maxInFlight` messages of a connection
/// are being answered at once (reading stops while they are), at most `maxConnections` tool connections exist, a connection's
/// write queue holds `writeCapacity` bytes, and the remembered `tools/list` answers are `maxCachedLists` of at most
/// `maxCachedListBytes` each.
final class ToolService: @unchecked Sendable {
    static let maxLine = LocalServer.maxBodyBytes
    static let maxInFlight = 16
    static let maxConnections = 64
    static let writeCapacity = 8 << 20
    static let maxCachedLists = 32
    static let maxCachedListBytes = 128 * 1024
    /// The laptop's time to answer a hook: inside the CLI's own wait (`alloy-host hook` answers `{}` by `hookDeadline` regardless).
    static let hookRequestTimeout: Duration = .milliseconds(800)
    static let callTimeout: Duration = .seconds(60)
    static let quickTimeout: Duration = .seconds(10)
    /// A hook connection that has not finished sending its body by then is answered with what it has.
    static let hookBodyDeadline = 2

    /// How long a request to the laptop that it refused as busy is sent again while the laptop is still attached (`ForwardRequest`).
    static let busyRetryBudget: Duration = .seconds(3)

    static let disconnectedText = "Alloy is disconnected. Alloy's tools are unavailable until the laptop reconnects."

    private let projects: Projects
    private let launchFiles: HostLaunchFiles
    private let snapshots: EditSnapshots
    private let logger = Daemon.logger

    private struct State {
        var roots: @Sendable (UUID) -> String? = { _ in nil }
        var connections = 0
        /// The last `tools` array the laptop answered, per session (in memory only).
        var toolLists: [UUID: JSONValue] = [:]
    }

    private let state = Locked(State())

    init(projects: Projects, launchFiles: HostLaunchFiles = HostLaunchFiles()) {
        self.projects = projects
        self.launchFiles = launchFiles
        snapshots = EditSnapshots(launchFiles: launchFiles, log: { [projects] root in projects.whileAwayLog(root: root) })
    }

    /// Tells the service which sessions exist: the project root of a running session, nil for any other.
    func bind(roots: @escaping @Sendable (UUID) -> String?) { state.withLock { $0.roots = roots } }

    var connectionCount: Int { state.withLock { $0.connections } }

    // MARK: Accepting

    /// Takes over `fd` (and `reader`, whose first line was `hello`). Runs on the handshake thread: it checks the hello, then hands
    /// the connection to a task. Closes the descriptor, silently, when the hello is not acceptable.
    func serve(_ hello: ToolHello, fd: Int32, reader: FDReader) {
        guard let session = UUID(uuidString: hello.session), authenticate(session: session, token: hello.token),
              let root = state.withLock({ $0.roots })(session) else {
            logger.notice("tool connection refused")
            close(fd)
            return
        }
        let admitted = state.withLock { s -> Bool in
            guard s.connections < Self.maxConnections else { return false }
            s.connections += 1
            return true
        }
        guard admitted else {
            logger.notice("tool connection refused: too many")
            close(fd)
            return
        }
        // Not `Idle` work: the session's own stream already counts as work for as long as the agent runs.
        logger.notice("tool connection opened: \(hello.tool.rawValue, privacy: .public)")
        Task.detached { [self] in
            await run(hello.tool, session: session, root: root, fd: fd, reader: reader)
            state.withLock { $0.connections -= 1 }
            logger.notice("tool connection closed: \(hello.tool.rawValue, privacy: .public)")
        }
    }

    /// Whether `token` is the session's: read from its launch file and compared in constant time. False for no file.
    func authenticate(session: UUID, token: String) -> Bool {
        let url = launchFiles.directory(for: session).appendingPathComponent("token")
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 256) else { return false }
        let expected = Array(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        return !expected.isEmpty && Self.constantTimeEqual(expected, Array(token.utf8))
    }

    /// Compares without stopping at the first difference: the loop covers the expected token's length, whatever the other one's,
    /// and the difference is kept in a full-width `Int`, so a length difference is never lost. The length of the expected token
    /// is not a secret.
    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        var difference = a.count ^ b.count
        for i in 0 ..< a.count { difference |= Int(a[i] ^ (i < b.count ? b[i] : 0)) }
        return difference == 0
    }

    // MARK: Connection

    private func run(_ kind: ToolHello.Kind, session: UUID, root: String, fd: Int32, reader: FDReader) async {
        let writer = ConnectionWriter(fd: fd, capacity: Self.writeCapacity, onFailure: { shutdown(fd, SHUT_RDWR) })
        let incoming = reader.stream()
        switch kind {
        case .mcp: await relayMCP(session: session, root: root, incoming: incoming, writer: writer)
        case .hook: await answerHook(session: session, root: root, fd: fd, incoming: incoming, writer: writer)
        }
        // The reader thread must be gone before the descriptor is closed. A reply still queued gets 2 s to reach a reader.
        let watchdog = DispatchWorkItem { shutdown(fd, SHUT_RDWR) }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(2), execute: watchdog)
        await writer.drain()
        watchdog.cancel()
        shutdown(fd, SHUT_RD)
        reader.stop()
        await reader.waitUntilEnded()
        writer.stop()
        shutdown(fd, SHUT_RDWR)
        await writer.waitUntilExited()
        close(fd)
    }

    // MARK: MCP

    private func relayMCP(session: UUID, root: String, incoming: AsyncStream<Data>, writer: ConnectionWriter) async {
        let gate = AsyncBudget(capacity: Self.maxInFlight)
        let tasks = Locked<[UInt64: Task<Void, Never>]>([:])
        var next: UInt64 = 0
        var buffer = Data()
        // The leading bytes of `buffer` already searched and found newline-free: a long line is searched once, not once per chunk.
        var searched = 0
        reading: for await chunk in incoming {
            buffer.append(chunk)
            var start = buffer.startIndex
            while let newline = buffer[(start + searched)...].firstIndex(of: 0x0A) {
                searched = 0
                let line = Data(buffer[start ..< newline])
                start = buffer.index(after: newline)
                if line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) { continue }
                guard (try? await gate.acquire(1)) != nil else { break reading }
                let id = next
                next += 1
                let task = Task { [self] in
                    defer { gate.release(1); tasks.withLock { _ = $0.removeValue(forKey: id) } }
                    guard !Task.isCancelled, let reply = await answer(line, session: session, root: root) else { return }
                    await send(reply, to: writer)
                }
                tasks.withLock { $0[id] = task }
            }
            searched = buffer.endIndex - start
            buffer.removeSubrange(buffer.startIndex ..< start)
            if buffer.count > Self.maxLine { break }  // a line that never ends: drop the connection
        }
        // The bridge is gone (or misbehaving): nobody reads what is still being answered.
        gate.close()
        for task in tasks.withLock({ Array($0.values) }) { task.cancel() }
    }

    /// The reply to one line, or nil for none (a notification).
    private func answer(_ line: Data, session: UUID, root: String) async -> JSONValue? {
        guard let message = JSONValue.parse(line), case .object = message else {
            return Self.errorReply(id: .null, code: -32700, "Parse error")
        }
        let method = message["method"]?.stringValue
        let timeout = method == "tools/call" ? Self.callTimeout : Self.quickTimeout
        do {
            let outcome: ForwardRequest.Outcome<HostRPC.McpCallResult> = try await ForwardRequest.send(
                .mcpCall, HostRPC.McpCallParams(sessionID: session, message: message),
                owner: { [projects] in projects.ownerConnection(root: root) }, root: root, timeout: timeout, busyBudget: Self.busyRetryBudget)
            guard case .value(let result) = outcome else { return detached(message, session: session) }
            if method == "tools/list", let tools = result.reply?["result"]?["tools"], case .array = tools { remember(tools, session: session) }
            return result.reply
        } catch is CancellationError {
            return nil
        } catch {
            // The laptop is unreachable, or too busy (the request cap), or failed: the detached answers.
            if Task.isCancelled { return nil }
            return detached(message, session: session)
        }
    }

    /// What an agent hears while the laptop cannot answer.
    func detached(_ message: JSONValue, session: UUID) -> JSONValue? {
        guard let id = message["id"], id != .null else { return nil }  // a notification
        switch message["method"]?.stringValue {
        case "initialize":
            let asked = message["params"]?["protocolVersion"]?.stringValue
            let version = asked.flatMap { MCPServer.supportedVersions.contains($0) ? $0 : nil } ?? MCPServer.latestVersion
            return Self.result(id: id, .object([
                "protocolVersion": .string(version),
                "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object(["name": .string("alloy"), "version": .string("1")]),
            ]))
        case "ping":
            return Self.result(id: id, .object([:]))
        case "tools/list":
            return Self.result(id: id, .object(["tools": state.withLock { $0.toolLists[session] } ?? .array([])]))
        case "tools/call":
            return Self.result(id: id, .object([
                "content": .array([.object(["type": .string("text"), "text": .string(Self.disconnectedText)])]),
                "isError": .bool(true),
            ]))
        default:
            return Self.errorReply(id: id, code: -32601, "Method not found")
        }
    }

    /// Drops the remembered tool lists of sessions that are not running (idle entry; takes only this service's lock and the
    /// session table's).
    func pruneToolLists() {
        state.withLock { s in
            let live = s.roots
            for key in s.toolLists.keys where live(key) == nil { s.toolLists[key] = nil }
        }
    }

    /// Keeps the session's last attached `tools/list` answer for the time it is detached. Bounded in size and count; entries of
    /// sessions that no longer exist go first.
    private func remember(_ tools: JSONValue, session: UUID) {
        guard let size = try? JSONEncoder().encode(tools).count, size <= Self.maxCachedListBytes else { return }
        state.withLock { s in
            if s.toolLists[session] == nil, s.toolLists.count >= Self.maxCachedLists {
                let live = s.roots
                for key in s.toolLists.keys where live(key) == nil { s.toolLists[key] = nil }
                if s.toolLists.count >= Self.maxCachedLists, let victim = s.toolLists.keys.first { s.toolLists[victim] = nil }
            }
            s.toolLists[session] = tools
        }
    }

    private static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    private static func errorReply(id: JSONValue, code: Int, _ message: String) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(Double(code)), "message": .string(message)])])
    }

    private func send(_ reply: JSONValue, to writer: ConnectionWriter) async {
        guard var data = try? JSONEncoder().encode(reply) else { return }
        if data.count > Self.writeCapacity - 1 {
            let id = reply["id"] ?? .null
            data = (try? JSONEncoder().encode(Self.errorReply(id: id, code: -32603, "The answer is too large"))) ?? Data()
        }
        try? await writer.send(data + Data([0x0A]))
    }

    // MARK: Hooks

    /// Snapshots (PreToolUse) or settles (PostToolUse) the file an edit tool names; no other hook does anything here. All path and file I/O
    /// runs on a worker. A PostToolUse whose path no longer resolves still deletes its snapshot.
    private func attributeEdit(_ body: JSONValue, event: String, session: UUID, root: String) async {
        guard event == HookEvent.preToolUse.rawValue || event == HookEvent.postToolUse.rawValue,
              let toolUseID = EditSnapshots.editToolUse(in: body) else { return }
        let owned = projects.ownerConnection(root: root) != nil
        let snapshots = snapshots
        let pre = event == HookEvent.preToolUse.rawValue
        _ = try? await Daemon.workers.run {
            guard let (_, target) = EditSnapshots.target(of: body, root: root) else {
                if !pre { snapshots.discard(session: session, toolUseID: toolUseID) }
                return
            }
            if pre {
                snapshots.before(session: session, toolUseID: toolUseID, target: target, owned: owned)
            } else {
                _ = snapshots.after(session: session, toolUseID: toolUseID, root: root, owned: owned)
            }
        }
    }

    /// Reads the hook body to its end (the hook process closes its side), asks the laptop, answers one line and ends.
    private func answerHook(session: UUID, root: String, fd: Int32, incoming: AsyncStream<Data>, writer: ConnectionWriter) async {
        // A body that does not finish is cut off at the deadline (the read ends when the socket's read side is shut down).
        let cutoff = DispatchWorkItem { shutdown(fd, SHUT_RD) }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(Self.hookBodyDeadline), execute: cutoff)
        var body = Data()
        var tooLarge = false
        for await chunk in incoming {
            body.append(chunk)
            if body.count > Self.maxLine { tooLarge = true; break }
        }
        cutoff.cancel()
        var reply = JSONValue.object([:])
        if !tooLarge, let json = JSONValue.parse(body), case .object = json,
           let event = json["hook_event_name"]?.stringValue {
            // An edit tool's hooks also attribute a Claude edit made while no Mac is attached (`EditSnapshots`). The snapshot runs
            // alongside the forward, so it never eats into the Mac's hook budget; the reply waits for both (the tool does not write
            // before its PreToolUse hook has answered).
            async let attributed: Void = attributeEdit(json, event: event, session: session, root: root)
            let outcome: ForwardRequest.Outcome<HostRPC.HookCallResult>? = try? await ForwardRequest.send(
                .hookCall, HostRPC.HookCallParams(sessionID: session, event: event, body: json),
                owner: { [projects] in projects.ownerConnection(root: root) }, root: root, timeout: Self.hookRequestTimeout, busyBudget: Self.busyRetryBudget)
            await attributed
            if case .value(let answered)? = outcome, case .object = answered.reply { reply = answered.reply }
        }
        try? await writer.send(((try? JSONEncoder().encode(reply)) ?? Data("{}".utf8)) + Data([0x0A]))
    }
}
