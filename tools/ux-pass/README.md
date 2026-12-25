# Hands-on UX passes

Tests miss what a person notices: where focus lands, what a click does, text you can't read, a raw message where a sentence should be. A hands-on pass uses the real app the way a person would, with real clicks, real keystrokes and a real Claude session. It records what goes wrong so the bugs are fixed before users meet them.

## When

1. **Before every release tag**, a full pass: every area in the coverage list below.
2. **After each merged batch of UI-facing work**, a focused pass:
   - the areas the batch changed;
   - the fixes from the previous pass, checked in the real app;
   - at least one area from the coverage list that hasn't been covered recently.
3. Update the coverage log at the end of this file after each pass.

## Coverage list

- Launch, an empty project and onboarding.
- Sessions:
  - new session, focus;
  - the session menu: rename, fork, close, delete and reopen.
- Composer: Mode, Model and Effort, at the minimum window width too.
- The transcript:
  - thinking, tool cards and permission prompts;
  - Stop, and queued messages;
  - background commands.
- Changed Files and the diff views (Plain, Inline, Side by side).
- Code mode:
  - the file tree and its right-click menu;
  - tabs and splits;
  - the editor: typing, undo and autosave;
  - Find and Replace;
  - Markdown.
- Quick Open and the command palette: ranking, empty results, keyboard use.
- The git panel: stage, commit, amend, branches.
- The terminal: open, focus, splits, ⌘W, resize, prompt glyphs.
- Settings, and at least one light theme. Passes so far used Dracula and Alloy Light.
- Windows: Connect to Server, File > Open, more than one window, and the narrow window.
- Persistence: quit, relaunch, and check what comes back.
- Keyboard only: one task done without the mouse.
- Remote: laptop to server, when a second machine is available.

## Setup

Everything goes in a scratch folder (`$S` below), never in the repo or your own Alloy data.

```sh
S=<a scratch dir>; mkdir -p $S/shots
scripts/bundle-macos.sh                                   # build/Alloy.app from the current tree
tools/ux-pass/make-demo.sh $S/demo                        # throwaway git project
D=$PWD/tools/ux-pass; mkdir -p $D/run
swiftc -O -o $D/run/drive $D/drive.swift
open -na Ghostty --args --title=ux-driver -e /bin/sh -c "$D/run/drive $D/run"
(ALLOY_DATA_DIR=$S/data nohup build/Alloy.app/Contents/MacOS/Alloy $S/demo > $S/alloy.log 2>&1 &)
P=$(pgrep -f "Alloy.app/Contents/MacOS/Alloy")
LOG=$S/actions.log tools/ux-pass/d.sh "target $P" activate "sleep 800" "wins $S/wins.txt" "wshot $S/shots/01-launch.png"
```

**How the driver works:**
- The driver runs inside a Ghostty window, so it gets Ghostty's Accessibility and Screen Recording permissions.
- It refuses every input command unless the target app is frontmost. Keystrokes can never land in another app.
- Coordinates are global and top-left. `wins` prints the window origin; add it to the positions you see in a screenshot.

## Rules

- **Privacy:**
  - Take screenshots with `wshot` only. It captures the app's own windows by id, never a screen region.
  - `recstart` records a screen region. While recording, never move, resize or uncover another window.
  - Shots stay on this Mac. Never upload them or attach them anywhere external.
- **Isolation:**
  - Always set a fresh `ALLOY_DATA_DIR` and use a throwaway project.
  - Never touch the user's own sessions or settings.
- **Before reporting a bug, reproduce it a second way:**
  - Did a click land? Retry once, or check another way, before calling it a bug.
  - Synthetic events can carry stale modifier state. The driver now clears the flags on mouse events because of this. Once, a ⌃ key left Control held, so later clicks arrived as Control-clicks.
  - Mark each bug with how it was confirmed.
- **Driver limits:**
  - Synthetic hover doesn't show tooltips; check `.help` with tests instead.
  - The open panel runs out of process, so `utype` doesn't reach it. `type /path` (key codes) opens Go To Folder and works.
  - After a target app quits, the driver can keep refusing input ("frontmost is <dead pid>"). Restart the driver (`d.sh quit`, then relaunch it).
  - Each Alloy window is its own process. After ⌥⌘N, `target` the new pid (`pgrep -fl "Alloy.app/Contents/MacOS/Alloy"`).
- **Real Claude turns are fine; keep them small.**
- **Clean up afterwards:**
  - quit Alloy and the driver (`d.sh quit`);
  - delete `$S/data`, `$S/demo` and any video;
  - delete `tools/ux-pass/run/`.

## Output

1. **Write `findings.md`** with these sections:
   - Bugs, most important first. Give each its repro and its shot numbers.
   - Smaller things.
   - Worked well.
   - Checked and dropped.
2. **Archive the pass.** Copy findings.md, shots/ and actions.log to `.superpowers/ux-pass/<date>/`. That folder is git-ignored, and shots can show the machine's user and host names.
3. **Turn the bugs into a TODO** (`.superpowers/ux-todo-<date>.md`):
   - Group them into packages that don't share files.
   - Record any product call as a ruling.
   - Park real product questions for the user.
4. **Fix them in two build lanes:** implement (Sonnet), review (Opus), one fix round.
5. **Integrate and ship:**
   - Integrate the branches and run the full suite.
   - Check the fixes in the real app.
   - Ship using the normal routine.

## Coverage log

| Date | Build | Areas | Findings |
|---|---|---|---|
| 2026-12-04 | af73741 | sessions, composer, transcript, permissions, Stop and queue, Changed Files, Code mode, git, palette, terminal, Settings, narrow window | 22 + P1 to P10 |
| 2026-12-05 | 4d7912f | file tree, editor and find, Alloy Light, Chat in light, palette, Connect to Server, terminal splits, queue, relaunch | 10 bugs + 10 smaller |
| 2026-12-06 | 9804540 | New Window and scratch, ⌘O swap, empty-chat hints, tree follow, find and replace, tab overflow, narrow picker, terminal splits and reopen, Alloy Light | 5 bugs (4 fixed in X8) + 6 smaller |
| 2026-12-24 | b22835d (0.2.1) | real Claude turn, Changed Files and Inline diff, Code mode editor and search, git stage and commit, palette, terminal splits and ⌘W, Settings and Solarized Light, rename and new session, relaunch and resume, Quick Open, Connect to Server (remote not run: no second Mac) | 0 bugs + 3 smaller |
| 2026-12-24 | linux-host 619b331 | Linux server on VM: connect and install, tree and inotify, edit and save, search, git, terminal, linger banner, Stop Server Sessions and Stop Server, VM restart | 2 bugs + 6 smaller |
