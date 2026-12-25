import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing

/// `alloy-host mcp` and `alloy-host hook` against a real daemon (an isolated `ALLOY_HOST_HOME`, a fake `claude`), with a
/// `TestClient` as the laptop that owns the project. Nothing here touches the real `~/.alloy` or `~/.claude`.

/// A running `alloy-host mcp` or `hook`: its stdin is ours to write, its stdout is collected line by line.
private final class ToolProcess: @unchecked Sendable {
    private let process = Process()
    private let stdin = Pipe(), stdout = Pipe()
    private let buffer = Locked<Data>(Data())
    private let exited = DispatchSemaphore(value: 0)
    private let status = Locked<Int32?>(nil)
    let started = ContinuousClock.now

    init(_ args: [String], env: [String: String]) throws {
        process.executableURL = hostBinary()
        process.arguments = args
        process.environment = env
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [exited, status] p in status.withLock { $0 = p.terminationStatus }; exited.signal() }
        try process.run()
        let handle = stdout.fileHandleForReading, buffer = buffer
        let thread = Thread {
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { return }
                buffer.withLock { $0.append(chunk) }
            }
        }
        thread.start()
    }

    var pid: pid_t { process.processIdentifier }
    func write(_ text: String) { try? stdin.fileHandleForWriting.write(contentsOf: Data(text.utf8)) }
    func send(_ json: JSONValue) { write(String(decoding: (try? JSONEncoder().encode(json)) ?? Data(), as: UTF8.self) + "\n") }
    func closeInput() { try? stdin.fileHandleForWriting.close() }
    var output: String { String(decoding: buffer.withLock { $0 }, as: UTF8.self) }

    /// The next complete line not yet taken, waiting up to `seconds`.
    private let taken = Locked<Int>(0)
    func line(seconds: Double = 5) async -> JSONValue? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let lines = output.split(separator: "\n", omittingEmptySubsequences: true)
            let complete = output.hasSuffix("\n") ? lines.count : max(0, lines.count - 1)
            let index = taken.withLock { $0 }
            if index < complete {
                taken.withLock { $0 += 1 }
                return try? JSONDecoder().decode(JSONValue.self, from: Data(lines[index].utf8))
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    /// The exit status, waiting up to `seconds`; nil when it is still running.
    func waitExit(seconds: Int = 10) -> Int32? {
        if status.withLock({ $0 }) == nil, exited.wait(timeout: .now() + .seconds(seconds)) == .timedOut { return nil }
        return status.withLock { $0 }
    }

    /// Ends our own child, whatever state it is in.
    func kill() {
        closeInput()
        if process.isRunning { process.terminate() }
        _ = exited.wait(timeout: .now() + 2)
    }
}

private func request(_ id: Int, _ method: String, _ params: JSONValue? = nil) -> JSONValue {
    var object: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method)]
    if let params { object["params"] = params }
    return .object(object)
}

private let disconnected = "Alloy is disconnected. Alloy's tools are unavailable until the laptop reconnects."

/// One daemon, one attached laptop (`client`), one running agent session with launch files.
private final class Rig: @unchecked Sendable {
    let daemon: DaemonHandle
    let client: TestClient
    let project: TempDir
    let scratch: TempDir
    let session = UUID()
    /// What the laptop was asked, in order.
    let calls = Locked<[(method: String, params: JSONValue)]>([])
    /// How the laptop answers `mcp.call` / `hook.call`: set by a test before it sends.
    let mcpAnswer = Locked<@Sendable (JSONValue) async -> Result<JSONValue, JSONRPCError>>({ params in
        // By default the laptop answers every request with an empty result, and a notification with nothing.
        guard let id = params["message"]?["id"] else { return .success(.object([:])) }
        return .success(.object(["reply": .object(["jsonrpc": .string("2.0"), "id": id, "result": .object([:])])]))
    })
    let hookAnswer = Locked<@Sendable (JSONValue) async -> Result<JSONValue, JSONRPCError>>({ _ in .success(.object(["reply": .object([:])])) })
    private var tools: [ToolProcess] = []

    init() async throws {
        scratch = TempDir("tool-scratch", resolveSymlinks: true)
        let claude = scratch.file("claude")
        let source = try #require(Bundle.module.url(forResource: "fake-claude", withExtension: nil, subdirectory: "Support"))
        try FileManager.default.copyItem(at: source, to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        daemon = try DaemonHandle(extraEnv: ["ZDOTDIR": scratch.url.path, "FAKE_CLAUDE_DUMP": scratch.file("dump").path])
        project = TempDir("tool-project", resolveSymlinks: true)
        do {
            client = try await daemon.connect()
            _ = try await client.attach(project.url.path)
            let calls = calls, mcpAnswer = mcpAnswer, hookAnswer = hookAnswer
            await client.rpc.onRequest { method, params in
                calls.withLock { $0.append((method, params ?? .null)) }
                switch method {
                case "mcp.call": return await mcpAnswer.withLock { $0 }(params ?? .null)
                case "hook.call": return await hookAnswer.withLock { $0 }(params ?? .null)
                default: return .failure(JSONRPCError(code: -32601, message: "no \(method)"))
                }
            }
            let launch = LaunchConfiguration(executable: claude, projectDirectory: project.url, sessionID: session, resume: false)
            let _: HostRPC.AgentStartResult = try await client.call(.agentStart, HostRPC.AgentStartParams(
                root: project.url.path, sessionID: session,
                backend: .claude(launch, tools: AlloyToolsRequest(mcp: true, hooks: true))))
        } catch { daemon.shutdown(); throw error }
    }

    var launchDirectory: URL { daemon.home.appendingPathComponent("Alloy/session-launch/\(session.uuidString.lowercased())") }
    var token: String {
        ((try? String(contentsOf: launchDirectory.appendingPathComponent("token"), encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var env: [String: String] { daemon.fixture.env }

    func mcp(session: UUID? = nil) throws -> ToolProcess {
        let p = try ToolProcess(["mcp", "--session", (session ?? self.session).uuidString.lowercased()], env: env)
        tools.append(p)
        return p
    }

    func hook(_ body: String, session: UUID? = nil) throws -> ToolProcess {
        let p = try ToolProcess(["hook", "--session", (session ?? self.session).uuidString.lowercased()], env: env)
        tools.append(p)
        p.write(body)
        p.closeInput()
        return p
    }

    /// The laptop goes away: its connection ends, and this returns once the daemon (another process) answers a `tools/call`
    /// as detached, so the tests that follow really run with no owner.
    func detach() async {
        await client.close()
        for _ in 0 ..< 100 {
            if let probe = try? mcp() {
                probe.send(request(0, "tools/call", .object(["name": .string("probe")])))
                let reply = await probe.line(seconds: 2)
                probe.kill()
                if reply?["result"]?["isError"]?.boolValue == true { return }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("the daemon still has an owner")
    }

    func shutdown() async {
        for p in tools { p.kill() }
        await client.close()
        daemon.shutdown()
    }
}

private func withRig(_ body: (Rig) async throws -> Void) async throws {
    let rig = try await Rig()
    do { try await body(rig) } catch { await rig.shutdown(); throw error }
    await rig.shutdown()
}

private let hookBody = """
{"hook_event_name":"PreToolUse","tool_name":"Edit","tool_use_id":"t1","tool_input":{"file_path":"/p/a.txt"},"session_id":"cli-1"}
"""

@Suite(.serialized) struct HostToolBridgeTests {
    @Test func mcpToolsListAndCallReachTheLaptop() async throws {
        try await withRig { rig in
            rig.mcpAnswer.withLock { $0 = { params in
                let message = params["message"] ?? .null
                let id = message["id"] ?? .null
                switch message["method"]?.stringValue {
                case "tools/list":
                    return .success(.object(["reply": .object(["jsonrpc": .string("2.0"), "id": id,
                        "result": .object(["tools": .array([.object(["name": .string("notes_lookup")])])])])]))
                case "tools/call":
                    return .success(.object(["reply": .object(["jsonrpc": .string("2.0"), "id": id,
                        "result": .object(["content": .array([.object(["type": .string("text"), "text": .string("found")])]),
                                           "isError": .bool(false)])])]))
                default: return .success(.object([:]))  // a notification: no reply
                }
            } }
            let bridge = try rig.mcp()
            bridge.send(request(1, "tools/list"))
            let list = try #require(await bridge.line())
            #expect(list["id"]?.intValue == 1)
            #expect(list["result"]?["tools"]?.arrayValue?.first?["name"]?.stringValue == "notes_lookup")
            // A notification has no answer; the next request still gets one.
            bridge.send(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]))
            bridge.send(request(2, "tools/call", .object(["name": .string("notes_lookup"), "arguments": .object([:])])))
            let call = try #require(await bridge.line())
            #expect(call["id"]?.intValue == 2)
            #expect(call["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue == "found")
            let seen = rig.calls.withLock { $0 }.filter { $0.method == "mcp.call" }
            #expect(seen.count == 3)
            #expect(seen.allSatisfy { $0.params["sessionID"]?.stringValue?.lowercased() == rig.session.uuidString.lowercased() })
            #expect(seen[0].params["message"]?["method"]?.stringValue == "tools/list")
            // Every line is answered by a task of its own (a slow call must not hold the lines behind it), so the two lines sent
            // back to back reach the laptop in either order: what matters is that both do, and that the request is still answered.
            #expect(Set(seen.dropFirst().compactMap { $0.params["message"]?["method"]?.stringValue }) == ["notifications/initialized", "tools/call"])
            // Closing stdin ends the bridge.
            let closing = ContinuousClock.now
            bridge.closeInput()
            #expect(bridge.waitExit(seconds: 5) == 0)
            #expect(closing.duration(to: .now) < .milliseconds(1_000), "the bridge took \(closing.duration(to: .now)) to end")
        }
    }

    @Test func mcpWhileDetachedSaysDisconnected() async throws {
        try await withRig { rig in
            await rig.detach()
            let bridge = try rig.mcp()
            bridge.send(request(1, "initialize", .object(["protocolVersion": .string("2025-06-18")])))
            let initialized = try #require(await bridge.line())
            #expect(initialized["id"]?.intValue == 1)
            #expect(initialized["result"]?["protocolVersion"]?.stringValue == "2025-06-18")
            #expect(initialized["result"]?["serverInfo"]?["name"]?.stringValue == "alloy")
            bridge.send(request(2, "ping"))
            #expect(try #require(await bridge.line())["id"]?.intValue == 2)
            bridge.send(request(3, "tools/list"))
            let list = try #require(await bridge.line())
            #expect(list["id"]?.intValue == 3)
            #expect(list["result"]?["tools"]?.arrayValue?.isEmpty == true)
            bridge.send(request(4, "tools/call", .object(["name": .string("notes_read"), "arguments": .object([:])])))
            let call = try #require(await bridge.line())
            #expect(call["id"]?.intValue == 4)
            #expect(call["result"]?["isError"]?.boolValue == true)
            #expect(call["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue == disconnected)
            #expect(rig.calls.withLock { $0 }.isEmpty)
        }
    }

    @Test func toolsListCachedWhileDetached() async throws {
        try await withRig { rig in
            rig.mcpAnswer.withLock { $0 = { params in
                .success(.object(["reply": .object(["jsonrpc": .string("2.0"), "id": params["message"]?["id"] ?? .null,
                    "result": .object(["tools": .array([.object(["name": .string("notes_lookup")]), .object(["name": .string("send_message")])])])])]))
            } }
            let bridge = try rig.mcp()
            bridge.send(request(1, "tools/list"))
            #expect(try #require(await bridge.line())["result"]?["tools"]?.arrayValue?.count == 2)
            await rig.detach()
            let forwarded = rig.calls.withLock { $0.count }
            bridge.send(request(2, "tools/list"))
            let cached = try #require(await bridge.line())
            #expect(cached["id"]?.intValue == 2, "the cached answer carries the new request's id")
            #expect(cached["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["notes_lookup", "send_message"])
            #expect(rig.calls.withLock { $0.count } == forwarded)
        }
    }

    /// D3: a laptop that is attached but at its request limit is asked again before the agent is told the laptop is gone.
    @Test func aBusyLaptopIsRetriedBeforeTheDetachedAnswer() async throws {
        try await withRig { rig in
            let busyLeft = Locked(2)
            rig.mcpAnswer.withLock { $0 = { params in
                if busyLeft.withLock({ n -> Bool in defer { n -= 1 }; return n > 0 }) {
                    return .failure(JSONRPCError(code: HostRPC.ErrorCode.clientBusy.rawValue, message: "busy"))
                }
                let id = params["message"]?["id"] ?? .null
                return .success(.object(["reply": .object(["jsonrpc": .string("2.0"), "id": id,
                    "result": .object(["content": .array([.object(["type": .string("text"), "text": .string("found")])]), "isError": .bool(false)])])]))
            } }
            let bridge = try rig.mcp()
            bridge.send(request(1, "tools/call", .object(["name": .string("notes_read")])))
            let call = try #require(await bridge.line())
            #expect(call["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue == "found")
            #expect(rig.calls.withLock { $0 }.filter { $0.method == "mcp.call" }.count == 3)
        }
    }

    @Test func ownerErrorsFallBackToTheDetachedAnswers() async throws {
        try await withRig { rig in
            rig.mcpAnswer.withLock { $0 = { _ in .failure(JSONRPCError(code: HostRPC.ErrorCode.clientUnavailable.rawValue, message: "reconnecting")) } }
            let bridge = try rig.mcp()
            bridge.send(request(1, "tools/call", .object(["name": .string("notes_read")])))
            let call = try #require(await bridge.line())
            #expect(call["result"]?["isError"]?.boolValue == true)
            #expect(call["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue == disconnected)
            bridge.send(request(2, "tools/list"))
            #expect(try #require(await bridge.line())["result"]?["tools"]?.arrayValue?.isEmpty == true)
        }
    }

    @Test func bridgeEndsWhenTheDaemonClosesFirst() async throws {
        try await withRig { rig in
            let bridge = try rig.mcp()
            bridge.send(request(1, "ping"))
            #expect(await bridge.line() != nil)
            let stopped = ContinuousClock.now
            rig.daemon.shutdown()
            #expect(bridge.waitExit(seconds: 5) == 1)
            #expect(stopped.duration(to: .now) < .seconds(5))
        }
    }

    @Test func lineLongerThanTheCapDropsTheConnectionWithoutForwarding() async throws {
        try await withRig { rig in
            let bridge = try rig.mcp()
            bridge.send(request(1, "ping"))
            #expect(await bridge.line() != nil)
            let before = rig.calls.withLock { $0.count }
            // One line past the cap, never terminated before the daemon gives up. It begins as a valid request (a call that would
            // reach the laptop), so a forward of the partial line would show.
            bridge.write(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"x","arguments":{"text":""#)
            let chunk = String(repeating: "a", count: 256 * 1024)
            Task.detached { for _ in 0 ..< (ToolService.maxLine / chunk.utf8.count + 3) { bridge.write(chunk) } }
            #expect(bridge.waitExit(seconds: 10) == 1, "the connection was not dropped")
            #expect(rig.calls.withLock { $0.count } == before, "a partial line was forwarded")
            #expect(!bridge.output.contains("aaaa"))
        }
    }

    /// M1: the agent's stdin ends in the middle of a line: the half request is not forwarded, and the bridge ends cleanly (its stdin closed).
    @Test func stdinClosingMidLineForwardsNothingAndEndsTheBridge() async throws {
        try await withRig { rig in
            let bridge = try rig.mcp()
            bridge.send(request(1, "ping"))
            #expect(await bridge.line() != nil)
            let before = rig.calls.withLock { $0.count }
            bridge.write(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"x""#)  // no closing brace, no newline
            bridge.closeInput()
            #expect(bridge.waitExit(seconds: 10) == 0, "the bridge did not end when its stdin did")
            #expect(rig.calls.withLock { $0.count } == before, "a half line was forwarded")
        }
    }

    @Test func hookAnswersWithinDeadlineAndEmptyWhenDetached() async throws {
        try await withRig { rig in
            let answer: JSONValue = .object(["hookSpecificOutput": .object(["hookEventName": .string("PreToolUse"),
                                                                            "additionalContext": .string("heads up")])])
            rig.hookAnswer.withLock { $0 = { _ in .success(.object(["reply": answer])) } }
            let quick = try rig.hook(hookBody)
            #expect(quick.waitExit() == 0)
            #expect(try #require(await quick.line(seconds: 1)) == answer)
            let asked = try #require(rig.calls.withLock { $0 }.first { $0.method == "hook.call" })
            #expect(asked.params["event"]?.stringValue == "PreToolUse")
            #expect(asked.params["body"]?["tool_name"]?.stringValue == "Edit")
            #expect(asked.params["sessionID"]?.stringValue?.lowercased() == rig.session.uuidString.lowercased())

            // A laptop that does not answer in time: `{}` within the hook deadline, exit 0.
            rig.hookAnswer.withLock { $0 = { _ in try? await Task.sleep(for: .seconds(4)); return .success(.object(["reply": answer])) } }
            let slow = try rig.hook(hookBody)
            #expect(slow.waitExit() == 0)
            #expect(try #require(await slow.line(seconds: 1)) == .object([:]))
            let took = slow.started.duration(to: .now)
            #expect(took < .milliseconds(1_900), "the hook answered after \(took)")

            // Detached, or the laptop failing: `{}`.
            rig.hookAnswer.withLock { $0 = { _ in .failure(JSONRPCError(code: -1, message: "no")) } }
            let failing = try rig.hook(hookBody)
            #expect(failing.waitExit() == 0)
            #expect(try #require(await failing.line(seconds: 1)) == .object([:]))
            await rig.detach()
            let detached = try rig.hook(hookBody)
            #expect(detached.waitExit() == 0)
            #expect(try #require(await detached.line(seconds: 1)) == .object([:]))
        }
    }

    @Test func hookNeverFailsTheCLI() async throws {
        try await withRig { rig in
            // Not JSON, an unknown session, and no body at all: always `{}` and exit 0.
            for p in [try rig.hook("not json"), try rig.hook(hookBody, session: UUID()), try rig.hook("")] {
                #expect(p.waitExit() == 0)
                #expect(try #require(await p.line(seconds: 1)) == .object([:]))
            }
            // No daemon at all (another home): still `{}`.
            var env = rig.env
            env["ALLOY_HOST_HOME"] = TempDir("tool-nohome").url.path
            let lonely = try ToolProcess(["hook", "--session", UUID().uuidString.lowercased()], env: env)
            lonely.write(hookBody)
            lonely.closeInput()
            #expect(lonely.waitExit() == 0)
            #expect(try #require(await lonely.line(seconds: 1)) == .object([:]))
        }
    }

    @Test func wrongTokenIsDropped() async throws {
        try await withRig { rig in
            let good = rig.token
            #expect(good.count == 64)
            let wrong = String(good.reversed()) == good ? String(repeating: "0", count: 64) : String(good.reversed())
            let id = rig.session.uuidString.lowercased()
            func hello(_ tool: String, _ session: String, _ token: String) -> String {
                #"{"tool":"\#(tool)","session":"\#(session)","token":"\#(token)"}"# + "\n"
            }
            let attempts = [
                hello("mcp", id, wrong), hello("mcp", id, String(good.dropLast())), hello("mcp", id, ""),
                // The real token plus a multiple of 256 bytes must not pass (a length difference is never dropped).
                hello("mcp", id, good + String(repeating: "0", count: 256)), hello("mcp", id, good + String(repeating: "0", count: 512)),
                hello("hook", id, good + String(repeating: "0", count: 256)),
                hello("mcp", UUID().uuidString.lowercased(), good), hello("hook", id, wrong),
                hello("other", id, good), #"{"tool":"mcp"}"# + "\n", #"{"tool":5}"# + "\n",
            ]
            for attempt in attempts {
                let reply = try await rawExchange(rig, attempt + request(1, "ping").jsonLine)
                #expect(reply.isEmpty, "answered \(reply.count) bytes to \(attempt.prefix(40))")
            }
            // The daemon is still up and the right token works at the socket level.
            let ok = try await rawExchange(rig, hello("mcp", id, good) + request(9, "ping").jsonLine, stopAfterLine: true)
            #expect(String(decoding: ok, as: UTF8.self).contains("\"id\":9"))
        }
    }

    @Test func tokenNeverInArgvEnvOrLogs() async throws {
        try await withRig { rig in
            let token = rig.token
            #expect(token.count == 64)
            let bridge = try rig.mcp()
            bridge.send(request(1, "ping"))
            _ = await bridge.line()
            let hook = try rig.hook(hookBody)
            #expect(hook.waitExit() == 0)
            // The bridge's command line, its environment (as given and as `ps` shows it), and the daemon's.
            #expect(!rig.env.values.contains { $0.contains(token) })
            let ps = try psOutput(commandAndEnvironment(of: bridge.pid))
            #expect(!ps.isEmpty && !ps.contains(token))
            let daemonPS = try psOutput(commandAndEnvironment(of: rig.daemon.pid))
            #expect(!daemonPS.isEmpty && !daemonPS.contains(token))
            // The agent (the fake claude) too: argv and environment, as `ps` shows them and as it dumped them.
            // The fake agent writes its dump as it starts, which can land after the bridge's first answer on a busy Mac: wait for it.
            let dumpText = { (try? String(contentsOf: rig.scratch.file("dump"), encoding: .utf8)) ?? "" }
            #expect(await eventually(15) { dumpText().hasPrefix("pid=") })
            let dump = dumpText()
            let agentPID = try #require(dump.split(separator: "\n").first.flatMap { Int32($0.dropFirst("pid=".count)) })
            let agentPS = try psOutput(commandAndEnvironment(of: agentPID))
            #expect(!agentPS.isEmpty && !agentPS.contains(token) && !dump.contains(token))
            #expect(!bridge.output.contains(token))
            #if canImport(OSLog)  // the unified log is macOS-only
            // The daemon's log: opened and refused connections are logged, never the token.
            let log = try RemoteLoggingTests.logShow(pid: rig.daemon.pid)
            #expect(!log.contains(token))
            #expect(!log.contains(rig.daemon.home.path), "the home path must not be logged")
            #endif
        }
    }

    /// Writes `text` to a fresh connection and returns what the daemon sends back until it closes (or, with `stopAfterLine`,
    /// until the first line). Fails when the daemon neither answers nor closes within a few seconds.
    private func rawExchange(_ rig: Rig, _ text: String, stopAfterLine: Bool = false) async throws -> Data {
        var fd: Int32?
        for _ in 0 ..< 100 where fd == nil {
            fd = try UnixSocket.connect(rig.daemon.fixture.socketURL)
            if fd == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let socket = try #require(fd)
        defer { close(socket) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        try? fdWriteAll(socket, Data(text.utf8))
        var all = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(socket, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n < 0 { Issue.record("the daemon neither answered nor closed (errno \(errno))"); return all }
            if n == 0 { return all }
            all.append(contentsOf: chunk[0 ..< n])
            if stopAfterLine, all.contains(0x0A) { return all }
        }
    }
}

private extension JSONValue {
    var jsonLine: String { String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self) + "\n" }
}

/// `ps` arguments that print a process's command line followed by its environment: macOS's `-E`; procps (Linux) has no `-E`, its
/// BSD-style `e` modifier does the same.
private func commandAndEnvironment(of pid: Int32) -> [String] {
    #if canImport(Darwin)
    ["-ww", "-E", "-o", "command=", "-p", "\(pid)"]
    #else
    ["ewwo", "command=", "-p", "\(pid)"]
    #endif
}

private func psOutput(_ args: [String]) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}
