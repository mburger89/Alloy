---
name: alloy-plugin
description: "Build an Alloy plugin: a theme, language server, task command, scripted panel or tool, or a whole ACP agent. Ask what it should do, scaffold from a template, run plugin check and install it."
---

# Building an Alloy plugin

Alloy is a code editor. A plugin is a folder with an `alloy-plugin.json` manifest. Declarative plugins (no `main`) add
themes, language servers, settings, task commands and agents; Alloy launches everything itself. Scripted plugins
(with `main`) add commands, panels and MCP tools through an out-of-process JSON-RPC child.

The manifest rules live in `reference/manifest.md`, condensed. The source of truth is Alloy's own `docs/plugins.md`
(in the Alloy repository); when the two disagree, `plugin check` is the judge.

## 1. Ask first

Before you scaffold anything, ask the user what the plugin should do, and whenever a choice is unclear. Do not guess.
Useful questions: what should the user see or run in Alloy; does it need the network, the project's files, or other
programs; will it be shared (a git tag) or only used locally.

## 2. Pick the kind

| The plugin should... | Use | Template |
| --- | --- | --- |
| colour the app | `contributes.themes` | `templates/theme` |
| add a language server | `contributes.languageServers` (needs `process.spawn`) | `templates/language-server` |
| run a tool in the terminal | `contributes.taskCommands` (needs `process.spawn`) | `templates/task-commands` |
| add buttons, a sidebar panel or logic | scripted: `main` plus `commands` / `panels` | `templates/scripted-node`, `templates/scripted-python` |
| give agents tools | scripted: `main`, `mcp.tools` and `contributes.mcpTools` | `templates/scripted-node` |
| add a whole agent that wraps a CLI the user installs | `contributes.agents` | `templates/agent-wrapper` |
| add a whole agent you write | `contributes.agents` | `templates/agent-own` |

Prefer the declarative kinds: nothing of the plugin runs inside a sandbox it can trip over. Settings (`bool`, `string`,
`number`, `enum`, `secret`) can be added to any plugin.

## 3. Scaffold

Copy the matching `templates/<name>` folder into a new working folder, then change the `id` (reverse-DNS style, for
example `dev.yourname.tool`), `name`, `version` and `description`. Each template is a complete plugin that passes
`plugin check`. When you install a plugin, Alloy files it under its manifest `id`, so the working folder may have any
name.

Every script you create must be executable: `chmod +x bin/<script>`. A `main` or in-folder agent command that is not
executable is refused (agents only warn, and the agent shows as not found).

## 4. Rules that bite

- Unknown manifest keys are errors. The manifest is at most 256 KiB of UTF-8 JSON.
- `main.command` and agent commands: a path with `/` stays inside the folder (no absolute paths, no `..`, no symlinks
  leaving it). A bare name is a file in the folder or a command on the login shell's `PATH`.
- A scripted plugin runs in a macOS sandbox built from its permissions. It may read its own folder and the system
  folders, and write only its scratch folder (`TMPDIR`). It never writes the project directly: use `project/write`
  (needs `project.write`). Reading the project needs `project.read`. `network` and `process.spawn` are what allow
  outbound connections and starting other programs, and a scripted plugin that asks for them cannot run without the
  sandbox. A plugin that writes a log must write it under `TMPDIR`.
- The sandbox reads the system folders (`/usr/bin`, `/opt/homebrew`, `/usr/local`) and the interpreter a `#!` line
  names. If a plugin using an interpreter from elsewhere (nvm, pyenv) will not start, read its log and prefer the
  system `python3` or a Homebrew `node`.
- Scripted messages are `Content-Length` framed JSON-RPC 2.0 on stdin and stdout; stderr is the log. Answer
  `initialize` with `apiVersion: 1` and exit when stdin closes. Nothing else may be printed to stdout.
- Agents run outside the sandbox with the user's file access and speak ACP v1 over stdio, newline-delimited JSON-RPC
  (not `Content-Length` frames). An agent `name` may not be `Claude`, `Claude Code`, `Codex`, `Gemini CLI`, `OpenCode`,
  `Goose` or `Hermes Agent`.
- Settings with `env` reach every agent of the plugin as environment variables; `secret` values come from the Keychain
  and never touch `settings.json`, logs or error text. Never write a secret value into the manifest or a script.
- Alloy shows the user the exact commands a plugin will run when they enable it, and asks again when they change.

## 5. Check, then install

Always run the checker and fix every error before you tell the user to install:

```
/Applications/Alloy.app/Contents/MacOS/Alloy plugin check <plugin-folder>
/Applications/Alloy.app/Contents/MacOS/Alloy plugin check --json <plugin-folder>
```

It loads the folder with Alloy's real loader. Exit code 0 means ok (the last line reads `ok: <id> <version>`), 1 means
failed (errors are printed first; the loader stops at the first one, so fix it and run again), 2 is a usage error.
`--json` prints `{ok, id, version, errors, warnings}`. Read the warnings too: a missing script, a command that is not
installed, a theme that does not parse, a variable name that looks like a secret, a permission nothing uses.

Then tell the user how to install it:

- From a folder: Settings, Plugins, **Install...**, pick the folder with `alloy-plugin.json`. It is listed as disabled;
  switching it on opens a prompt with the permissions and exact commands, and **Enable and grant** approves them.
- From git: tag a release (`git tag 1.0.0`, push the tag), then in Settings, Plugins enter the git URL and the tag and
  press **Install from git**. The tag must contain the finished plugin; Alloy never builds or installs dependencies, so
  commit built programs and bundle dependencies into one file.

## 6. When it does not work

- A scripted plugin's row in Settings, Plugins has a **Log** button: the tail of its stderr and the last error Alloy
  recorded. Secrets are redacted there.
- "needs new permissions" means a grant was revoked or an update asked for more; switch it off and on again to approve.
- "sandbox unavailable" means a path the sandbox would have to open is unsafe (the home folder or a top-level folder),
  or `/usr/bin/sandbox-exec` is missing.
- An agent shown as not found has a missing or non-executable command; the row says which. Check `installHint`.
- Three crashes in ten minutes switch a scripted plugin off until the user turns it on.

Do not claim a plugin works until `plugin check` printed `ok`. If you cannot run it, say so.
