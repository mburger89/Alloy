# Hermes Agent Preset Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Hermes Agent is a built-in ACP agent in Alloy, documented, with `.hermes/` protected.

**Architecture:** One new `AgentDefinition` in `AgentPresets.all`; detection, secrets, login card and history reuse the
existing ACP paths. One name added to `ACPPathPolicy.protectedDirectoryNames`. Docs updated.

**Tech Stack:** Swift 6, SwiftPM, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-01-hermes-agent-design.md`

## Global Constraints

- Preset: id `hermes`, name `Hermes Agent`, command `hermes`, args `["acp"]`, installHint
  `curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash`, `isPreset: true`, appended after Goose.
- Do not touch the uncommitted `Package.swift` change already in the working tree; never stage it.
- Commit messages follow the repo style: `Alloy: update - <summary>` ending with
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

- Hermes installed only in `~/.local/bin` (not on the login PATH): `CommandLocator` already checks `~/.local/bin`; the
  detector test below pins that Hermes keeps `["acp"]` (no Gemini-style probing).
- A project that has its own `.hermes/` folder: writes there must ask first (protected-path test).

---

### Task 1: Hermes preset, protected folder, docs

**Files:**
- Modify: `Sources/AlloyCore/Agents/AgentPresets.swift` (append to `all`)
- Modify: `Sources/AlloyCore/Agents/ACPPathPolicy.swift:30` (`protectedDirectoryNames` gains `"hermes"`)
- Modify: `docs/acp.md` (table row after Goose; protected list at lines 49-50 gains `.hermes/`; new section)
- Modify: `README.md:5-6` and `README.md:157` (add "Hermes Agent" after Goose)
- Test: `Tests/AlloyCoreTests/AgentPresetTests.swift`, `Tests/AlloyCoreTests/AgentDetectorTests.swift`,
  `Tests/AlloyACPTests/FileServiceTests.swift`

**Interfaces:**
- Produces: `AgentPresets.preset(id: "hermes")` returning the definition above.

- [ ] **Step 1: Write the failing tests**

In `AgentPresetTests.presetsHaveSpecCommands`:
```swift
#expect(AgentPresets.all.map(\.id) == ["codex", "gemini", "opencode", "goose", "hermes"])
#expect(line("hermes") == "hermes acp")
#expect(AgentPresets.preset(id: "hermes")?.name == "Hermes Agent")
#expect(AgentPresets.preset(id: "hermes")?.installHint == "curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash")
```
In `AgentDetectorTests.geminiFallsBackToExperimentalAcpWhenAcpRejected`, next to the goose line:
```swift
let hermes = AgentPresets.preset(id: "hermes")!
#expect(AgentDetector(helpRunner: { _ in "x" }).launchArgs(for: hermes, executable: url) == ["acp"])
```
In `FileServiceTests.protectedPaths`, add `".hermes/x"` to the protected list.

- [ ] **Step 2: Run and see them fail**

Run: `swift test --filter "AgentPresetTests|AgentDetectorTests|FileServiceTests"`
Expected: FAIL (no `hermes` preset; `.hermes/x` not protected).

- [ ] **Step 3: Implement** the preset entry and the `"hermes"` protected name.

- [ ] **Step 4: Run and see them pass**

Run: `swift test --filter "AgentPresetTests|AgentDetectorTests|FileServiceTests"` — Expected: PASS.

- [ ] **Step 5: Docs**

- `docs/acp.md` table row: `| Hermes Agent | \`hermes acp\` | \`curl -fsSL https://hermes-agent.nousresearch.com/install.sh \| bash\` |`
- Protected list: add `.hermes/` after `.gemini/`.
- New section `## Your own model server` after "Secrets", in the doc's plain style, saying: agents that accept a
  custom OpenAI-compatible endpoint can drive your own server (vLLM, SGLang, LM Studio). For Hermes, run
  `hermes model` and choose "Custom endpoint", or put this in `~/.hermes/config.yaml`:
  ```yaml
  model:
    provider: custom
    default: <model name the server serves>
    base_url: http://<server>:8000/v1
    key_env: MY_SERVER_API_KEY   # optional; store the value under Secrets for Hermes Agent
  ```
  Hermes needs a model with at least 64K context. vLLM only returns tool calls when started with
  `--enable-auto-tool-choice --tool-call-parser <parser for your model>`.
- `README.md`: "Codex, Gemini CLI, OpenCode, Goose, Hermes Agent and custom agents" in both places.

- [ ] **Step 6: Full verification**

Run: `swift build` then `swift test` — Expected: build succeeds, all tests pass. If SwiftLint is installed
(`command -v swiftlint`), `swiftlint lint --quiet` on the changed Swift files reports nothing new.

- [ ] **Step 7: Commit** (only the files above; not `Package.swift`)

```bash
git add Sources/AlloyCore/Agents/AgentPresets.swift Sources/AlloyCore/Agents/ACPPathPolicy.swift \
  Tests/AlloyCoreTests/AgentPresetTests.swift Tests/AlloyCoreTests/AgentDetectorTests.swift \
  Tests/AlloyACPTests/FileServiceTests.swift docs/acp.md README.md \
  docs/superpowers/specs/2026-12-01-hermes-agent-design.md docs/superpowers/plans/2026-12-01-hermes-agent.md
git commit -m "Alloy: update - Agents: Hermes Agent preset (hermes acp), .hermes/ protected, own-model-server docs"
```
