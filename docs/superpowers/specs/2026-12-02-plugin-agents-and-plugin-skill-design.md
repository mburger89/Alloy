# Plugin agents and the plugin-building skill — design

Discussed with the owner on 2026-12-01/02. Two parts, shipped in this order: Part A (plugins can contribute agents),
then Part B (an `alloy-plugin` skill plus `alloy plugin check`).

## Why

A user who runs their own vLLM server asked for an OpenAI-compatible "harness" in Alloy. The owner promised it as an
optional plugin. Rather than special-case that, any author should be able to package an agent as an Alloy plugin:
conform to the plugin structure, install it, and the agent works in Alloy next to Claude, Codex, Hermes and the rest.
The owner's own Swift agent for OpenAI-compatible servers will be the first plugin of this kind (separate design,
later). Authors ship either their own agent program or a wrapper around a CLI they already installed; both must work.

The skill exists so people (and their coding agents) hit the ground running when building any Alloy plugin.

## Goals

1. A plugin's manifest can list agents. Once the plugin is enabled, each appears in the New Session menu and Settings ›
   Agents and runs like any ACP agent (chat, permission cards, file ledger, overlap warnings, shared notes, history).
2. The agent's command is either a program inside the plugin folder or a command on the login PATH.
3. The plugin's settings (including Keychain secrets) reach the agent as environment variables, so "server URL, model,
   API key" needs no new UI.
4. A skill, `alloy-plugin`, guides an agent through designing, scaffolding, checking and installing any Alloy plugin.
5. `Alloy plugin check <folder>` validates a plugin folder with Alloy's real loader and prints what is wrong.

## Non-goals

- Alloy's own agent for OpenAI-compatible servers (separate design).
- A plugin marketplace, publishing, signing, or live reload while editing a plugin.
- Building plugin code at install time. Alloy never compiles or runs an install script.
- Agents that speak anything but ACP v1 over stdio.

## Anti-goals

- An agent command running without the user having seen and approved that exact command line.
- Secret values in `settings.json`, history, logs or error text (same rule as agent and plugin secrets today).
- A plugin agent shadowing or impersonating a built-in or custom agent.
- Silent failure: a plugin agent that can't start must say why in the chat, as built-in agents do.

## Approaches

- **(picked) A. Declarative `contributes.agents`, launched by Alloy.** The manifest lists agents; Alloy starts each
  through the existing ACP path, exactly like built-in agents. Mirrors how `languageServers` already work (needs
  `process.spawn`, the user approves the exact command lines, a changed line switches the plugin off until re-approved).
- (rejected) B. The scripted plugin's `main` process is the agent. Mixes the plugin JSON-RPC protocol with ACP on one
  pipe and puts the agent in the plugin sandbox, which forbids the shell commands agents need.
- (rejected) C. A running plugin registers agents at runtime. The plugin must run at every launch just to fill the
  menu; more moving parts for nothing A cannot do.

Shipping: an author who writes their own agent commits the built program into the plugin's git tag (Install from git
already clones a tag); a wrapper ships a script plus an `installHint` for the CLI it needs. No build step.

## Part A: plugin agents

### Manifest

New contribution `agents`, an array. Needs `process.spawn` (manifest error otherwise, as for `languageServers`).

```json
"contributes": {
  "settings": [
    {"key": "baseURL", "title": "Server URL", "type": "string", "env": "MYAGENT_BASE_URL"},
    {"key": "apiKey", "title": "API key", "type": "secret", "env": "MYAGENT_API_KEY"}
  ],
  "agents": [
    {"id": "local", "name": "My Local Agent", "command": "bin/myagent", "args": ["--acp"],
     "env": {"MYAGENT_LOG": "warn"}, "installHint": null}
  ]
}
```

| Key | Rule |
| --- | --- |
| `id` | `^[a-z0-9-]{1,40}$`, unique within the plugin. |
| `name` | 1 to 60 characters after trimming; shown in menus. Refused (manifest error) when it equals, ignoring case and surrounding spaces, "Claude", "Claude Code" or any preset's `name` (Codex, Gemini CLI, OpenCode, Goose, Hermes Agent). |
| `command` | Load checks only the shape: a string containing `/` is a relative path inside the plugin folder (absolute paths, `..` and symlinks resolving outside the folder are errors); a bare name (no `/`) is a folder file when one by that name exists there, else a command on the login PATH (and `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, as built-in agents are) — the same resolution order as `main`. Existence and the executable bit are **not** load errors for agents: a missing or non-executable folder file, or a PATH command that isn't installed, is reported by detection (greyed agent, row note, `plugin check` warning). |
| `args` | Optional string array. |
| `env` | Optional object of plain variables. Names follow the plugin env-name rule below. Not checked with `EnvVar.looksSecret` (`MAX_TOKENS` must work); `plugin check` warns when a name looks secret, pointing at a `secret` setting. |
| `installHint` | Optional string, shown when a PATH command is missing (wrappers). |

No agent field may hold a control character (manifest error), matching task commands.

Settings: every setting type gains an optional `env` (today only `secret` has one). A setting with `env` is passed to
**every agent of that plugin** as that variable: `bool` as `true`/`false`, `number` in its JSON form, `string` and
`enum` as is, `secret` read from the plugin's Keychain service (`dev.alloy.plugin-secret`) at launch only. A setting
without a value and without a default is left out. Manifest `env` entries are applied first, settings override them.
Two settings mapping to the same variable is a manifest error. Settings without `env` keep today's behaviour. A
non-secret setting whose env name looks secret is allowed (its value lives in `settings.json`, the author's choice);
`plugin check` warns about it.

**Env-name rule** (manifest agent `env` and every setting `env`): the existing `isAllowedSecretEnv` rule (upper-case
`[A-Z][A-Z0-9_]{0,63}`; not `PATH`, `HOME`, `LANG`, `TMPDIR`, `SHELL`, `USER`; no `ALLOY_`, `DYLD_`, `LD_` prefix),
plus a deny list of variables that change which code runs: `NODE_OPTIONS`, `NODE_PATH`, `PYTHONPATH`,
`PYTHONSTARTUP`, `PYTHONHOME`, `PERL5LIB`, `PERL5OPT`, `RUBYOPT`, `RUBYLIB`, `BASH_ENV`, `ENV`, `ZDOTDIR`,
`JAVA_TOOL_OPTIONS`, `GIT_EXEC_PATH`. Breaking it is a manifest error naming the variable.

### Identity

- A plugin agent's id is `<plugin id>/<agent id>`, e.g. `dev.example.myagent/local`. The `/` cannot occur in preset
  ids or in plugin ids, so it never collides; custom agent ids that contain `/` are refused from now on by
  `saveAgent`. (Builder: check the Keychain account format `<agent id>/<VARIABLE>` used by `AgentSecretStore`;
  plugin agents do not use the agent secret store at all — their secrets are plugin secrets — so the account format
  is untouched, but the Agents › "Add secret" picker must not list plugin agents.)
- Display: the New Session menu lists plugin agents after the built-in and custom ones as `<name> (<plugin name>)`;
  Settings › Agents shows `<name>` with "from <plugin name>" under it. A plugin agent whose name equals a custom
  agent's name is allowed (the plugin suffix tells them apart).

### Approval and lifecycle

- The enable prompt lists each agent as `Runs agent: <command> <args>` (shell-quoted, like the other lines), and the
  agent lines join `commandLines(_:)`, so `commandsHash` covers them. Each agent's approved line also carries its
  manifest `env` (sorted `NAME=value` pairs) and the sorted names of the setting variables it will receive, and the
  prompt shows them (`Runs agent: <command> <args>` then `  with MYAGENT_LOG=warn, MYAGENT_BASE_URL (setting), …`).
  Changing an agent's command, args, manifest env or the set of setting variable names in an update switches the
  plugin off until approved again ("The commands it runs changed. Switch it off and on to approve them.").
  Changing `name` or a setting's *value* does not need re-approval.
- Effective plugin agents = agents of plugins that pass the same checks that gate language servers today (enabled,
  API version, grants, commands approved, not disabled after crashes). `PluginCoordinator` pushes them to the
  workspace; `Workspace.agentDefinitions()` returns presets, then plugin agents, then custom agents.
- Detection uses `AgentDetector` (a folder command is checked for the executable bit, a PATH command is looked up).
  Missing → greyed in Settings › Agents with `installHint` if any, and "was not found" in chat on send, as today.
- A plugin agent runs unsandboxed with the user's file access, like every other agent. The enable prompt for a
  plugin with agents adds: "Its agents run with your account's file access, like other agents."
- Disabling or removing the plugin removes its agents from menus at once. A live session of that agent keeps running
  until it ends or is restarted; on its next start (send, restart, restore) it fails with the notice
  "<name> is no longer available: its plugin is off or removed." History stays readable. If the default agent was a
  plugin agent that is gone, Command-N falls back to Claude (the stored choice is kept, so re-enabling restores it).
- A plugin whose folder agent command is not executable is still enableable; the agent shows as not found with the
  note "bin/myagent is not executable" in the plugin's row.

### Tests (Part A)

Manifest loader (valid agent; each rule's error; `process.spawn` required; reserved agent names refused; env-name rule
and deny list; `MAX_TOKENS` accepted; duplicate setting env refused; a missing agent file is not a load error);
Install from folder installs under the manifest id; command-line approval hash includes agents; effective list honours every gate; agent id
format; env assembly (manifest env, typed settings, secret from store, missing values left out, secret never in
settings or logs); detection of folder vs PATH commands; removed plugin → notice on next start and default falls back.
An end-to-end test drives `AlloyFakeACP` as a plugin agent from a fixture plugin folder.

### Docs (Part A)

`docs/plugins.md`: `agents` row in Contributions, `env` on all settings, an "Agents" section (approval, identity,
lifecycle, env). `docs/acp.md`: "Agents from plugins" paragraph. README: one line.

## Part B: the `alloy-plugin` skill and `plugin check`

### `Alloy plugin check <folder>`

- Handled at the top of `Sources/Alloy/main.swift` when the arguments are exactly `plugin check <folder>`, before any
  window, settings or theme work; it never opens the UI. Exit code 0 when the plugin loads, 1 when it does not,
  2 on usage error.
- Runs `PluginManifestLoader` on the folder, unchanged: the loader stops at its first error, so check prints that one
  `error: <text>` (with a line telling the user to fix it and run check again) and no warnings. The loader's error
  model is not rewritten. `main` missing or not executable stays a load error, as today.
- Install from folder changes: it installs under `<manifest id>` whatever the source folder is called (today it copies
  under the source name, so a working copy not named after its id is refused). Check therefore loads the folder as if
  it were named after its id, and "check says ok" means Install will accept it.
- When the manifest loads, check prints `warning: <text>` for:
  - an agent command inside the folder that is missing or not executable;
  - an agent or setting env name that looks secret (see Part A);
  - a PATH command (agent, language server, task) not found on the login PATH (with its `installHint` if any);
  - a theme file that does not parse;
  - permissions the manifest declares that no contribution or `main` needs (informational).
  Last line: `ok: <id> <version>` or `failed`.
- `--json` prints `{ok, id, version, errors: [..], warnings: [..]}` for agents to read.
- How to run it is documented with the full path, `/Applications/Alloy.app/Contents/MacOS/Alloy plugin check <dir>`;
  no shell command is installed.

### The skill

- Source of truth is the folder `docs/skills/alloy-plugin/` (`SKILL.md`, `reference/`, `templates/`), unlike
  `alloy-theme` whose text lives in Swift strings: the templates hold executable scripts and are too large for
  strings. The folder is a SwiftPM resource (`.copy`) of the target that owns the installer, so it lands in a
  `.bundle` that `scripts/bundle-macos.sh` already copies into `Contents/Resources`.
- The installer (the `ThemeSkillInstaller` mechanism, generalised to take a skill name and a source folder) copies the
  tree into `~/.claude/skills/alloy-plugin` and `~/.agents/skills/alloy-plugin` **preserving file modes**, so an
  installed template still passes `plugin check`. Installed from a new "Install plugin skill" button in Settings ›
  Plugins, with the same status text and the same "only when the user clicks" rule. `SKILL.md` also tells the agent
  to `chmod +x` scripts it creates in a new plugin.
- `SKILL.md` content: when to use it; ask the user what the plugin should do before scaffolding; a decision guide
  (theme → declarative `themes`; language server → `languageServers`; run a tool → `taskCommands`; buttons, panels,
  logic → scripted `main`; give agents tools → `mcpTools`; a whole agent → `agents`, wrapper or own program); the
  manifest rules condensed from `docs/plugins.md` with a link to it as the source of truth; permissions and the macOS
  sandbox gotchas (scratch `TMPDIR`, no project writes except `project/write`, `network` and `process.spawn` need the
  sandbox); always run `plugin check` and fix every error before telling the user to install; how to install (folder
  or git tag) and where logs show.
- Templates (each a complete folder that passes `plugin check`): `theme`, `language-server`, `task-commands`,
  `scripted-node` (command + panel + MCP tool), `scripted-python`, `agent-wrapper` (a script that execs an installed
  CLI in ACP mode with settings mapped to its config; uses Hermes as the worked example), `agent-own` (a minimal
  ACP agent skeleton: `initialize`, `session/new`, `session/prompt` streaming `agent_message_chunk`, plus notes on
  `fs/*` and `session/request_permission`; language left to the builder — pick one with an official ACP SDK).
- The skill names no Claude-only tool names (same rule as `alloy-theme`).
- A test checks every template folder passes the loader (loaded as named after its id) with no errors, and that
  installing the skill into a temp home keeps every template script executable, so templates cannot rot.

## Left to the builder

File layout inside AlloyPlugins/AlloyKit, how the coordinator hands agents to the workspace (closure, setter or
observation), exact Settings › Agents row layout, wording not fixed above, and the language of the `agent-own`
template.
