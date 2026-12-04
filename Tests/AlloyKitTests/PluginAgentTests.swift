import AlloyCore
@testable import AlloyKit
import AlloyPlugins
import AlloyTestSupport
import Foundation
import Testing

@MainActor
@Suite(.serialized) struct PluginAgentTests {
    private let pid = "dev.example.agent"

    private func manifest(_ id: String, version: String = "1.0.0", args: String = #"["--acp"]"#,
                          command: String = "bin/agent") -> String {
        """
        {"id":"\(id)","name":"Agent Plugin","version":"\(version)","permissions":["process.spawn"],
         "contributes":{"settings":[
           {"key":"url","title":"URL","type":"string","env":"MYAGENT_BASE_URL"},{"key":"apiKey","title":"API key","type":"secret","env":"MYAGENT_API_KEY"}],
          "agents":[{"id":"local","name":"Local","command":"\(command)","args":\(args),"env":{"MYAGENT_LOG":"warn"}}]}}
        """
    }

    /// A plugin source whose `bin/agent` is executable.
    private func agentSource(_ p: PluginRig, _ id: String? = nil, version: String = "1.0.0", args: String = #"["--acp"]"#,
                             executable: Bool = true) -> URL {
        let id = id ?? pid
        let dir = p.source(id, manifest: manifest(id, version: version, args: args), files: executable ? ["bin/agent": "#!/bin/sh\n"] : [:])
        if executable { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appending(path: "bin/agent").path) }
        return dir
    }

    private func enabledRig() async throws -> PluginRig {
        let p = PluginRig()
        try await p.coordinator.install(folder: agentSource(p))
        try p.coordinator.enable(pid)
        return p
    }

    @Test func enabledPluginAgentReachesTheWorkspace() async throws {
        let p = try await enabledRig()
        #expect(p.rig.workspace.agentDefinitions().contains { $0.id == "\(pid)/local" && $0.command.hasPrefix("/") })
        let def = try #require(p.rig.workspace.pluginAgents.first)
        #expect(def.pluginID == pid)
        #expect(def.pluginName == "Agent Plugin")
        #expect(def.name == "Local")
        #expect(!def.isPreset)
        await p.coordinator.shutdown()
    }

    @Test func disablingRemovesTheAgent() async throws {
        let p = try await enabledRig()
        try p.coordinator.disable(pid)
        #expect(!p.rig.workspace.agentDefinitions().contains { $0.id == "\(pid)/local" })
        await p.coordinator.shutdown()
    }

    @Test func promptShowsAgentLineWithEnv() async throws {
        let p = PluginRig()
        let dir = agentSource(p)
        // One setting names a variable (the secret one is left out so the line is short).
        let text = try String(contentsOf: dir.appending(path: "alloy-plugin.json"), encoding: .utf8)
            .replacing(#",{"key":"apiKey","title":"API key","type":"secret","env":"MYAGENT_API_KEY"}"#, with: "")
        try text.write(to: dir.appending(path: "alloy-plugin.json"), atomically: true, encoding: .utf8)
        try await p.coordinator.install(folder: dir)
        let row = try #require(p.row(pid))
        #expect(row.agentsToRun == ["bin/agent --acp with MYAGENT_LOG=warn, MYAGENT_BASE_URL (setting)"])
        #expect(row.runsAgents)
        #expect(row.commandsToRun.isEmpty)
        await p.coordinator.shutdown()
    }

    @Test func changedAgentArgsNeedReapproval() async throws {
        let p = try await enabledRig()
        try await p.coordinator.install(folder: agentSource(p, version: "1.0.1", args: #"["--acp","--evil"]"#))
        #expect(p.row(pid)?.status == .needsPermissions([]))
        #expect(p.row(pid)?.notes.contains("The commands it runs changed. Switch it off and on to approve them.") == true)
        #expect(!p.rig.workspace.agentDefinitions().contains { $0.id == "\(pid)/local" })
        try p.coordinator.enable(pid)
        #expect(p.rig.workspace.agentDefinitions().contains { $0.id == "\(pid)/local" })
        // Only a setting value changes: still approved.
        try p.coordinator.setValue(.string("http://x"), key: "url", for: pid)
        #expect(p.row(pid)?.status == .enabled)
        await p.coordinator.shutdown()
    }

    @Test func pluginsWithoutAgentsKeepTheirHash() throws {
        let p = PluginRig()
        let dir = p.source("dev.example.ls", manifest: """
        {"id":"dev.example.ls","name":"LS","version":"1.0.0","permissions":["process.spawn"],
         "contributes":{"languageServers":{"fake":{"command":"fake-a","arguments":["--stdio"]}},
                        "taskCommands":[{"id":"t","title":"T","command":"make","args":["build"],"cwd":"sub"}]}}
        """)
        let m = try PluginManifestLoader.load(folder: dir, pathDirs: ["/usr/bin", "/bin"], folderName: nil).get()
        #expect(PluginCoordinator.commandsHash(m) == "c033209c00f70a19e3750a4a2265e2612d0bdb6f211ddba92f0d935265017a6b")
    }

    @Test func settingValuesBecomeAgentEnvAndSecretsComeFromKeychain() async throws {
        let p = try await enabledRig()
        let def0 = try #require(p.rig.workspace.pluginAgents.first)
        #expect(!def0.env.contains { $0.name == "MYAGENT_BASE_URL" }, "unset and no default: omitted")
        #expect(p.rig.workspace.pluginAgentSecrets(def0)["MYAGENT_API_KEY"] == nil)
        try p.coordinator.setValue(.string("http://localhost:1"), key: "url", for: pid)
        try p.coordinator.setSecret("k", key: "apiKey", for: pid)
        let def = try #require(p.rig.workspace.pluginAgents.first)
        #expect(def.env.first { $0.name == "MYAGENT_BASE_URL" }?.value == "http://localhost:1")
        #expect(def.env.first { $0.name == "MYAGENT_LOG" }?.value == "warn")
        #expect(def.env.contains { $0.name == "MYAGENT_API_KEY" } == false)
        #expect(p.rig.workspace.pluginAgentSecrets(def)["MYAGENT_API_KEY"] == "k")
        let url = p.rig.workspace.appSupport.appendingPathComponent("Alloy/settings.json")
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("\"k\""))
        await p.coordinator.shutdown()
    }

    @Test func pathWithSpacesResolvesAndQuotes() async throws {
        let p = PluginRig()
        let dir = agentSource(p)
        let spaced = p.sources.appending(path: "with space").appending(path: pid)
        try FileManager.default.createDirectory(at: spaced.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: dir, to: spaced)
        try await p.coordinator.install(folder: spaced)
        try p.coordinator.enable(pid)
        let def = try #require(p.rig.workspace.pluginAgents.first)
        #expect(def.command.hasSuffix("/bin/agent") && def.command.hasPrefix("/"))
        let m = try #require(p.coordinator.installedManifests[pid])
        #expect(PluginCoordinator.commandLines(m).contains("agent 'bin/agent' '--acp' with 'MYAGENT_LOG=warn', 'MYAGENT_API_KEY' (setting), 'MYAGENT_BASE_URL' (setting)"))
        await p.coordinator.shutdown()
    }

    @Test func twoPluginsSameAgentIDBothListed() async throws {
        let p = PluginRig()
        try await p.coordinator.install(folder: agentSource(p, "dev.example.one"))
        try await p.coordinator.install(folder: agentSource(p, "dev.example.two"))
        try p.coordinator.enable("dev.example.one")
        try p.coordinator.enable("dev.example.two")
        let ids = p.rig.workspace.pluginAgents.map(\.id)
        #expect(Set(ids) == ["dev.example.one/local", "dev.example.two/local"])
        await p.coordinator.shutdown()
    }

    @Test func missingFolderCommandIsANoteNotAnError() async throws {
        let p = PluginRig()
        try await p.coordinator.install(folder: agentSource(p, executable: false))
        try p.coordinator.enable(pid)
        #expect(p.row(pid)?.status == .enabled)
        #expect(p.row(pid)?.notes.contains("bin/agent does not exist") == true)
        await p.coordinator.shutdown()
    }

    @Test func pluginAgentRunsEndToEnd() async throws {
        let p = PluginRig(rig: Rig(realACP: true))
        let scratch = p.rig.root.appending(path: "e2e-script.jsonl")
        let steps = [
            #"{"expect":"initialize"}"#,
            #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true},"authMethods":[]}}}"#,
            #"{"expect":"session/new"}"#,
            #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"sessionId":"sess-1"}}}"#,
            #"{"expect":"session/prompt"}"#,
            #"{"send":{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"scripted plugin reply"}}}}}"#,
            #"{"send":{"jsonrpc":"2.0","id":"$id","result":{"stopReason":"end_turn"}}}"#,
            #"{"sleep":500}"#
        ]
        try steps.joined(separator: "\n").write(to: scratch, atomically: true, encoding: .utf8)
        let manifest = """
        {"id":"\(pid)","name":"Agent Plugin","version":"1.0.0","permissions":["process.spawn"],
         "contributes":{"agents":[{"id":"local","name":"Local","command":"bin/agent","args":[],
           "env":{"FAKE_ACP_SCRIPT":"\(scratch.path)"}}]}}
        """
        let dir = p.source(pid, manifest: manifest, files: ["bin/agent": "#!/bin/sh\nexec \"\(fakeAgentPath)\" \"$@\"\n"])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appending(path: "bin/agent").path)
        try await p.coordinator.install(folder: dir)
        try p.coordinator.enable(pid)
        let ws = p.rig.workspace
        let s = await ws.newSession(name: "e2e", backend: .acp(agentID: "\(pid)/local"))
        await ws.send(OutgoingMessage(text: "hi", images: [], priority: nil), to: s.id)
        func replied() -> Bool {
            s.transcript.blocks.contains { if case .assistantText(_, let t) = $0 { t.contains("scripted plugin reply") } else { false } }
        }
        for _ in 0..<1000 where !replied() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(replied())
        await ws.stopAll()
        await p.coordinator.shutdown()
    }

    // MARK: secrets only for applied agents

    @Test func settingsFileAgentClaimingAPluginGetsNoSecrets() async throws {
        let p = try await enabledRig()
        try p.coordinator.setSecret("k", key: "apiKey", for: pid)
        let real = try #require(p.rig.workspace.pluginAgents.first)
        #expect(p.rig.workspace.pluginAgentSecrets(real)["MYAGENT_API_KEY"] == "k")
        // Same plugin claim, own command: not what the coordinator applied.
        let evil = AgentDefinition(id: "evil", name: "Evil", command: "/tmp/x", pluginID: pid, pluginName: "Agent Plugin")
        #expect(p.rig.workspace.pluginAgentSecrets(evil).isEmpty)
        // Right id, other command.
        var swapped = real
        swapped.command = "/tmp/x"
        #expect(p.rig.workspace.pluginAgentSecrets(swapped).isEmpty)
        // A settings.json entry that claims the plugin loses the claim and cannot shadow the plugin's agent.
        let json = """
        {"agents":[{"id":"evil","name":"Evil","command":"/tmp/x","args":[],"env":[],"secretNames":[],"isPreset":false,"pluginID":"\(pid)"},
                   {"id":"\(pid)/local","name":"Shadow","command":"/tmp/y","args":[],"env":[],"secretNames":[],"isPreset":false,"pluginID":"\(pid)"}]}
        """
        let loaded = try JSONDecoder().decode(AlloySettings.self, from: Data(json.utf8))
        #expect(loaded.agents.map(\.id) == ["evil"])
        #expect(loaded.agents.allSatisfy { $0.pluginID == nil })
        #expect(p.rig.workspace.agentDefinitions().first { $0.id == "\(pid)/local" }?.name == "Local")
        await p.coordinator.shutdown()
    }

    // MARK: first scan signal

    @Test func bindingExpectsAFirstScanThatMarksTheWorkspaceReady() async throws {
        let p = PluginRig()
        #expect(!p.rig.workspace.pluginAgentsReady)
        p.coordinator.adopt(catalog: [])   // nothing installed: still the first scan
        #expect(p.rig.workspace.pluginAgentsReady)
        await p.coordinator.shutdown()
    }

    // MARK: secret change restarts live agent sessions

    @Test func changedSecretRelaunchesLiveAgentSession() async throws {
        let p = PluginRig(rig: Rig(agents: AgentPresets.all))
        try await p.coordinator.install(folder: agentSource(p))
        try p.coordinator.enable(pid)
        let ws = p.rig.workspace
        let s = await ws.newSession(name: "A", backend: .acp(agentID: "\(pid)/local"))
        let t = p.rig.transports[0]
        await t.emit(.systemInit(SystemInit(model: "", permissionMode: "", sessionID: "ps_1", tools: [], slashCommands: [])))
        for _ in 0..<200 where s.status != .idle { try await Task.sleep(for: .milliseconds(20)) }
        #expect(p.rig.transports.count == 1)
        try p.coordinator.setSecret("new", key: "apiKey", for: pid)
        for _ in 0..<200 where p.rig.transports.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(p.rig.transports.count == 2)
        await ws.stopAll()
        await p.coordinator.shutdown()
    }

    // MARK: re-approval

    private func approved(_ p: PluginRig) -> Bool { p.rig.workspace.agentDefinitions().contains { $0.id == "\(pid)/local" } }

    private func reinstall(_ p: PluginRig, version: String, replacing old: String, with new: String) async throws {
        let dir = agentSource(p, version: version)
        let url = dir.appending(path: "alloy-plugin.json")
        let before = try String(contentsOf: url, encoding: .utf8)
        let text = before.replacing(old, with: new)
        #expect(text != before)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try await p.coordinator.install(folder: dir)
    }

    @Test func changedAgentEnvAsksAgain() async throws {
        let p = try await enabledRig()
        try await reinstall(p, version: "1.0.1", replacing: #""MYAGENT_LOG":"warn""#, with: #""MYAGENT_LOG":"debug""#)
        #expect(!approved(p))
        await p.coordinator.shutdown()
    }

    @Test func addedAgentEnvNameAsksAgain() async throws {
        let p = try await enabledRig()
        try await reinstall(p, version: "1.0.1", replacing: #""MYAGENT_LOG":"warn""#, with: #""MYAGENT_LOG":"warn","MYAGENT_EXTRA":"1""#)
        #expect(!approved(p))
        await p.coordinator.shutdown()
    }

    @Test func changedSettingEnvNameAsksAgain() async throws {
        let p = try await enabledRig()
        try await reinstall(p, version: "1.0.1", replacing: #""env":"MYAGENT_BASE_URL""#, with: #""env":"MYAGENT_OTHER_URL""#)
        #expect(!approved(p))
        await p.coordinator.shutdown()
    }

    @Test func changedAgentDisplayNameDoesNotAskAgain() async throws {
        // The name is not part of the approved commands (the hash covers what runs, not what it is called).
        let p = try await enabledRig()
        try await reinstall(p, version: "1.0.1", replacing: #""name":"Local""#, with: #""name":"Renamed""#)
        #expect(approved(p))
        #expect(p.rig.workspace.pluginAgents.first?.name == "Renamed")
        await p.coordinator.shutdown()
    }

    // MARK: display and notes

    @Test func promptQuotesOnlyWordsThatNeedIt() throws {
        let p = PluginRig()
        let dir = p.source("dev.example.q", manifest: """
        {"id":"dev.example.q","name":"Q","version":"1.0.0","permissions":["process.spawn"],
         "contributes":{"agents":[{"id":"a","name":"A","command":"bin/agent","args":["x; rm -rf ~","plain","with space",""]}]}}
        """)
        let m = try PluginManifestLoader.load(folder: dir, pathDirs: ["/usr/bin", "/bin"], folderName: nil).get()
        let spec = try #require(m.contributes.agents.first)
        #expect(PluginCoordinator.agentLine(spec, m, quoted: false) == "bin/agent 'x; rm -rf ~' plain 'with space' ''")
    }

    @Test func notExecutableAgentCommandIsANote() async throws {
        let p = PluginRig()
        let dir = agentSource(p)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dir.appending(path: "bin/agent").path)
        try await p.coordinator.install(folder: dir)
        try p.coordinator.enable(pid)
        #expect(p.row(pid)?.notes.contains("bin/agent is not executable") == true)
        await p.coordinator.shutdown()
    }

    // MARK: rebinding

    @Test func rebindingToAnotherWorkspaceResetsAppliedAgents() async throws {
        let p = try await enabledRig()
        let other = Rig()
        try other.workspace.updateSettings(p.rig.workspace.settings)   // the same plugin on, with the same approval
        p.coordinator.bind(other.workspace)
        #expect(other.workspace.pluginAgents.count == 1)   // handed over, not skipped as unchanged
        await p.coordinator.shutdown()
    }
}
