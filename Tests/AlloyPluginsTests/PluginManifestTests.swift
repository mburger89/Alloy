import Foundation
import Testing
import AlloyCore
@testable import AlloyPlugins

@Suite("PluginManifest")
struct PluginManifestTests {
    private let t = PluginTestFolder()

    private func manifest(_ extra: String = "", id: String = "dev.example.tool") -> String {
        #"{"id":"\#(id)","name":"Tool","version":"1.2.3","apiVersion":1"# + (extra.isEmpty ? "" : "," + extra) + "}"
    }

    private func load(_ extra: String = "", id: String = "dev.example.tool", pathDirs: [String] = [],
                      prepare: (URL) -> Void = { _ in }) -> Result<PluginManifest, PluginManifestError> {
        let dir = t.plugin(id, manifest: manifest(extra, id: id))
        prepare(dir)
        return PluginManifestLoader.load(folder: dir, pathDirs: pathDirs)
    }

    private func failure(_ r: Result<PluginManifest, PluginManifestError>) -> PluginManifestError? {
        if case .failure(let e) = r { return e }
        return nil
    }

    @Test func validDeclarativeManifestLoads() throws {
        let r = load(#""description":"d","permissions":["process.spawn"],"contributes":{"settings":[{"key":"mode","title":"Mode","type":"enum","options":["a","b"],"default":"a"}],"taskCommands":[{"id":"build","title":"Build","command":"make","args":["all"]}],"languageServers":{"my-ls":{"command":"ls","extensions":["x"]}}}"#)
        let m = try r.get()
        #expect(m.id == "dev.example.tool" && m.version == "1.2.3" && !m.isScripted)
        #expect(m.permissions == [.processSpawn])
        #expect(m.contributes.settings.first?.type == .enumeration(["a", "b"]))
        #expect(m.contributes.taskCommands.first?.args == ["all"])
        #expect(m.contributes.languageServers["my-ls"]?.command == "ls")
    }

    @Test func controlCharactersInTaskFieldsAreRejected() {
        // Ctrl-U (0x15) would erase the typed line, Enter would end it, DEL and Escape edit it: none reaches a terminal.
        let task = { (title: String, command: String, args: String, cwd: String) in
            #""permissions":["process.spawn"],"contributes":{"taskCommands":[{"id":"t","title":"\#(title)","command":"\#(command)","args":[\#(args)],"cwd":"\#(cwd)"}]}"#
        }
        let clean = ("Build", "make", #""all""#, "sub")
        #expect(failure(load(task(clean.0, clean.1, clean.2, clean.3))) == nil)
        let bad: [(String, String, String, String, String)] = [
            ("contributes.taskCommands.args", clean.0, clean.1, #""a\u0015b""#, clean.3),
            ("contributes.taskCommands.args", clean.0, clean.1, #""ok","x\ny""#, clean.3),
            ("contributes.taskCommands.command", clean.0, "ma\\u001bke", clean.2, clean.3),
            ("contributes.taskCommands.title", "B\\u0007", clean.1, clean.2, clean.3),
            ("contributes.taskCommands.cwd", clean.0, clean.1, clean.2, "s\\u007fub"),
        ]
        for (field, title, command, args, cwd) in bad {
            #expect(failure(load(task(title, command, args, cwd))) == .invalidField(field, "control characters are not allowed"), "\(field)")
        }
    }

    @Test func absoluteTaskCwdIsRejected() {
        for cwd in ["/etc", "~/x", "C:/x"] {
            let r = load(#""permissions":["process.spawn"],"contributes":{"taskCommands":[{"id":"t","title":"T","command":"make","cwd":"\#(cwd)"}]}"#)
            #expect(failure(r) == .invalidField("contributes.taskCommands.cwd", "a path relative to the project"), "\(cwd)")
        }
    }

    @Test func validScriptedManifestLoads() throws {
        let r = load(#""main":{"command":"run.sh","args":["--x"]},"activationEvents":["onCommand:hi","onLanguage:swift","onStartup"],"contributes":{"commands":[{"id":"hi","title":"Hi","shortcut":"cmd+shift+h","menu":"plugins","when":"language:swift"}],"panels":[{"id":"p","title":"P"}],"mcpTools":[{"name":"look","description":"d","inputSchema":{"type":"object"}}]},"permissions":["mcp.tools"]"#) { dir in
            t.file("run.sh", in: dir, executable: true)
        }
        let m = try r.get()
        #expect(m.isScripted && m.main == PluginMain(command: "run.sh", args: ["--x"]))
        #expect(m.activationEvents == [.command("hi"), .language("swift"), .startup])
        #expect(m.contributes.commands.first?.when == .language("swift"))
        #expect(m.contributes.commands.first?.inPluginsMenu == true)
        #expect(m.contributes.commands.first?.shortcut != nil)
    }

    @Test func unknownTopLevelKeyIsRejected() {
        #expect(failure(load(#""colour":"red""#)) == .unknownKey("colour"))
    }

    @Test func unknownContributionKeyIsRejected() {
        #expect(failure(load(#""contributes":{"snippets":[]}"#)) == .unknownKey("contributes.snippets"))
    }

    @Test func idMustMatchFolder() {
        let dir = t.plugin("dev.other.name", manifest: manifest())
        #expect(failure(PluginManifestLoader.load(folder: dir, pathDirs: [])) != nil)
    }

    @Test func badSemverIsRejected() {
        let dir = t.plugin("dev.example.tool", manifest: #"{"id":"dev.example.tool","name":"T","version":"1.2"}"#)
        #expect(failure(PluginManifestLoader.load(folder: dir, pathDirs: [])) == .invalidField("version", "1.2"))
    }

    @Test func otherApiVersionStillLoads() throws {
        let dir = t.plugin("dev.example.tool", manifest: #"{"id":"dev.example.tool","name":"T","version":"1.0.0","apiVersion":2}"#)
        let m = try PluginManifestLoader.load(folder: dir, pathDirs: []).get()
        #expect(m.apiVersion == 2)
    }

    @Test func absoluteMainIsOutside() {
        #expect(failure(load(#""main":{"command":"/bin/sh"}"#)) == .mainOutsideFolder)
    }

    @Test func dotDotMainIsOutside() {
        #expect(failure(load(#""main":{"command":"../x.sh"}"#)) == .mainOutsideFolder)
    }

    @Test func symlinkedMainEscapingIsOutside() {
        let r = load(#""main":{"command":"link.sh"}"#) { dir in
            try? FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("link.sh").path, withDestinationPath: "/bin/sh")
        }
        #expect(failure(r) == .mainOutsideFolder)
    }

    @Test func missingMain() {
        #expect(failure(load(#""main":{"command":"nope.sh"}"#)) == .mainMissing)
    }

    @Test func nonExecutableMain() {
        let r = load(#""main":{"command":"run.sh"}"#) { t.file("run.sh", in: $0, executable: false) }
        #expect(failure(r) == .mainNotExecutable)
    }

    @Test func bareInterpreterFoundOnPath() throws {
        let bin = t.root.appendingPathComponent("bin")
        t.file("python3", in: bin, executable: true)
        let r = load(#""main":{"command":"python3","args":["main.py"]}"#, pathDirs: [bin.path])
        #expect(try r.get().main?.command == "python3")
    }

    @Test func bareInterpreterNotOnPath() {
        #expect(failure(load(#""main":{"command":"node"}"#, pathDirs: [t.root.path])) == .mainNotFoundOnPath("node"))
    }

    @Test func commandsWithoutMainNeedMain() {
        #expect(failure(load(#""contributes":{"commands":[{"id":"a","title":"A"}]}"#)) == .needsMain("commands"))
    }

    @Test func serversWithoutSpawnNeedPermission() {
        #expect(failure(load(#""contributes":{"languageServers":{"my-ls":{"command":"x"}}}"#)) == .missingPermission(.processSpawn))
    }

    @Test func oversizeManifest() {
        let dir = t.plugin("dev.example.tool", manifest: String(repeating: " ", count: 257 * 1024))
        #expect(failure(PluginManifestLoader.load(folder: dir, pathDirs: [])) == .tooLarge)
    }

    @Test func missingManifestAndNotJSON() {
        let dir = t.root.appendingPathComponent("dev.empty.one")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(failure(PluginManifestLoader.load(folder: dir, pathDirs: [])) == .missingManifest)
        let bad = t.plugin("dev.bad.json", manifest: "{nope")
        #expect(failure(PluginManifestLoader.load(folder: bad, pathDirs: [])) == .notJSON)
    }

    @Test func duplicateCommandId() {
        let r = load(#""main":{"command":"run.sh"},"contributes":{"commands":[{"id":"a","title":"A"},{"id":"a","title":"B"}]}"#) {
            t.file("run.sh", in: $0, executable: true)
        }
        #expect(failure(r) == .duplicate("commands.a"))
    }

    @Test func badWhenIsRejected() {
        let r = load(#""main":{"command":"run.sh"},"contributes":{"commands":[{"id":"a","title":"A","when":"sometimes"}]}"#) {
            t.file("run.sh", in: $0, executable: true)
        }
        #expect(failure(r) != nil)
    }

    @Test func badShortcutIsRejected() {
        let r = load(#""main":{"command":"run.sh"},"contributes":{"commands":[{"id":"a","title":"A","shortcut":"cmd+"}]}"#) {
            t.file("run.sh", in: $0, executable: true)
        }
        #expect(failure(r) != nil)
    }

    @Test func themePathMustStayInside() {
        #expect(failure(load(#""contributes":{"themes":[{"path":"../t.json"}]}"#)) != nil)
        #expect(failure(load(#""contributes":{"themes":[{"path":"t.txt"}]}"#)) != nil)
    }

    private func secret(_ item: String) -> Result<PluginManifest, PluginManifestError> {
        load(#""contributes":{"settings":[\#(item)]}"#)
    }

    @Test func secretSettingParses() throws {
        let m = try secret(#"{"key":"token","title":"API token","type":"secret","env":"TODO_TOKEN"}"#).get()
        #expect(m.contributes.settings.first?.type == .secret(env: "TODO_TOKEN"))
        #expect(m.contributes.settings.first?.defaultValue == nil)
    }

    @Test func secretWithReservedEnvIsRejected() {
        for env in ["PATH", "HOME", "LANG", "TMPDIR", "SHELL", "USER", "ALLOY_TOKEN", "DYLD_X", "LD_PRELOAD", "lower", "1ABC", ""] {
            #expect(failure(secret(#"{"key":"t","title":"T","type":"secret","env":"\#(env)"}"#)) != nil, "env \(env)")
        }
        #expect(failure(secret(#"{"key":"t","title":"T","type":"secret"}"#)) != nil, "env is required")
        #expect(failure(secret(#"{"key":"t","title":"T","type":"string","env":"PATH"}"#)) != nil, "env rules apply to every type")
    }

    @Test func secretWithDefaultIsRejected() {
        #expect(failure(secret(#"{"key":"t","title":"T","type":"secret","env":"TODO_TOKEN","default":"x"}"#)) != nil)
    }

    // MARK: Agents and setting env

    private func agents(_ list: String) -> Result<PluginManifest, PluginManifestError> {
        load(#""permissions":["process.spawn"],"contributes":{"agents":[\#(list)]}"#)
    }

    @Test func agentLoadsWithFolderAndPathCommands() throws {
        let m = try load(#""permissions":["process.spawn"],"contributes":{"agents":[{"id":"local","name":"Mine","command":"bin/agent","args":["--acp"],"env":{"MAX_TOKENS":"4096","MY_API_KEY":"x"}},{"id":"wrap","name":"Wrapped","command":"hermes","args":["acp"],"installHint":"curl x | bash"}]}"#).get()
        #expect(m.contributes.agents.map(\.id) == ["local", "wrap"])
        #expect(m.contributes.agents[0].env == ["MAX_TOKENS": "4096", "MY_API_KEY": "x"])
        #expect(m.contributes.agents[0].args == ["--acp"])
        #expect(m.contributes.agents[1].installHint == "curl x | bash")
        #expect(m.contributes.agents[1].installHint != nil && m.contributes.agents[0].installHint == nil)
    }

    @Test func agentFileNeedNotExistAtLoad() throws {
        let m = try agents(#"{"id":"a","name":"A","command":"bin/missing"}"#).get()
        #expect(m.contributes.agents.first?.command == "bin/missing")
    }

    @Test func agentsNeedProcessSpawn() {
        #expect(failure(load(#""contributes":{"agents":[{"id":"a","name":"A","command":"x"}]}"#)) == .missingPermission(.processSpawn))
    }

    @Test func agentRulesAreEnforced() {
        let long = String(repeating: "n", count: 61)
        let bad = [
            #"{"id":"Bad_ID","name":"A","command":"x"}"#,
            #"{"id":"a","name":"A","command":"x"},{"id":"a","name":"B","command":"x"}"#,
            #"{"id":"a","name":"","command":"x"}"#,
            #"{"id":"a","name":"\#(long)","command":"x"}"#,
            #"{"id":"a","name":" claude code ","command":"x"}"#,
            #"{"id":"a","name":"Hermes Agent","command":"x"}"#,
            #"{"id":"a","name":"A","command":"/abs/x"}"#,
            #"{"id":"a","name":"A","command":"../x"}"#,
            #"{"id":"a","name":"A","command":"bin/../../x"}"#,
            #"{"id":"a","name":"A","command":"bad name"}"#,
            #"{"id":"a","name":"A","command":""}"#,
            #"{"id":"a","name":"A\u0007","command":"x"}"#,
            #"{"id":"a","name":"A","command":"x\u0007"}"#,
            #"{"id":"a","name":"A","command":"x","args":["a\nb"]}"#,
            #"{"id":"a","name":"A","command":"x","installHint":"h\u001b"}"#,
            #"{"id":"a","name":"A","command":"x","cwd":"."}"#,
            #"{"id":"a","name":"A","command":"x","env":{"PATH":"x"}}"#,
            #"{"id":"a","name":"A","command":"x","env":{"DYLD_X":"x"}}"#,
            #"{"id":"a","name":"A","command":"x","env":{"NODE_OPTIONS":"x"}}"#,
            #"{"id":"a","name":"A","command":"x","env":{"lower":"x"}}"#,
            #"{"id":"a","name":"A","command":"x","env":{"OK":1}}"#,
        ]
        for item in bad { #expect(failure(agents(item)) != nil, "\(item)") }
        #expect(failure(agents(#"{"id":"a","name":"A","command":"x","cwd":"."}"#)) == .unknownKey("contributes.agents.cwd"))
        #expect(failure(agents(#"{"id":"a","name":"A"},{"id":"a","name":"B","command":"x"}"#)) != nil)
        #expect(failure(agents(#"{"id":"a","name":"A","command":"x"},{"id":"a","name":"B","command":"x"}"#)) == .duplicate("agents.a"))
    }

    @Test func agentCommandSymlinkEscapeIsRejected() {
        let r = agentsWithLink(#"{"id":"a","name":"A","command":"bin/x"}"#)
        #expect(failure(r) != nil)
    }

    @Test func danglingAgentSymlinkIsCheckedToo() {
        let item = #"{"id":"a","name":"A","command":"bin/x"}"#
        var n = 0
        func load(link: (URL) -> String) -> Result<PluginManifest, PluginManifestError> {
            n += 1   // a fresh plugin folder per call, so each link is its own
            return self.load(#""permissions":["process.spawn"],"contributes":{"agents":[\#(item)]}"#, id: "dev.example.link\(n)") { dir in
                try? FileManager.default.createDirectory(at: dir.appendingPathComponent("bin"), withIntermediateDirectories: true)
                try? FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("bin/x").path, withDestinationPath: link(dir))
            }
        }
        #expect(failure(load { _ in "/nonexistent-outside/missing" }) == .symlinkEscape("bin/x"))
        #expect(failure(load { _ in "../../outside-missing" }) == .symlinkEscape("bin/x"))
        #expect(failure(load { $0.appendingPathComponent("later").path }) == nil)
        #expect(failure(load { _ in "../later" }) == nil)
        for dots in [".", ".."] {
            #expect(failure(agents(#"{"id":"a","name":"A","command":"\#(dots)"}"#)) == .invalidField("contributes.agents.a.command", dots))
        }
    }

    @Test func chainedAgentSymlinksAreFollowed() {
        let item = #"{"id":"a","name":"A","command":"bin/x"}"#
        var n = 0
        func load(_ links: [(String, String)]) -> Result<PluginManifest, PluginManifestError> {
            n += 1
            return self.load(#""permissions":["process.spawn"],"contributes":{"agents":[\#(item)]}"#, id: "dev.example.chain\(n)") { dir in
                try? FileManager.default.createDirectory(at: dir.appendingPathComponent("bin"), withIntermediateDirectories: true)
                for (path, dest) in links {
                    try? FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent(path).path, withDestinationPath: dest)
                }
            }
        }
        #expect(failure(load([("y", "/nonexistent-outside/m"), ("bin/x", "../y")])) == .symlinkEscape("bin/x"))
        #expect(failure(load([("y", "z"), ("bin/x", "../y")])) == nil)
        #expect(failure(load([("bin/x", "a"), ("bin/a", "b"), ("bin/b", "a")])) == .symlinkEscape("bin/x"))
    }

    @Test func bareAgentCommandThatIsAFolderLinkOutIsRejected() {
        let item = #"{"id":"a","name":"A","command":"runner"}"#
        let r = load(#""permissions":["process.spawn"],"contributes":{"agents":[\#(item)]}"#) { dir in
            try? FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("runner").path, withDestinationPath: "/bin/ls")
        }
        #expect(failure(r) == .symlinkEscape("runner"))
    }

    private func agentsWithLink(_ item: String) -> Result<PluginManifest, PluginManifestError> {
        load(#""permissions":["process.spawn"],"contributes":{"agents":[\#(item)]}"#) { dir in
            try? FileManager.default.createDirectory(at: dir.appendingPathComponent("bin"), withIntermediateDirectories: true)
            try? FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("bin/x").path, withDestinationPath: "/bin/ls")
        }
    }

    @Test func everySettingTypeMayNameAnEnv() throws {
        let m = try load(#""contributes":{"settings":[{"key":"url","title":"URL","type":"string","env":"MY_URL"},{"key":"n","title":"N","type":"number","env":"MAX_TOKENS"},{"key":"k","title":"K","type":"secret","env":"MY_KEY"},{"key":"b","title":"B","type":"bool"}]}"#).get()
        #expect(m.contributes.settings.map(\.env) == ["MY_URL", "MAX_TOKENS", "MY_KEY", nil])
    }

    @Test func settingEnvRules() {
        let two = #"{"key":"a","title":"A","type":"string","env":"X_A"},{"key":"b","title":"B","type":"number","env":"X_A"}"#
        #expect(failure(load(#""contributes":{"settings":[\#(two)]}"#)) == .duplicate("settings.env.X_A"))
        #expect(failure(secret(#"{"key":"a","title":"A","type":"string","env":"PYTHONPATH"}"#)) != nil)
        #expect(failure(secret(#"{"key":"a","title":"A","type":"secret","env":"NODE_OPTIONS"}"#)) != nil)
    }

    @Test func folderNameOverrideSkipsTheNameCheck() {
        let dir = t.plugin("work-copy", manifest: manifest(id: "dev.x.y"))
        #expect(failure(PluginManifestLoader.load(folder: dir, pathDirs: [])) != nil)
        #expect(failure(PluginManifestLoader.load(folder: dir, pathDirs: [], folderName: "dev.x.y")) == nil)
    }
}
