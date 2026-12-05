@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// A transport that would run its agent on this Mac; it must never be started for a remote project.
private actor LocalLikeTransport: LocalProcessTransport {
    private(set) var started = 0
    func start() async throws -> AsyncStream<ProcessEvent> { started += 1; return AsyncStream { $0.finish() } }
    func send(_ message: OutboundMessage) async throws {}
    func terminate() async {}
}

private final class Made: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [LocalLikeTransport] = []
    func make() -> LocalLikeTransport { let t = LocalLikeTransport(); lock.withLock { items.append(t) }; return t }
    var all: [LocalLikeTransport] { lock.withLock { items } }
}

@MainActor @Suite struct HostAgentsRefusalTests {
    private func rig(host: any ProjectHost, root: URL, support: TempDir, made: Made, agent: AgentDefinition) -> Workspace {
        return Workspace(projectRoot: root, appSupport: support.url, settings: AlloySettings(), host: host,
                         locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                         makeTransport: { _ in made.make() }, makeACPTransport: { _ in made.make() },
                         agentDefinitions: { [agent] }, home: root.appendingPathComponent("home"))
    }

    private func agent(_ v: URL, _ r: URL) throws -> AgentDefinition {
        try FileManager.default.createDirectory(at: r.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let exe = r.appendingPathComponent("bin/fake-agent")
        try "#!/bin/sh\n".write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        return AgentDefinition(id: "fake", name: "Fake", command: v.appendingPathComponent("bin/fake-agent").path, args: ["acp"])
    }

    @Test func remoteProjectRefusesLocalClaudeAndAgentTransports() async throws {
        let (host, v, r) = TranslatingHost.make()
        let made = Made()
        let support = TempDir("alloy-refusal")
        defer { withExtendedLifetime(support) {} }   // lives as long as the test
        let ws = rig(host: host, root: v, support: support, made: made, agent: try agent(v, r))
        let claude = await ws.newSession(name: "C")
        await ws.send("hello", to: claude.id)
        let acp = await ws.newSession(name: "A", backend: .acp(agentID: "fake"))
        for s in [claude, acp] {
            guard case .failedToLaunch(let why) = s.status else { Issue.record("status \(s.status)"); continue }
            #expect(why.contains("Agents aren't available for remote projects yet"))
        }
        for t in made.all { #expect(await t.started == 0) }
    }
}
