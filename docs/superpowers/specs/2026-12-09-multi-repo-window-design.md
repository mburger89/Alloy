# Several repos in one window

Date: 2026-12-09. Status: approved by the user 2026-12-09.

## Why

The user usually works on several things at once, in different repos. Today one Alloy window holds exactly one repo. A second repo means a second window, which is a separate Alloy process. Every agent you start lives in a window you may not be looking at, so a session waiting for approval in another repo stays out of sight until you go and look.

The point of this change is one place where you can see every agent you have running, in every repo, and get to any of them in one click.

## What the user decided

- **Approach A** (picked over a window switcher and a VS Code-style multi-folder workspace): one window holds several repos. The sidebar lists the repos, each with its sessions. Choosing a repo switches the whole window to it.
- **⌘O (Open Folder) adds** the folder to the current window, or switches to it if it is already open there. It no longer opens a new window or replaces the current repo. A repo is removed with **Close Repo**.
- Earlier rulings that still apply:
  - New Window (⌥⌘N) stays. It opens an empty window in a new process.
  - Opening a folder with no open sessions auto-creates a dormant "Session 1" with the composer focused. It is opened, not started (2026-12-07).
  - No spawning at open. Alloy must stay fast and light.

## Goals

1. A window holds any number of local repos. The sidebar shows each repo's name with its sessions underneath. Each session row shows its status (Working…, Needs approval, Ready, …) as it does today.
2. Choosing a repo, or a session in another repo, switches the whole window to that repo: the file tree, editor tabs and splits, the terminal panel, the git panel, Changed Files, the chat, the composer and the window title.
3. Each repo keeps its own state while you are elsewhere:
   - its editor tabs and scroll positions;
   - its terminals, which keep running;
   - Chat or Code mode;
   - its selected session.

   Switching back finds everything as you left it.
4. Repos you are not looking at keep working. A started agent carries on, streams, edits files and can ask for approval. Its status shows in the sidebar.
5. A repo you open but never use costs almost nothing. Nothing is spawned and nothing is polled until you look at it or send a prompt.
6. On relaunch, the window reopens the same set of repos and the repo that was showing. All sessions come back dormant, as today.

## Non-goals

- **Remote repos in the same window.** That is stage 2, a separate plan. In stage 1, Connect to Server and remote recents keep opening their own window, exactly as today. A remote window stays one repo.
- **Sharing notes between repos.** That is unchanged. Notes stay per repo unless the existing `shareAcrossProjects` setting is on, and that setting keeps working as it does now.
- **A combined file tree, search, git or Changed Files across repos.** Each of these always shows the current repo only.
- **Reordering repos by drag.** The order is the order in which repos were opened.
- **Preventing the same folder from opening in two windows.** No such lock exists today, and this change doesn't add one. Within one window, opening a repo that is already open switches to it.

## Anti-goals (a failure even if it works)

- Switching repos rebuilds the screen and loses terminals, editor state or scroll. Today's in-place swap does exactly that: `AlloyScreen` is keyed to the workspace identity in `LauncherView.swift:275-285`.
- Opening five repos makes the app slower or heavier while you work in one of them. That covers typing latency, idle CPU and memory.
- A permission request in a background repo is invisible. It must show in that session's row.
- Settings changed in one repo silently don't apply to the others, or two repos overwrite each other's settings on disk.
- Quitting with an agent running in a background repo loses its work or skips the busy-sessions warning.

## How it works today (from the code)

- One process holds one `LauncherModel.workspace` (`AlloyKit/LauncherView.swift:9`), one `CommandCenter` and one `ThemeController` (`Alloy/main.swift:157,193`).
- `makeWorkspace(root:)` (`main.swift:49-81`) starts everything eagerly:
  - the FSEvents watcher;
  - git status;
  - the LSP coordinator;
  - agent detection.
- `restore()` (`Workspace.swift:3481`) also starts a loopback MCP listener per workspace.
- `makeScratchWorkspace` (`main.swift:87-111`) already defers git, LSP and the watcher until they are needed. That is the pattern to reuse.
- `CommandCenter.bind(_:)` already re-points every command at a different workspace (`BuiltinCommands.swift:20`, `current = { center?.workspace }`). So does `PluginCoordinator.bind`.
- Settings live on each `Workspace` and are saved to the one shared settings.json (`Workspace.swift:969-994`).
- `TerminalPanelStore`, `CodePanelStore`, `SessionUIStore` and the split stores are `@State` on `AlloyScreen` (`RootView.swift:134`).
- Shutdown, the update controller's busy check and the alerts (`sessionPrompt`, `untitledPrompt`) all read the single `model.workspace` (`LauncherView.swift:58-210, 308-327`; `main.swift:256-275`).

## Design

### The window model

`LauncherModel` holds an ordered list of open repos and the current one, instead of a single workspace. Each open repo is a `Workspace` plus the screen-level stores that today are `@State` on `AlloyScreen`:
- terminal panel;
- code panel;
- session UI;
- splits;
- any other per-screen state the builder finds.

Those stores move out of view `@State` into this per-repo holder. Then switching repos swaps what the screen renders without destroying any repo's state.

Rendering is the builder's choice, under one rule: switching must neither rebuild nor tear down the other repo's stores or terminals. The builder can keep one `AlloyScreen` per repo and show only the current one, or keep one screen and re-point it at the current repo's stores. Measure both if it isn't obvious.

### One owner for window-wide things

These move to the window level, one copy, shared by all repos:
- **Settings.** One in-memory copy. Every repo's `Workspace.settings` reads from it, and every change goes to every repo, as a theme change already reaches the whole window. Only one writer saves settings.json.
- **The theme controller.** One. It applies to every repo, not just the last one bound.
- **The command center.** It is bound to the current repo. Switching calls `bind`. Callbacks a repo installed must not keep firing for a repo that isn't current, where that would be wrong; the builder audits `CommandCenter.bind` and `PluginCoordinator.bind` for this.
- **Update controller, shutdown and quit.**
  - The updater's busy check sums sessions across all repos.
  - Quit saves and stops every repo.
  - Today, quit and window close ask about two things only: Untitled tabs with text, then busy terminals (`LauncherView.swift:104-113`). A running agent gets no warning; its transcript is kept and it can be reopened.
  - That behaviour stays (my call: no new running-agent warning in this project). It just covers every repo:
    - the terminal alert counts busy terminals in all repos;
    - an Untitled tab with text in a background repo is asked about with the repo named in the dialog, without switching the window.
- **Alerts.** The session and untitled prompts of the current repo show as today. User-initiated prompts only ever come from the current repo. An agent's permission request in a background repo shows as "Needs approval" on its row; it does not pop a dialog over the repo you are in.

### Lazy repos

A repo is in one of two states:
- **Dormant.** Opened from ⌘O, or restored on relaunch, but never shown and never prompted. It has a `Workspace` with its sessions loaded from disk so the sidebar can list them. It has no watcher, no git status, no LSP, no MCP listener and no agent detection.
- **Live.** It becomes live the first time it is shown, or a session in it is prompted, whichever comes first. Going live starts what `makeWorkspace` starts today.

A live repo stays live until it is closed. Restore every repo dormant except the one that was showing.

Loading a dormant repo's session list must not start the MCP listener. Today `restore()` does both, so split it.

### Sidebar

```
Sessions                    +
▾ alloy               (current, highlighted)
   ● Session 1    Working…
   ● Fix tests    Needs approval
▸ bismuth            ● 1 needs you
   (collapsed)
▾ local-video
   ● Session 1    Ready
```

- Each repo is a header row showing its name, with a disclosure triangle. Its sessions sit under it, with the same rows as today.
- A collapsed repo shows a summary on its header when any of its sessions needs you. That is at least "Needs approval", and it should also cover an agent that stopped with an error.
- Clicking a repo header switches to that repo and keeps its selected session.
- Clicking a session in another repo switches to that repo and selects that session.
- Right-clicking a repo header gives **Close Repo**, Reveal in Finder and Copy Path.
- The **+** button and ⌘N (New Session) act on the current repo.
- The window title is the current repo's name. An unused Untitled window keeps "Untitled".

With one repo open, the sidebar may keep today's look, with no repo header. That is a builder's call, but the header must appear as soon as a second repo opens.

### Code mode

Code mode's sidebar stays Files, Search and Git, for the current repo only. It gets no repo-and-session list. The user ruled on 2026-12-09 that the title-bar menu below is enough.

```
alloy ⌄  ●
┌──────────────────────────────┐
│ ✓ alloy                      │
│   bismuth          ● needs you │
│   local-video                │
│ ──────────────────────────── │
│   Open…                   ⌘O │
└──────────────────────────────┘
```

- The repo name in the title bar becomes a menu button, shown in both modes once a second repo is open.
- The menu lists the open repos in sidebar order, with a check on the current one and "● needs you" on any repo with a session that needs you (the same rule as the collapsed header summary). Choosing one switches to it. The last item is Open… (⌘O).
- A dot beside the name in the title bar shows when any other repo needs you, so it is visible without opening the menu.
- Next Repo, Previous Repo and Switch to Repo… (below) work the same in Code mode.

### Opening and closing

- **⌘O ("Open…", files and folders, several at once), Open Recent and the welcome view's Choose folder…** add to this window. My calls for each case:
  - **A folder:** it is added and shown. If it is already open in this window, the window just switches to it.
  - **Several folders:** all are added, in the order picked. The last one is shown.
  - **A file inside a repo open here:** switch to that repo and open the file.
  - **A file outside every open repo:** add the folder Alloy would open for it today (`openOutsideProject`), switch to it and open the file. This replaces today's new window.
  - An unused Untitled window is replaced by the folder, as today. A used Untitled folder counts as a repo like any other.
- **Opens from outside the app** (`alloy <folder>`, Finder, Dock) still start a new window, as today. Routing them into a running window needs a channel between processes, which is out of scope.
- **Remote recents and Connect to Server** still open a new window (stage 1).
- **Close Repo** works like closing a window today, scoped to that repo:
  - It asks about that repo's Untitled tabs with text and busy terminals, using today's wording.
  - It stops that repo's agents and terminals and saves its state.
  - Closing the current repo switches to the repo listed above it, or the one below if it was first.
  - Closing the last repo leaves the welcome view in the window; it does not close the window.
- **Closing the window (⌘W on the window, or the red button)** closes every repo, with one terminal warning covering all of them.

### Switching by keyboard

Add **Next Repo** and **Previous Repo** commands to the command palette and the Window menu, with shortcuts. The proposed shortcuts are ⌃⌘↓ and ⌃⌘↑ (my call). The builder checks these against the existing keybindings and the terminal's key-capture exceptions, and picks another pair if they clash. The palette also gets **Switch to Repo…**, which lists the open repos.

### Persistence

The settings field that today holds `lastProjectPath` gains a list form: the repo paths in sidebar order and which one was showing. My calls:
- **When it's saved:** whenever the window's set changes (a repo is opened, closed or switched to). Quitting does not save it; it is already current.
- **Who saves:** only a window holding at least one real repo, not an unused Untitled window. With repos in one window, most users have one window. If several windows have repos, the one changed most recently wins, matching today's last-project behaviour.
- **Opening from outside** (user ruling 2026-12-09): opening a folder or file with Alloy from Finder, the Dock or `open -a Alloy` adds it to the running window (switching to it when it is open already). On a cold launch the saved set is restored first and the folder or file is added and shown. Internal new-process launches (New Window, remote projects) still open only their argument in a new window and do not restore the saved set. A batch that arrives during a quit or a Close Repo is ignored. `Info.plist` lists folders and source/text files as document types at `Alternate` rank, so Finder offers Alloy without making it the default.

On a launch with no argument:
- every saved repo that still exists reopens, dormant;
- the one that was showing goes live;
- a missing folder is skipped silently and dropped from the list.

Old settings with only `lastProjectPath` read as a one-repo list.

### Performance and measurements

These are measured before and after, and recorded in `Bench/results/perf-history.jsonl`:
1. **Idle cost of a dormant repo.** Open 5 repos, show 1, and compare against 1 repo: idle CPU, resident memory and the number of child processes. The target is no extra child processes and no idle CPU from dormant repos.
2. **Switch time.** From clicking a repo to its first full frame, both for a live repo and for one going live for the first time.
3. **Typing latency in the current repo** with 4 other repos open, 1 of them with an agent streaming. It must stay within noise of the one-repo figure.

## Testing

- UI tests (Swift Testing, the existing window rig, ScriptedPtySpawner, never a real shell):
  - open 2 repos;
  - switch back and forth: terminal output and editor tabs survive, and no new pty is spawned;
  - a background repo's session shows Needs approval;
  - ⌘O on an open repo switches, and doesn't add it twice;
  - Close Repo with a busy terminal asks first;
  - closing the last repo shows the welcome view;
  - a settings change applies to both repos;
  - quit with a busy terminal in a background repo warns;
  - ⌘O with two folders adds both and shows the last;
  - ⌘O on a file in another open repo switches to it and opens the file;
  - restore reopens the set with only the current repo live.
- A guard test that a dormant repo has started no watcher, git, LSP or listener.
- A hands-on UX pass in the real app afterwards, with throwaway repos and a fresh `ALLOY_DATA_DIR`:
  - open 3 repos;
  - run a small real Claude turn in one;
  - switch around;
  - get a permission prompt in a background repo;
  - Close Repo;
  - relaunch.

## Left to the builder

- How the screen renders the current repo: one screen per repo, or one screen re-pointed. The no-teardown rule applies either way.
- The exact type that holds a repo's stores, and how existing views get at them.
- Whether a single open repo shows a repo header.
- The final shortcut pair for Next and Previous Repo, if ⌃⌘↑ and ⌃⌘↓ clash.
- The audit of per-workspace callbacks installed by `CommandCenter.bind` and `PluginCoordinator.bind`.

## Stage-1 limitations

- **Stage-1 limitation: a plugin MCP tool called by a background repo's agent runs against the current repo's plugin host.** There is one plugin host per window, rooted at the shown repo, and a workspace keeps the plugin tools it was given when it was bound. It is not fixed in stage 1 (see the comment at `PluginCoordinator.bind`).

## Stage 2 (separate plan, later)

Remote repos in the same window. Each remote repo gets its own connection and banner. Today a window holds a single `center.remote`. The availability banner, takeover and the RemotePtySpawner become per repo.
