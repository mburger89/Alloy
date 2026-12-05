@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// A transport that stands for a session on another host: not a `LocalProcessTransport`, `detach()` is not `terminate()`.
private actor RemoteLike: DetachingTransport {
    private(set) var started = 0, detached = 0, terminated = 0
    private var continuation: AsyncStream<ProcessEvent>.Continuation?
    func start() async throws -> AsyncStream<ProcessEvent> {
        started += 1
        let (stream, continuation) = AsyncStream<ProcessEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func send(_ message: OutboundMessage) async throws {}
    func terminate() async { terminated += 1; continuation?.finish() }
    func detach() async { detached += 1; continuation?.finish() }
}

private final class Made: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [RemoteLike] = [], configurations: [LaunchConfiguration] = [], acp: [ACPLaunchConfiguration] = []
    func make(_ c: LaunchConfiguration) -> RemoteLike { let t = RemoteLike(); lock.withLock { transports.append(t); configurations.append(c) }; return t }
    func make(_ c: ACPLaunchConfiguration) -> RemoteLike { let t = RemoteLike(); lock.withLock { transports.append(t); acp.append(c) }; return t }
    var all: [RemoteLike] { lock.withLock { transports } }
    var claude: [LaunchConfiguration] { lock.withLock { configurations } }
    var acps: [ACPLaunchConfiguration] { lock.withLock { acp } }
}

/// Counts every ask of the secret store: a session on another host asks none.
private final class SpyStore: AgentSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }
    private func hit() { lock.withLock { _calls += 1 } }
    func set(_ value: String, agent: String, variable: String) throws { hit() }
    func get(agent: String, variable: String) throws -> String? { hit(); return "hunter2" }
    func delete(agent: String, variable: String) throws { hit() }
    func deleteAll(agent: String) throws { hit() }
    func names(agent: String) throws -> [String] { hit(); return ["API_TOKEN"] }
}

/// The launch of an agent session for a project on another host (a `TranslatingHost` stands in for it): what the workspace asks of
/// the host, what it never does on this Mac, and what quitting and stopping do to the session.
@MainActor @Suite struct RemoteAgentLaunchTests {
    private struct Setup {
        let ws: Workspace, made: Made, support: TempDir, spy: SpyStore
    }

    private func setup(share: Bool = true, agent: Bool = false) throws -> Setup {
        let (host, v, r) = TranslatingHost.make()
        let made = Made(), support = TempDir("alloy-remote-launch"), spy = SpyStore()
        var settings = AlloySettings()
        settings.shareKnowledge = share
        var defs: [AgentDefinition] = []
        if agent {
            try FileManager.default.createDirectory(at: r.appendingPathComponent("bin"), withIntermediateDirectories: true)
            let exe = r.appendingPathComponent("bin/fake-agent")
            try "#!/bin/sh\n".write(to: exe, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
            defs = [AgentDefinition(id: "fake", name: "Fake", command: v.appendingPathComponent("bin/fake-agent").path, args: ["acp"],
                                    env: [EnvVar(name: "PLAIN_SETTING", value: "on")], secretNames: ["API_TOKEN"])]
        }
        let frozen = defs
        let ws = Workspace(projectRoot: v, appSupport: support.url, settings: settings, host: host,
                           locate: { _ in URL(fileURLWithPath: "/srv/bin/claude") },
                           makeTransport: { made.make($0) }, makeACPTransport: { made.make($0) },
                           agentDefinitions: { frozen }, agentSecrets: spy, home: r.appendingPathComponent("home"))
        return Setup(ws: ws, made: made, support: support, spy: spy)
    }

    @Test func claudeLaunchAsksTheHostForToolsAndWritesNothingHere() async throws {
        let s = try setup()
        defer { withExtendedLifetime(s.support) {} }
        let session = await s.ws.newSession(name: "C")
        let config = try #require(s.made.claude.first)
        // The host builds the launch files with its own token: only the request travels, and none of it is secret.
        #expect(config.alloyTools?.mcp == true && config.alloyTools?.hooks == true)
        #expect(config.alloyTools?.guidance?.isEmpty == false)
        #expect(config.mcpConfigArgument == nil && config.settingsArgument == nil)
        #expect(!config.allowedTools.isEmpty, "the Alloy tools are pre-approved as in a local launch")
        // Nothing on this Mac: no launch files, no token, no secret store asked.
        #expect(!FileManager.default.fileExists(atPath: s.ws.sessionLaunchFiles.root.path))
        #expect(s.ws.mcpTokens.isEmpty)
        #expect(s.spy.calls == 0)
        #expect(s.ws.remoteLaunchScopes[session.id] == [.shared])
    }

    @Test func aSessionWithoutSharingAsksForNoTools() async throws {
        let s = try setup(share: false)
        defer { withExtendedLifetime(s.support) {} }
        let session = await s.ws.newSession(name: "C")
        let config = try #require(s.made.claude.first)
        #expect(config.alloyTools == nil)
        #expect(s.ws.remoteLaunchScopes[session.id] == nil)
    }

    @Test func acpLaunchNeverReadsTheKeychainAndSendsOnlyPlainVariables() async throws {
        let s = try setup(agent: true)
        defer { withExtendedLifetime(s.support) {} }
        let session = await s.ws.newSession(name: "A", backend: .acp(agentID: "fake"))
        let config = try #require(s.made.acps.first)
        #expect(s.spy.calls == 0, "no Keychain read for a session on another host")
        #expect(config.env == ["PLAIN_SETTING": "on"])
        #expect(config.mcp == nil && config.alloyTools?.mcp == true)
        let remote = RemoteACPLaunch(config)
        #expect(remote.env == ["PLAIN_SETTING": "on"])
        #expect(s.ws.mcpTokens.isEmpty && s.ws.remoteLaunchScopes[session.id] == [.shared])
    }

    @Test func remoteToolCallUsesTheScopesTheSessionLaunchedWith() async throws {
        let s = try setup()
        defer { withExtendedLifetime(s.support) {} }
        let session = await s.ws.newSession(name: "C")
        let list: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/list")])
        func names() async -> [String] {
            (await s.ws.remoteToolCall(session: session.id, message: list))?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
        }
        #expect(await names().contains("notes_lookup"))
        // A scope that is not the session's changes nothing.
        await s.ws.revokePluginScope("nothing")
        #expect(await names().contains("notes_lookup"))
        // Sharing is turned off while the session runs: it keeps the tools it started with, as a local session's token does.
        var off = s.ws.settings
        off.shareKnowledge = false
        try s.ws.updateSettings(off)
        #expect(await names().contains("notes_lookup"))
        // A session that is over has none.
        await s.ws.stop(session.id)
        #expect(await names().isEmpty)
    }

    /// M1: a plugin's scope in a session's frozen scopes: a session that launched with only that scope sees none of the shared tools, and
    /// revoking the plugin's scope removes it from the session's scopes and leaves the others (as a local session's token does).
    @Test func remoteToolCallHonoursAPluginScopeAndItsRevocation() async throws {
        let s = try setup()
        defer { withExtendedLifetime(s.support) {} }
        let session = await s.ws.newSession(name: "P")
        let list: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/list")])
        func names() async -> [String] {
            (await s.ws.remoteToolCall(session: session.id, message: list))?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
        }
        s.ws.remoteLaunchScopes[session.id] = [.plugin("a")]
        #expect(!(await names().contains("notes_lookup")), "a plugin's scope alone granted the shared tools")
        s.ws.remoteLaunchScopes[session.id] = [.shared, .plugin("a")]
        #expect(await names().contains("notes_lookup"))
        await s.ws.revokePluginScope("a")
        #expect(s.ws.remoteLaunchScopes[session.id] == [.shared], "\(String(describing: s.ws.remoteLaunchScopes[session.id]))")
        #expect(await names().contains("notes_lookup"))
    }

    @Test func quittingDetachesAndAnExplicitStopTerminates() async throws {
        let s = try setup()
        defer { withExtendedLifetime(s.support) {} }
        let kept = await s.ws.newSession(name: "Kept")
        let stopped = await s.ws.newSession(name: "Stopped")
        #expect(s.made.all.count == 2)
        await s.ws.stop(stopped.id)
        await s.ws.stopAll()
        let (a, b) = (s.made.all[0], s.made.all[1])
        // Quit: the first session's transport was detached, never terminated. The explicit stop terminated the second.
        let (aDetached, aTerminated) = (await a.detached, await a.terminated)
        let (bDetached, bTerminated) = (await b.detached, await b.terminated)
        #expect(aDetached == 1 && aTerminated == 0)
        #expect(bTerminated == 1 && bDetached == 0)
        _ = kept
    }

    @Test func aSessionNotRunningThereStaysDormantWhenAttached() async throws {
        let s = try setup()
        defer { withExtendedLifetime(s.support) {} }
        // A restored session whose agent is gone: the transport cannot start, and the session is left as it was.
        struct Gone: Error {}
        final class Missing: DetachingTransport, @unchecked Sendable {
            func start() async throws -> AsyncStream<ProcessEvent> { throw Gone() }
            func send(_ message: OutboundMessage) async throws {}
            func terminate() async {}
            func detach() async {}
        }
        let session = await s.ws.newSession(name: "C")
        await s.ws.stop(session.id)
        session.status = .dormant
        await s.ws.attachRemoteSession(session.id, transport: Missing())
        #expect(session.status == .dormant)
    }
}
