@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// Agents, ACP files, the ACP history and the Claude transcript through a host whose paths never exist locally.
@MainActor @Suite struct HostAgentsTests {
    final class ACPRig: @unchecked Sendable {
        private let lock = NSLock()
        private var _transports: [ScriptedTransport] = []
        private var _configs: [ACPLaunchConfiguration] = []
        var transports: [ScriptedTransport] { lock.withLock { _transports } }
        var configs: [ACPLaunchConfiguration] { lock.withLock { _configs } }
        var factory: ACPTransportFactory {
            { [self] c in let t = ScriptedTransport(); lock.withLock { _transports.append(t); _configs.append(c) }; return t }
        }
    }

    @MainActor final class Rig {
        let ws: Workspace
        let host: TranslatingHost
        let v: URL, r: URL
        let acp = ACPRig()
        let transports = ScriptedTransports()
        let support = TempDir("alloy-hostagents")
        var vHome: URL { v.appendingPathComponent("home") }
        init() {
            let (host, v, r) = TranslatingHost.make()
            self.host = host; self.v = v; self.r = r
            // The agent's executable exists on the host only.
            let bin = r.appendingPathComponent("bin")
            try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let exe = bin.appendingPathComponent("fake-agent")
            try? "#!/bin/sh\n".write(to: exe, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
            let agent = AgentDefinition(id: "fake", name: "Fake", command: v.appendingPathComponent("bin/fake-agent").path, args: ["acp"])
            let bag = transports, acp = acp
            ws = Workspace(projectRoot: v, appSupport: support.url, settings: AlloySettings(), host: host,
                           locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                           makeTransport: { _ in bag.make() }, makeACPTransport: acp.factory,
                           agentDefinitions: { [agent] }, home: v.appendingPathComponent("home"))
        }
        func real(_ name: String) -> String? { try? String(contentsOf: r.appendingPathComponent(name), encoding: .utf8) }
        func put(_ name: String, _ text: String) throws {
            let u = r.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: u, atomically: true, encoding: .utf8)
        }
        func start(_ name: String) async -> (session: Session, files: any ACPFileHandling) {
            let s = await ws.newSession(name: name, backend: .acp(agentID: "fake"))
            let i = acp.transports.count - 1
            await acp.transports[i].emit(.systemInit(SystemInit(model: "", permissionMode: "", sessionID: "ses_\(i)", tools: [], slashCommands: [])))
            await waitUntil("idle") { s.status == .idle }
            return (s, acp.configs[i].fileService!)
        }
        func pendingPermission(_ s: Session) -> PermissionBlock? {
            for case .permission(let p) in s.transcript.blocks where p.state == .pending { return p }
            return nil
        }
    }

    @Test func acpReadServesDiskThroughHost() async throws {
        let rig = Rig()
        try rig.put("a.txt", "one\ntwo\n")
        let a = await rig.start("A")
        #expect(try await a.files.readTextFile(path: "a.txt", line: nil, limit: nil) == "one\ntwo\n")
        #expect(try await a.files.readTextFile(path: rig.v.appendingPathComponent("a.txt").path, line: 2, limit: 1) == "two\n")
        await #expect(throws: (any Error).self) { _ = try await a.files.readTextFile(path: "missing.txt", line: nil, limit: nil) }
    }

    @Test func acpReadPrefersOpenBuffer() async throws {
        let rig = Rig()
        try rig.put("a.txt", "one\ntwo\n")
        let a = await rig.start("A")
        await rig.ws.open("a.txt")
        let doc = try #require(rig.ws.document("a.txt"))
        _ = doc.buffer.replace(0..<3, with: "ONE")
        #expect(try await a.files.readTextFile(path: "a.txt", line: nil, limit: nil) == "ONE\ntwo\n")
        #expect(rig.real("a.txt") == "one\ntwo\n")
    }

    @Test func acpReadLandsInReadIndexThroughHost() async throws {
        let rig = Rig()
        try rig.put("a.txt", "one\ntwo\n")
        let a = await rig.start("A")
        _ = try await a.files.readTextFile(path: "a.txt", line: nil, limit: nil)
        #expect(rig.ws.readIndex.entries(of: a.session.id).count == 1)
    }

    @Test func acpWriteThroughHostRecordsLedger() async throws {
        let rig = Rig()
        try rig.put("a.txt", "one\n")
        let a = await rig.start("A")
        try await a.files.writeTextFile(path: "a.txt", content: "one\ntwo\n")
        try await a.files.writeTextFile(path: "sub/new.txt", content: "fresh\n")
        #expect(rig.real("a.txt") == "one\ntwo\n")
        #expect(rig.real("sub/new.txt") == "fresh\n")
        #expect(rig.ws.ledger.files["a.txt"]?.edits.map(\.author) == [.session(a.session.id)])
        #expect(rig.ws.ledger.files["sub/new.txt"] != nil)
    }

    @Test func acpProtectedPathStillAsks() async throws {
        let rig = Rig()
        try rig.put(".env", "SECRET=1\n")
        let a = await rig.start("A")
        let files = a.files
        let task = Task { @MainActor in try await files.writeTextFile(path: ".env", content: "SECRET=2\n") }
        await waitUntil("card") { rig.pendingPermission(a.session) != nil }
        let card = try #require(rig.pendingPermission(a.session))
        #expect(rig.real(".env") == "SECRET=1\n")
        await rig.ws.answerPermission(session: a.session.id, requestID: card.requestID, allow: true)
        try await task.value
        #expect(rig.real(".env") == "SECRET=2\n")
    }

    @Test func pathPolicyRejectsEscapeThroughSymlink() async throws {
        let rig = Rig()
        let outside = rig.r.deletingLastPathComponent().appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "x".write(to: outside.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: rig.r.appendingPathComponent("escape"), withDestinationURL: outside)
        try rig.put("real/h.txt", "h")
        try FileManager.default.createSymbolicLink(at: rig.r.appendingPathComponent("inner"),
                                                   withDestinationURL: rig.r.appendingPathComponent("real"))
        let fs = rig.host.fs
        let policy = await ACPPathPolicy.make(root: rig.v, fs: fs)
        // A link to a file that does not exist outside, and links that loop.
        try FileManager.default.createSymbolicLink(at: rig.r.appendingPathComponent("evil"),
                                                   withDestinationURL: outside.appendingPathComponent("missing.txt"))
        try FileManager.default.createSymbolicLink(at: rig.r.appendingPathComponent("loopA"), withDestinationURL: rig.r.appendingPathComponent("loopB"))
        try FileManager.default.createSymbolicLink(at: rig.r.appendingPathComponent("loopB"), withDestinationURL: rig.r.appendingPathComponent("loopA"))
        for path in ["escape/f.txt", "escape/new/g.txt", "../x", "/etc/hosts", "evil", "loopA", "loopB/x"] {
            let result = await policy.resolve(path, fs: fs)
            #expect((try? result.get()) == nil, "\(path) should be refused")
        }
        let ok = try await policy.resolve("inner/h.txt", fs: fs).get()
        #expect(policy.relative(ok) == "real/h.txt")
    }

    @Test func acpHistoryAppendsThroughHost() async throws {
        let rig = Rig()
        let id = UUID()
        // A directory on the host's virtual store (the workspace's own store is A7's); it exists nowhere on this disk.
        let dir = rig.v.deletingLastPathComponent().appendingPathComponent("store/acp-history-test")
        let history = ACPHistory(directory: dir, sessionID: id, fs: rig.host.fs, writable: nil)
        history.append(Data(#"{"type":"system","subtype":"alloy_notice","kind":"commandOutput","text":"a"}"#.utf8))
        history.append(Data(#"{"type":"system","subtype":"alloy_notice","kind":"commandOutput","text":"b"}"#.utf8))
        await history.flush()
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        let file = rig.r.deletingLastPathComponent().appendingPathComponent("store/acp-history-test").appendingPathComponent("\(id.uuidString.lowercased()).jsonl")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.split(separator: "\n").count == 2)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let lines = await history.read(fs: rig.host.fs)
        #expect(lines.count == 2)
    }

    @Test func claudeTranscriptReadThroughHost() async throws {
        let rig = Rig()
        let s = await rig.ws.newSession(name: "Alpha")
        await rig.transports.all[0].emit(.result(TurnResult(subtype: "success", isError: false, costUSD: 0, inputTokens: 0,
                                                              outputTokens: 0, sessionID: "s", terminalReason: nil)))
        await waitUntil("conversation") { s.hasConversation }
        let virtual = TranscriptFile.url(cliSessionID: s.cliSessionID, projectRoot: rig.v, home: rig.vHome)
        let real = URL(fileURLWithPath: virtual.path.replacingOccurrences(of: rig.v.path, with: rig.r.path))
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TranscriptFileTests.sample().write(to: real)
        // A window that restarts finds the store the first one wrote; its session writes run behind the sends (chained, off the main
        // actor), so they are waited for first. Without it the second workspace could read an older snapshot (no conversation yet, so no history to load).
        await rig.ws.settle()
        let (host, v, r) = (rig.host, rig.v, rig.r)
        _ = (v, r)
        let bag = ScriptedTransports()
        let ws2 = Workspace(projectRoot: rig.v, appSupport: rig.support.url, settings: AlloySettings(), host: host,
                            locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                            makeTransport: { _ in bag.make() }, home: rig.vHome)
        await ws2.restore()
        let restored = try #require(ws2.sessions.first { $0.id == s.id })
        await ws2.loadHistory(s.id)
        #expect(restored.transcript.blocks.contains { if case .user = $0 { true } else { false } })
        #expect(!restored.transcript.blocks.contains { if case .notice(_, .history, "No earlier history found") = $0 { true } else { false } })
    }
}
