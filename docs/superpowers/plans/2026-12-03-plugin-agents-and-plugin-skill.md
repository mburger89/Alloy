# Plugin Agents and Plugin Skill Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Plugins can contribute ACP agents (Part A), and Alloy ships an `alloy-plugin` skill plus `Alloy plugin check <folder>` (Part B).

**Architecture:** A new `contributes.agents` manifest entry is parsed by `PluginManifestLoader`, turned into
`AgentDefinition`s by `PluginCoordinator.recompute()` and pushed to `Workspace.setPluginAgents(_:)`; launch reuses the
existing ACP path, with plugin secrets supplied through an injected closure. Approval reuses `commandLines`/`commandsHash`.
`PluginCheck` (AlloyPlugins) wraps the loader for the CLI. The skill is a folder resource of AlloyKit installed by a
generalised `ThemeSkillInstaller` that preserves file modes.

**Tech Stack:** Swift 6.1 tools / Swift 6 mode, SwiftPM, Swift Testing, MetalUI.

**Spec:** `docs/superpowers/specs/2026-12-02-plugin-agents-and-plugin-skill-design.md` (read it first; this plan
argues from it).

## Global Constraints

- Plugin agent id: `<plugin id>/<agent id>`; agent id regex `^[a-z0-9-]{1,40}$`; name 1–60 chars after trimming.
- Reserved agent names (case-insensitive, trimmed): `Claude`, `Claude Code`, `Codex`, `Gemini CLI`, `OpenCode`, `Goose`, `Hermes Agent`.
- Env-name rule = `isAllowedSecretEnv` plus deny list `NODE_OPTIONS, NODE_PATH, PYTHONPATH, PYTHONSTARTUP, PYTHONHOME, PERL5LIB, PERL5OPT, RUBYOPT, RUBYLIB, BASH_ENV, ENV, ZDOTDIR, JAVA_TOOL_OPTIONS, GIT_EXEC_PATH`.
- Changed-commands note (exact): `The commands it runs changed. Switch it off and on to approve them.`
- Gone-agent notice (exact): `<name> is no longer available: its plugin is off or removed.`
- Enable-prompt sentence (exact): `Its agents run with your account's file access, like other agents.`
- `plugin check` exit codes: 0 ok, 1 failed, 2 usage. Last line `ok: <id> <version>` or `failed`. `--json` → `{ok, id, version, errors, warnings}`.
- Never put secret values in `settings.json`, history, logs or error text.
- Plugins whose manifests have no agents must keep their current `commandsHash` (no re-approval for existing users).
- Follow AGENTS.md / repo style; commit messages `Alloy: update - <area>: <summary>` ending with
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Run `swiftlint lint --quiet <changed files>` before each commit.
- Test runs in the agent sandbox can time out on process-spawning suites (git, terminal) for environmental reasons;
  run the task's filtered suites, and report — don't "fix" — unrelated timeouts.

## Deviations from the spec (decided while planning)

- `agentDefinitions()` order is presets, custom, then plugin agents (the spec's two sections disagreed; this matches the menu rule "plugin agents after the built-in and custom ones").
- The skill's source of truth is `Sources/AlloyKit/Resources/alloy-plugin/` (SwiftPM resources must live inside a target); `docs/skills/alloy-plugin/` is a copy kept identical (contents and exec bits) by a test, exactly as `alloy-theme` is.
- The Settings › Plugins skill button installs to both targets at once (no per-target toggles).

## Review Focus

- A restored session of a plugin agent whose plugin was removed: first send shows the gone-agent notice, no crash, history intact (Task 3 test `removedPluginAgentFailsWithNotice`).
- A plugin setting value changed while a session of its agent is live: the session relaunches at its next idle point, like a changed custom agent (Task 3 test).
- A secret setting with no stored value: the agent starts without it; the value never reaches settings.json (Task 4 test).
- A plugin folder path containing spaces: the agent command resolves to an absolute path with spaces and launches; the approval line is shell-quoted (Task 4 test).
- Two plugins that both declare agent id `local`: two distinct agents, both listed (Task 4 test).

---

### Task 1: Manifest model and loader for agents and setting env

**Files:**
- Create: `Sources/AlloyPlugins/PluginAgentSpec.swift`
- Modify: `Sources/AlloyPlugins/PluginManifest.swift` (`PluginSettingSpec`, `PluginContributions`)
- Modify: `Sources/AlloyPlugins/PluginManifestLoader.swift` (`contributionKeys` L18, settings L188-216, process.spawn check L74, `load` L21)
- Test: `Tests/AlloyPluginsTests/PluginManifestTests.swift`

**Interfaces:**
- Produces:
  - `public struct PluginAgentSpec: Equatable, Sendable { id: String; name: String; command: String; args: [String]; env: [String: String]; installHint: String? }` with a memberwise `public init` (args/env/installHint defaulted).
  - `PluginContributions.agents: [PluginAgentSpec]` (default `[]`).
  - `PluginSettingSpec.env: String?` (new stored property, init param `env: String? = nil`); for `.secret(env: e)` the loader sets `env = e` too, so `spec.env` is the one place to read a setting's variable.
  - `PluginManifestLoader.reservedAgentNames: Set<String>` (lower-cased) and `static func isAllowedAgentEnv(_ name: String) -> Bool` (internal).
  - `public static func load(folder: URL, pathDirs: [String], folderName: String? = nil) -> Result<PluginManifest, PluginManifestError>` — `folderName` overrides `folder.lastPathComponent` in `validateID`.

- [ ] **Step 1: Write the failing tests** (in `PluginManifestTests`, using the existing `load(_:id:pathDirs:prepare:)` / `failure(_:)` helpers)

```swift
@Test func agentLoadsWithFolderAndPathCommands() throws {
    let m = try load(#""permissions":["process.spawn"],"contributes":{"agents":[{"id":"local","name":"Mine","command":"bin/agent","args":["--acp"],"env":{"MAX_TOKENS":"4096"}},{"id":"wrap","name":"Wrapped","command":"hermes","args":["acp"],"installHint":"curl x | bash"}]}"#).get()
    #expect(m.contributes.agents.map(\.id) == ["local", "wrap"])
    #expect(m.contributes.agents[0].env == ["MAX_TOKENS": "4096"])   // looksSecret names are allowed here
    #expect(m.contributes.agents[1].installHint == "curl x | bash")
}
@Test func agentFileNeedNotExistAtLoad() throws { /* "command":"bin/missing" loads */ }
@Test func agentsNeedProcessSpawn() { #expect(failure(load(#""contributes":{"agents":[{"id":"a","name":"A","command":"x"}]}"#)) == .missingPermission(.processSpawn)) }
@Test func agentRulesAreEnforced() {
    // each case below fails with .invalidField / .duplicate / .unknownKey:
    // id "Bad_ID"; duplicate id; name "" and 61 chars; name " claude code " (reserved); name "Hermes Agent";
    // command "/abs/x"; command "../x"; command "bin/../../x"; a symlink bin/x -> /bin/ls (escapes); control char in name/command/args/installHint;
    // unknown key "cwd"; env name "PATH", "DYLD_X", "NODE_OPTIONS", "lower"
}
@Test func everySettingTypeMayNameAnEnv() throws {
    let m = try load(#""contributes":{"settings":[{"key":"url","title":"URL","type":"string","env":"MY_URL"},{"key":"n","title":"N","type":"number","env":"MAX_TOKENS"},{"key":"k","title":"K","type":"secret","env":"MY_KEY"}]}"#).get()
    #expect(m.contributes.settings.map(\.env) == ["MY_URL", "MAX_TOKENS", "MY_KEY"])
}
@Test func settingEnvRules() { /* two settings with env "X_A" → .duplicate; string env "PYTHONPATH" → .invalidField; secret env "NODE_OPTIONS" → .invalidField */ }
@Test func folderNameOverrideSkipsTheNameCheck() throws { /* folder "work-copy", id "dev.x.y": load(folder:pathDirs:[]) fails; load(folder:pathDirs:[], folderName:"dev.x.y") succeeds */ }
```

- [ ] **Step 2: Run, see them fail** — `swift build --product AlloyPluginsTests && swift test --skip-build --filter PluginManifestTests` → compile errors / FAIL.

- [ ] **Step 3: Implement.** Parse `agents` like `taskCommands` (allowed keys `id,name,command,args,env,installHint`; `plainText` on every string; `env` values must be strings). Command shape: contains `/` → reject leading `/`, reject lexical escape, and if the path exists resolve symlinks and reject escape (reuse `parseMain`'s helpers); bare name → `^[A-Za-z0-9._-]+$`. Existence/executable bit never checked for agents. Error fields read `contributes.agents.<id>.<field>`. Drop the "only for secret settings" rule; apply `isAllowedAgentEnv` to every setting env (secret included) and agent env name. Extend the L74 check to `!contributes.agents.isEmpty`.

- [ ] **Step 4: Run, see them pass** (same command) and the whole `AlloyPluginsTests` target still passes.

- [ ] **Step 5: Commit** `Alloy: update - Plugins: manifest agents and env on every setting type`.

### Task 2: Install from folder installs under the manifest id

**Files:**
- Modify: `Sources/AlloyPlugins/PluginInstaller.swift:33-61`, `Sources/AlloyPlugins/PluginGitInstaller.swift:243-250`
- Test: `Tests/AlloyPluginsTests/PluginInstallerTests.swift`

**Interfaces:**
- Produces: `static func namedAfterItsID(_ folder: URL) -> URL` moved from `PluginGitInstaller` to `PluginInstaller` (internal), used by both.

- [ ] **Step 1: Failing test** `folderNamedDifferentlyInstallsUnderItsID`: source folder `my-work-copy` holding manifest id `dev.example.tool` → `installFolder` succeeds, `plugins/dev.example.tool/alloy-plugin.json` exists, `plugins/my-work-copy` does not.
- [ ] **Step 2: Run** `swift test --skip-build --filter PluginInstallerTests` (after building `AlloyPluginsTests`) → FAIL.
- [ ] **Step 3: Implement**: after the staging copy, `let copy = Self.namedAfterItsID(staged)` before `validate(copy)`; git installer calls the moved helper.
- [ ] **Step 4: Run** `PluginInstallerTests` and `PluginGitInstallerTests` → PASS.
- [ ] **Step 5: Commit** `Alloy: update - Plugins: install from folder under the manifest id`.

### Task 3: Workspace holds plugin agents

**Files:**
- Modify: `Sources/AlloyCore/Agents/AgentDefinition.swift`, `Sources/AlloyCore/Model/Workspace.swift`, `Sources/AlloyCore/Model/Workspace+ACP.swift`
- Test: `Tests/AlloyCoreTests/ACPWorkspaceTests.swift` (reuse `WRig` / `WEnv`)

**Interfaces:**
- Produces:
  - `AgentDefinition.pluginID: String?`, `AgentDefinition.pluginName: String?` (Codable, decode-if-present, default nil; init params defaulted).
  - `resolveEnvironment(store:)`: when `pluginID != nil`, returns `env` verbatim (no `looksSecret` filter, no store lookup), `missing: []`.
  - `Workspace.pluginAgents: [AgentDefinition]` (`public private(set)`), `public func setPluginAgents(_ defs: [AgentDefinition])` — stores them, clears `detectedAgents` for added/changed ids, calls `relaunchWhenIdle` for live sessions whose agent definition changed, then triggers `detectAgents()`.
  - `@ObservationIgnored public var pluginAgentSecrets: @Sendable (AgentDefinition) -> [String: String] = { _ in [:] }` — called inside the detached launch preparation and merged over `resolved.env`.
  - `agentDefinitions()` = presets/base, then custom, then `pluginAgents` (skipping ids already present).
  - `public func secretAgentDefinitions() -> [AgentDefinition]` = `agentDefinitions()` without plugin agents; `storedAgentSecrets()` uses it.
  - `installedAgents` labels plugin agents `"<name> (<pluginName>)"`.
  - `saveAgent` throws `AgentIDInvalidError` (message `Agent ids can't contain "/".`) for an id containing `/`.
  - `launchACP`: unknown id containing `/` → `failLaunch(s, "\(s.agentName) is no longer available: its plugin is off or removed.")`.

- [ ] **Step 1: Failing tests**
  - `pluginAgentsComeAfterCustomAndAreLabelled` — base `[fake]`, custom `mine`, `setPluginAgents([def(id:"dev.x.y/local", name:"Local", pluginName:"X")])` → `agentDefinitions().map(\.id) == ["fake","mine","dev.x.y/local"]`; with detector all-installed, `installedAgents.last?.name == "Local (X)"`.
  - `pluginAgentEnvIsNotFilteredAndSecretsComeFromTheClosure` — plugin def env `["MAX_TOKENS":"9"]`, `pluginAgentSecrets = { _ in ["MY_KEY":"s3cret"] }`; start a session → `rig.configs[0].env["MAX_TOKENS"] == "9"`, `env["MY_KEY"] == "s3cret"`; settings file on disk does not contain `s3cret`.
  - `removedPluginAgentFailsWithNotice` — a restored session with backend `.acp("dev.x.y/local")` and no plugin agents → first send appends a notice containing `is no longer available: its plugin is off or removed.`; transcript history still present.
  - `defaultFallsBackToClaudeWhenPluginAgentGone` — `defaultAgentID = "dev.x.y/local"`, plugin agents empty → `defaultBackend == .claude`, `settings.defaultAgentID` unchanged.
  - `changedPluginAgentRelaunchesLiveSessionWhenIdle` — mirror the existing custom-agent relaunch test with `setPluginAgents` called twice with different env.
  - `secretPickerExcludesPluginAgents` — `secretAgentDefinitions()` has no id containing `/`.
  - `customAgentIDWithSlashIsRefused`.
- [ ] **Step 2: Run** `swift build --product AlloyCoreTests && swift test --skip-build --filter ACPWorkspaceTests` → FAIL.
- [ ] **Step 3: Implement** per the Interfaces block.
- [ ] **Step 4: Run** `ACPWorkspaceTests`, `AgentDetectorTests`, `AgentPresetTests`, `AgentSecretsTests` → PASS.
- [ ] **Step 5: Commit** `Alloy: update - Agents: workspace holds plugin agents`.

### Task 4: Coordinator turns manifest agents into workspace agents and approves them

**Files:**
- Create: `Sources/AlloyKit/Plugins/PluginCoordinator+Agents.swift`
- Modify: `Sources/AlloyKit/Plugins/PluginCoordinator.swift` (`recompute` L702-777, `row` L817-860, `bind` L196-218), `Sources/AlloyKit/Plugins/PluginCoordinator+Tasks.swift` (`commandLines` L55-62), `Sources/AlloyKit/Plugins/PluginStatusModel.swift` (`PluginRowState`)
- Test: create `Tests/AlloyKitTests/PluginAgentTests.swift` (use `PluginRig`)

**Interfaces:**
- Consumes: Task 1 (`PluginAgentSpec`, `PluginSettingSpec.env`), Task 3 (`setPluginAgents`, `pluginAgentSecrets`, `pluginID`/`pluginName`).
- Produces (all `static`, internal, in `PluginCoordinator+Agents.swift`):
  - `func agentLine(_ a: PluginAgentSpec, _ m: PluginManifest) -> String` — `ShellQuote.word`-joined command+args; if the agent receives any variables, append `" with "` + sorted manifest `NAME=value` pairs (quoted with `ShellQuote.word`) followed by sorted setting env names each suffixed ` (setting)`, comma-separated.
  - `func resolvedAgentCommand(_ a: PluginAgentSpec, folder: URL) -> String` — command with `/` → `folder/<command>` absolute path; bare name → `folder/<name>` if that file exists, else the bare name.
  - `func agentDefinitions(_ m: PluginManifest, folder: URL, values: [String: JSONValue]) -> [AgentDefinition]` — id `"\(m.id)/\(a.id)"`, `pluginID: m.id`, `pluginName: m.name`, env = manifest env overlaid by non-secret settings with `env` (bool `true`/`false`, number JSON text, string/enum as is; value from `values[key]` else `defaultValue`, else omitted), `isPreset: false`.
  - `PluginRowState.agentsToRun: [String]` (agent lines) and `PluginRowState.runsAgents: Bool`.
- `commandLines(_:)` appends `m.contributes.agents.map { "agent " + agentLine($0, m) }` **after** the existing lines (so plugins without agents keep their hash).
- `recompute()` collects `agentDefinitions` for every effective plugin (same gate as language servers) and calls `workspace?.setPluginAgents(all)` only when the list changed (keep an `appliedAgents` copy like `appliedServers`). Row note for a folder agent command that is missing or not executable: `<command> is not executable` / `<command> does not exist`.
- `bind(_:)` sets `workspace.pluginAgentSecrets = { [secrets] def in guard let pid = def.pluginID, <manifest for pid> … Self.secretEnvironment(manifest, secrets) }` — capture a Sendable snapshot of manifests by plugin id, refreshed in `recompute()`.
- `PluginsSection.enablePrompt` renders, after the `Runs:` lines, `Runs agent: <line>` per `agentsToRun` (id `settings.plugins.enable-runs-agent.<id>.<index>`) and, when `runsAgents`, the exact sentence from Global Constraints.

- [ ] **Step 1: Failing tests** (`PluginAgentTests`, fixture plugin with `process.spawn`, agent `bin/agent` written executable via `PluginRig.source`)
  - `enabledPluginAgentReachesTheWorkspace` — after install+enable, `rig.workspace.agentDefinitions().contains { $0.id == "<pid>/local" && $0.command.hasPrefix("/") }`.
  - `disablingRemovesTheAgent`.
  - `promptShowsAgentLineWithEnv` — `row.agentsToRun == ["bin/agent --acp with MYAGENT_LOG=warn, MYAGENT_BASE_URL (setting)"]` (command shown as in the manifest), `row.runsAgents`.
  - `changedAgentArgsNeedReapproval` — reinstall with different args → `row.status == .needsPermissions([])` and the exact changed-commands note; changing only a setting value does not.
  - `pluginsWithoutAgentsKeepTheirHash` — `commandsHash` of a languageServers-only manifest equals the value computed before this task (hard-code it from a run on the parent commit).
  - `settingValuesBecomeAgentEnvAndSecretsComeFromKeychain` — set `url` and `apiKey` secret through the coordinator; `workspace.pluginAgentSecrets(def)["MYAGENT_API_KEY"] == "k"`; `def.env["MYAGENT_BASE_URL"] == url`; unset secret → key absent; `settings.json` text has no `"k"` secret value.
  - `pathWithSpacesResolvesAndQuotes` — plugin root under a folder named `with space`.
  - `twoPluginsSameAgentIDBothListed`.
  - `missingFolderCommandIsANoteNotAnError` — plugin enables; row notes contain `bin/agent does not exist`.
- [ ] **Step 2: Run** `swift build --build-tests && swift test --skip-build --filter PluginAgentTests` → FAIL.
- [ ] **Step 3: Implement** per Interfaces.
- [ ] **Step 4: Run** `PluginAgentTests`, `PluginUpdateTests`, `PluginTaskTests`, `PluginCoordinatorTests`, `PluginSecretTests`, `PluginsSettingsTests` → PASS.
- [ ] **Step 5: Commit** `Alloy: update - Plugins: agents from plugins, approved with their env`.

### Task 5: Settings › Agents and end-to-end run

**Files:**
- Modify: `Sources/AlloyKit/AgentsSettingsSection.swift` (`AgentRow` L297-330, `secretAgents` L153)
- Modify: `Package.swift` (AlloyKitTests deps += `"AlloyFakeACP"`)
- Create: `Tests/AlloyKitTests/FakeAgentPath.swift` (copy of `fakeAgentPath` from `Tests/AlloyACPTests/Support.swift:6-13`)
- Test: `Tests/AlloyKitTests/AgentsSettingsTests.swift`, `Tests/AlloyKitTests/PluginAgentTests.swift`

- [ ] **Step 1: Failing tests**
  - `pluginAgentRowShowsSourceAndNoEditRemove` — row text `from <plugin name>` (id `agents-source-<id>`), no `agents-edit-<id>` / `agents-remove-<id>`.
  - `secretPickerOmitsPluginAgents` — the `agents-secret-agent` options exclude plugin ids.
  - `pluginAgentRunsEndToEnd` (in `PluginAgentTests`) — fixture plugin whose `bin/agent` is a shell script `exec "<fakeAgentPath>" "$@"` with `FAKE_ACP_SCRIPT` passed via a manifest env entry pointing at a script that answers one prompt; start a session on `.acp("<pid>/local")`, send `hi`, wait for the scripted reply in the transcript.
- [ ] **Step 2: Run** filtered → FAIL. **Step 3: Implement** (`AgentRow` gains `source: String?`; Edit/Remove only when `!def.isPreset && def.pluginID == nil`; `secretAgents` = `workspace.secretAgentDefinitions()`). **Step 4: Run** `AgentsSettingsTests`, `PluginAgentTests` → PASS.
- [ ] **Step 5: Docs** — `docs/plugins.md`: `agents` row in Contributions (needs `process.spawn`), `env` on all settings + env-name rule, new "Agents" section (identity, approval incl. env, lifecycle, gone-agent notice, file access); `docs/acp.md`: "Agents from plugins" paragraph; `README.md`: one line under "Other agents".
- [ ] **Step 6: Commit** `Alloy: update - Agents: plugin agents in Settings, end-to-end test, docs`.

### Task 6: `Alloy plugin check`

**Files:**
- Create: `Sources/AlloyPlugins/PluginCheck.swift`
- Modify: `Sources/Alloy/main.swift` (insert right after `StartupTrace.mark("main-entered")`, L10, before any settings/app-support work)
- Test: create `Tests/AlloyPluginsTests/PluginCheckTests.swift`

**Interfaces:**
- Produces:
  - `public struct PluginCheckReport: Codable, Equatable, Sendable { ok: Bool; id: String?; version: String?; errors: [String]; warnings: [String] }`
  - `public enum PluginCheck { public static func run(folder: URL, pathDirs: [String]) -> PluginCheckReport; public static func render(_ r: PluginCheckReport, json: Bool) -> String; public static func main(arguments: [String], pathDirs: () -> [String], output: (String) -> Void) -> Int32? }` — `main` returns nil unless `arguments` start with `plugin check`; `["plugin","check"]` or extra args → usage text, 2.
- `run`: read the raw `id` from the JSON (like `namedAfterItsID`), call `load(folder:pathDirs:folderName: rawID)`; on failure `errors = [error.description]` plus no warnings. On success warnings (exact prefixes): `<command> does not exist` / `<command> is not executable` (folder agent commands); `"<name>" was not found on PATH` + ` Install it with: <hint>` when given (agent, language-server and task commands that are bare names); `<path> is not valid JSON` (theme files); `<NAME> looks like a secret; use a secret setting` (agent env names and non-secret setting env names with `EnvVar.looksSecret`); `Permission <p> is not used` (rules: without `main`, every permission but `process.spawn` is unused; `process.spawn` unused when no languageServers/taskCommands/agents and no `main`; `mcp.tools` unused without `mcpTools`).
- `render`: text — `error: …` lines (+ `Fix it and run plugin check again.`), `warning: …` lines, then `ok: <id> <version>` / `failed`; json — `JSONEncoder` with sorted keys.
- main.swift: `if let code = PluginCheck.main(arguments: Array(CommandLine.arguments.dropFirst()), pathDirs: { ClaudeLocator.loginShell().path.split(separator: ":").map(String.init) }, output: { print($0) }) { exit(code) }` (mirror how `PluginCoordinator.live` builds pathDirs, L172-176).

- [ ] **Step 1: Failing tests** — `okFolderPrintsOk`; `badManifestPrintsOneErrorAndFailed`; `workCopyNamedDifferentlyIsOk`; `missingAgentFileWarns`; `pathCommandWarnsWithHint`; `secretLookingEnvWarns`; `unusedPermissionWarns`; `jsonShape` (decode → fields); `mainIgnoresOtherArguments` (`["/some/project"]` → nil); `usageExitsTwo`.
- [ ] **Step 2–4:** run `PluginCheckTests` → FAIL, implement, → PASS. Then `swift build` and run `.build/debug/Alloy plugin check Tests/...fixture` by hand: prints and exits without opening a window.
- [ ] **Step 5: Commit** `Alloy: update - Plugins: Alloy plugin check <folder>`.

### Task 7: Skill installer that copies a folder and keeps file modes

**Files:**
- Modify: `Sources/AlloyCore/Themes/ThemeSkillInstaller.swift`
- Test: `Tests/AlloyCoreTests/ThemeSkillInstallerTests.swift`

**Interfaces:**
- Produces: `public init(home: URL, target: ThemeSkillTarget = .claudeCode, skillName: String = "alloy-theme")` (directory `<home>/.claude/skills/<skillName>` or `<home>/.agents/skills/<skillName>`); `public func status(sourceFolder: URL) -> ThemeSkillStatus` (compares bytes **and** the owner-execute bit of every regular file); `public func install(sourceFolder: URL, expecting: ThemeSkillStatus) throws -> ThemeSkillStatus` (same expecting semantics as the `files:` variant; copies every regular file, sets POSIX permissions from the source, skips `.DS_Store`). Existing `files:` API unchanged.

- [ ] **Step 1: Failing tests** — `namedSkillDirectory` (`skillName: "alloy-plugin"` → `.claude/skills/alloy-plugin`); `folderInstallKeepsExecBit`; `statusDifferentWhenExecBitDiffers`; `expectingNotInstalledDoesNotOverwriteDifferentCopy`.
- [ ] **Step 2–4:** run `ThemeSkillInstallerTests` → FAIL, implement, → PASS.
- [ ] **Step 5: Commit** `Alloy: update - Skills: folder installs keep file modes`.

### Task 8: The `alloy-plugin` skill content, templates and docs copy

**Files:**
- Create: `Sources/AlloyKit/Resources/alloy-plugin/` — `SKILL.md`, `reference/manifest.md`, `templates/{theme,language-server,task-commands,scripted-node,scripted-python,agent-wrapper,agent-own}/…`
- Create: `docs/skills/alloy-plugin/` (identical copy)
- Modify: `Package.swift` (AlloyKit `resources: [.copy("Resources/alloy-plugin")]`)
- Create: `Sources/AlloyKit/Plugins/PluginSkill.swift`
- Test: create `Tests/AlloyKitTests/PluginSkillTests.swift`

**Interfaces:**
- Produces: `public enum PluginSkill { public static var sourceFolder: URL? }` — finds the `alloy-plugin` folder inside the AlloyKit resource bundle. Locate the bundle the way `Sources/AlloyHighlight/Languages.swift:199-211` does (executable's folder, `Bundle.main.resourceURL`, `bundleURL`, …), **not** `Bundle.module` (it does not look in `Contents/Resources` of the .app).

Content requirements (spec Part B › The skill): frontmatter `name: alloy-plugin`, description starting `Build an Alloy plugin`; ask what the plugin should do before scaffolding; decision guide; condensed manifest rules with a link to `docs/plugins.md` as the source of truth; permissions and sandbox gotchas; `chmod +x` new scripts; always run `/Applications/Alloy.app/Contents/MacOS/Alloy plugin check <dir>` (or `--json`) and fix every error before telling the user to install; installing (folder or git tag) and where logs show. No Claude-only tool names. Templates: each a complete folder with a placeholder id `dev.example.<template>`; `agent-wrapper` execs `hermes acp` and maps a `baseURL` string setting and `apiKey` secret into env (comment explains Hermes reads `~/.hermes/config.yaml`); `agent-own` is a minimal ACP agent (language: TypeScript with `@agentclientprotocol/sdk`, `bin/agent` a `#!/usr/bin/env node` launcher) handling `initialize`, `session/new`, `session/prompt` streaming `agent_message_chunk`, with commented notes on `fs/*` and `session/request_permission`.

- [ ] **Step 1: Failing tests** — `everyTemplatePassesCheck` (for each template dir: `PluginCheck.run(folder:pathDirs:["/usr/bin","/bin"]).errors.isEmpty`); `docsCopyMatchesResource` (same relative files, same bytes, same exec bit; `ALLOY_WRITE_SKILL_DOCS=1` rewrites the docs copy, as `ThemeSkillTests.docsCopyMatchesGeneratedSkill` does); `skillTextNamesNoClaudeOnlyTools` (no `mcp__`, `Bash(`, `TodoWrite`); `sourceFolderIsFound`.
- [ ] **Step 2–4:** run `PluginSkillTests` → FAIL, write content, → PASS.
- [ ] **Step 5:** `scripts/bundle-macos.sh` builds and `Alloy.app/Contents/Resources/*AlloyKit*.bundle/**/alloy-plugin/SKILL.md` exists (add a `test -f` assertion next to the TreeSitterRust one at L81).
- [ ] **Step 6: Commit** `Alloy: update - Skills: alloy-plugin skill and templates`.

### Task 9: "Install plugin skill" in Settings › Plugins

**Files:**
- Modify: `Sources/AlloyKit/Plugins/PluginsSection.swift` (Install HStack L29-31), `Sources/AlloyKit/Plugins/PluginCoordinator.swift` (new injected property), `Sources/Alloy/main.swift` (wiring next to L74-79)
- Test: create `Tests/AlloyKitTests/PluginSkillSettingsTests.swift` (model on `SettingsThemeSkillTests.swift`)

**Interfaces:**
- Consumes: Task 7 (`install(sourceFolder:expecting:)`, `status(sourceFolder:)`), Task 8 (`PluginSkill.sourceFolder`).
- Produces: `PluginCoordinator.skillInstallers: [ThemeSkillTarget: ThemeSkillInstaller] = [:]` and `PluginCoordinator.skillSource: URL?`; empty/nil hides the button.

UI (ids `settings.plugins.install-skill`, `settings.plugins.skill-error`): combined status over both targets — `.notInstalled` → `Install plugin skill`; `.current` → disabled `Plugin skill installed`; `.different` → `Update plugin skill…` → confirm `Replace the copy in your skills folder? Changes made to it will be lost.` (Replace / Cancel); hint text `Lets your agents build Alloy plugins with you.`; error `Could not install the plugin skill: <errors joined by "; ">`. Status loads and installs run in `Task.detached`. Writes only on click.

- [ ] **Step 1: Failing tests** — button hidden without installers; install writes both targets under an injected home and the template scripts are executable; current → disabled label; different → confirm then replace.
- [ ] **Step 2–4:** run → FAIL, implement, → PASS.
- [ ] **Step 5: Docs** — `docs/plugins.md`: "Building a plugin" section (the skill, the button, `plugin check` usage, exit codes, `--json`); README one line.
- [ ] **Step 6: Final verification** — `swift build`, `swift build --build-tests`, full `swift test` (report results; environmental timeouts noted separately), `swiftlint lint --quiet` on changed files, `scripts/bundle-macos.sh` succeeds.
- [ ] **Step 7: Commit** `Alloy: update - Plugins: Install plugin skill in Settings`.
