# Manifest reference (condensed)

Source of truth: Alloy's `docs/plugins.md`. This is a summary of the rules a plugin author trips over; run
`/Applications/Alloy.app/Contents/MacOS/Alloy plugin check <dir>` for the final word.

The file is `alloy-plugin.json`, a UTF-8 JSON object of at most 256 KiB. Unknown keys are errors.

```json
{
  "id": "dev.example.tool",
  "name": "Example",
  "version": "1.2.3",
  "apiVersion": 1,
  "description": "What it does.",
  "main": { "command": "run.sh", "args": [] },
  "permissions": ["project.read"],
  "activationEvents": ["onCommand:hello"],
  "contributes": {}
}
```

| Key | Rule |
| --- | --- |
| `id` | 1 to 100 characters of `[a-z0-9.-]`, at least one `.`, no leading or trailing `.`, no `..`. |
| `name` | 1 to 60 characters after trimming. |
| `version` | `major.minor.patch`, optionally `-prerelease`. |
| `apiVersion` | Integer of 1 or more (default 1). Alloy speaks 1. |
| `description` | Optional text. |
| `main` | `{command, args?}`. A file inside the folder (relative path, executable, must stay inside) or a bare interpreter name on the login `PATH` (`node`, `python3`). Absolute paths are refused. Without `main` the plugin is declarative. |
| `permissions` | `project.read`, `project.write`, `network`, `process.spawn`, `sessions.read`, `mcp.tools`. |
| `activationEvents` | `onCommand:<id>`, `onLanguage:<id>`, `onPanel:<id>`, `onMcpTool:<name>`, `onStartup`. |
| `contributes` | Only the keys below. |

## Contributions

| Key | Shape | Needs |
| --- | --- | --- |
| `themes` | `[{path}]`, a relative `.json` path inside the folder (theme file format: Alloy's `docs/themes.md`) | |
| `languageServers` | `{<id>: {name?, command, arguments?, extensions, languageID?, ...}}`, ids `^[a-z0-9-]{1,64}$`; same object as `settings.json`'s `languageServers` | `process.spawn` |
| `settings` | `[{key, title, type, options?, default?, env?}]`; type `bool`, `string`, `number`, `enum` (needs non-empty `options`) or `secret` (needs `env`, no `default`); key `^[A-Za-z][A-Za-z0-9_.-]{0,63}$` | |
| `agents` | `[{id, name, command, args?, env?, installHint?}]` | `process.spawn` |
| `commands` | `[{id, title, shortcut?, menu?: "plugins", when?}]`; `when` is `always`, `codeMode`, `editorFocused` or `language:<id>`; a shortcut needs Command, Control or Option (or is an F-key) | `main` |
| `taskCommands` | `[{id, title, command, args?, cwd?}]`; typed into a new terminal tab in the project; `cwd` is relative and stays inside the project; no control characters in any field | `process.spawn` |
| `panels` | `[{id, title}]`; a tab in the Code sidebar | `main` |
| `mcpTools` | `[{name, description, inputSchema}]`; name `^[a-z0-9_]{1,40}$`; `inputSchema.type` is `"object"` | `main`, `mcp.tools` |

Command, task and panel ids match `^[A-Za-z0-9_-]{1,64}$` and are unique within their kind.

## Agents

Each agent runs over ACP v1 (newline-delimited JSON-RPC on stdio) and appears in the New Session menu and Settings.

- `id`: `^[a-z0-9-]{1,40}$`, unique within the plugin. Alloy names it `<plugin id>/<agent id>`.
- `name`: 1 to 60 characters. Refused when it equals (ignoring case and surrounding spaces) `Claude`, `Claude Code`,
  `Codex`, `Gemini CLI`, `OpenCode`, `Goose` or `Hermes Agent`.
- `command`: a string with `/` is a path inside the plugin folder; a bare name is a file in the folder when one exists,
  otherwise a command on the login `PATH` (and `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`). A bare name must
  match `^[A-Za-z0-9._-]+$`. A missing or non-executable command is not a manifest error: the agent shows as not found.
- `args`, `installHint`: optional. `env`: optional object of plain variables.
- No field may hold a control character.

### Environment

Every setting type accepts an optional `env`. A setting with `env` reaches every agent of the plugin as that variable:
`bool` as `true`/`false`, `number` in JSON form, `string` and `enum` as they are, `secret` from the Keychain when the
agent starts. A setting with no value and no default is left out. Manifest `env` is applied first, settings override it.
Two settings naming one variable is an error.

Env-name rule (agent `env` and every setting `env`): `[A-Z][A-Z0-9_]{0,63}`; not `PATH`, `HOME`, `LANG`, `TMPDIR`,
`SHELL`, `USER`; no `ALLOY_`, `DYLD_` or `LD_` prefix; none of `NODE_OPTIONS`, `NODE_PATH`, `PYTHONPATH`,
`PYTHONSTARTUP`, `PYTHONHOME`, `PERL5LIB`, `PERL5OPT`, `RUBYOPT`, `RUBYLIB`, `BASH_ENV`, `ENV`, `ZDOTDIR`,
`JAVA_TOOL_OPTIONS`, `GIT_EXEC_PATH`. Use a `secret` setting for tokens and keys, never a plain `env` value.

### Approval

The enable prompt lists each agent as `Runs agent: <command> <args>` with its `env` and setting variable names. An
update that changes an agent's command, args, `env` or setting variable names is switched off until the user approves
again. The same holds for changes to a language server's or task command's command or args. Renaming an agent or changing a setting's value needs no approval.

## Scripted plugins

- Alloy starts the process on an activation event, in the plugin folder, with a minimal environment (`PATH`, `HOME`,
  `LANG`, `TMPDIR`, `ALLOY_PLUGIN_ID` and its own secret variables).
- Messages are `Content-Length` framed JSON-RPC 2.0 on stdin and stdout; stderr is the log.
- `initialize {apiVersion, pluginId, grants, settings, root}` is answered with `{apiVersion: 1}`; then the notification
  `initialized`. Exit when stdin closes.
- `commands/execute {command}` runs a contributed command (request). `panel/opened {panelId}` and `panel/closed`
  (notifications); draw with the notification `panel/render {panelId, tree}`; widgets send `panel/event`.
- Panel node types: `text`, `button`, `toggle`, `textField`, `picker`, `list`, `vstack`, `hstack`, `divider`; every node
  has a `type` and a `key` that is unique in the panel; at most 300 elements and 16 levels.
- `mcp/call {tool, arguments}` is answered with `{text, isError?}` within 10 seconds.
- `window/showMessage {type, message}` shows a notice (one per five seconds).
- With `project.read`: `document/opened`, `document/saved`, `document/closed` events, `document/text`, `project/read`.
  With `project.write`: `project/write {path, text}`. `state/get` and `state/set` need no permission (64 KiB).
- Budgets: at most 8 plugins run; idle for ten minutes stops one; 500 MiB or 90% of a core kills it; three crashes in
  ten minutes switch it off.

## Checking

`/Applications/Alloy.app/Contents/MacOS/Alloy plugin check [--json] <folder>`: exit 0 ok, 1 failed, 2 usage. The last
line is `ok: <id> <version>` or `failed`. It warns about missing or non-executable agent scripts, PATH commands that are
not installed, theme files that do not parse, secret-looking env names and permissions nothing uses.
