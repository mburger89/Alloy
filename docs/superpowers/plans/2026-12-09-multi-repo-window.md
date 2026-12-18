# Several Repos in One Window, Stage 1 (local repos): Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One Alloy window holds several local repos. The sidebar lists each repo with its sessions, and choosing one switches the whole window to it without tearing anything down.

**Architecture:**
- `LauncherModel` changes from one `workspace` to an ordered list of `OpenRepo`s plus `current`. `workspace` stays as a computed alias for the current repo's workspace, so existing readers keep compiling.
- `OpenRepo` owns a `Workspace` and the screen stores that today are `@State` on `AlloyScreen`.
- The screen is re-pointed: one `AlloyScreen`, keyed by the current repo's identity, reading its stores from the `OpenRepo`. Views rebuild on a switch; stores, terminals and sessions do not.
- A repo is dormant (sessions listed from disk, nothing started) until first shown. Then the entry point's `startServices` closure and `Workspace.restore()` make it live.
- All app-process wiring (making workspaces, starting LSP/git/watcher, saving settings) stays in `Sources/Alloy/main.swift`, injected as closures. That keeps every rule testable in `AlloyKitTests`.

**Tech Stack:** Swift 6, MetalUI (read-only dependency), Swift Testing, AlloyKit's `TestWindow` rig with `ScriptedPtySpawner`.

**Spec:** `docs/superpowers/specs/2026-12-09-multi-repo-window-design.md` (approved 2026-12-09). Read it before any task.

## Global Constraints

- Never start anything for a dormant repo: no watcher, no git, no LSP, no MCP listener, no agent detection, no pty, no `restoreUIState`. Only the session list is read from disk (`ensureLoaded` + `restoreRecordedSessions`).
- Switching repos must not stop, recreate or respawn any store, terminal, pty or session of any repo. A test proves it by checking that the spawn count is unchanged.
- Settings: one in-memory copy per window. A save from any repo reaches every repo's `Workspace.settings`, and two repos never write different contents to settings.json.
- Wording, verbatim:
  - Today's busy-terminal quit text: `"1 terminal is running a process. Quit anyway?"` / `"N terminals are running a process. Quit anyway?"`.
  - Close Repo uses the same sentences with `Close anyway?` in place of `Quit anyway?`. The alert title is `Close “<name>”?` and the buttons are `Close` and `Cancel`.
  - An Untitled tab in a background repo: `Save changes to “<title>” in <repo name>?`
  - The collapsed-header summary: `● N needs you`. The title-bar menu suffix: `● needs you`.
- "Needs you" means one of these:
  - status `.awaitingPermission`;
  - `hasPendingPermission`;
  - `.failedToLaunch`;
  - `.exited` with a non-zero status.
  `.exited(status: 0, …)`, which is a user or quit stop, does not count.
- Shortcuts: Next Repo is ⌥⌘↓ and Previous Repo is ⌥⌘↑. The spec's ⌃⌘↑/↓ clash with Focus Up/Down Group (`BuiltinCommands.swift:266-277`). Both must be added to `TerminalKeys.exceptions`.
- Remote windows are unchanged: one repo, the server picker for ⌘O, no Close Repo.
- Tests: Swift Testing, `ScriptedPtySpawner` only (never a real shell), neutral paths such as `/home/me` in test strings, `swift test --no-parallel`. At most 2 concurrent swift processes. Never `git stash`. Delete scratch files you make.
- Kill only processes you started. No broad `pkill`.
- MetalUI is read-only. If MetalUI lacks something, stop and report it (`BLOCKED`, naming the missing API). Do not work around it.
- Never raise timeouts or weaken assertions to make a test pass.
- Never write to `~/.claude` or `~/.agents`. Store no keys or secrets.

## Review Focus

1. **A dormant repo is quit or closed.** Its `ui-state.json` and `sessions.json` must stay byte-identical: it was never restored, so `stopAll`/`flushUIState` must not run on it. Owned by Task 4.
2. **A file picked with ⌘O lies inside a repo that is open but dormant.** The window switches to it, it goes live, and then the file opens. Opening must not happen before `restore` finishes. Owned by Task 7.
3. **A settings change in repo B while repo A is current**, for example the theme or keybindings from Settings, which writes through the bound workspace. Afterwards settings.json, A's copy and B's copy are equal, and the saved repo list survives. Owned by Task 3.
4. **Switching repos ten times.** Plugin stop hooks and per-workspace event hooks must not multiply, and an event from a background repo must not reach the plugin coordinator as if it were current. Owned by Task 3.
5. **Opening the same folder twice by different spellings** (a trailing slash, or a symlink to it) switches to the open repo and does not add a second one. Owned by Task 2.

---

### Task 1: Dormant session list, saved repo set, needs-you rule (AlloyCore)

**Files:**
- Modify: `Sources/AlloyCore/Model/Workspace.swift`. `restore()` is at :3481, `ensureLoaded` at :2842, `restoreRecordedSessions` at :3523, `updateSettings` at :969.
- Modify: `Sources/AlloyCore/Model/AlloySettings.swift`. The field is at :56; also update the init, CodingKeys and decoder.
- Modify: `Sources/AlloyCore/Model/ProjectChoice.swift`.
- Modify: `Sources/AlloyCore/Model/Session.swift`.
- Test: `Tests/AlloyCoreTests/DormantWorkspaceTests.swift` (new), `Tests/AlloyCoreTests/RepoSetTests.swift` (new).

**Interfaces:**
- Produces:
  - `Workspace.loadSessionList() async`: idempotent. It runs `ensureLoaded()` for a local host (or `prepareStore()` for another host), then `restoreRecordedSessions()`. It never starts the server, never creates "Session 1" and never touches git.
  - `Workspace.isSessionListLoaded: Bool` (public, read-only).
  - `restore(opening:)` calls `loadSessionList()` and does not rebuild sessions a second time.
  - `@ObservationIgnored public var onSettingsSaved: (@MainActor (AlloySettings) -> Void)?` on `Workspace`. It fires at the end of `updateSettings(_:persist:)` only when `persist == true`.
  - `AlloySettings.openProjects: [String]?`: repo paths in sidebar order. `lastProjectPath` stays the repo that was showing.
  - `ProjectChoice.savedRepoSet(settings: AlloySettings, current: String, isDirectory: (String) -> Bool) -> [String]`:
    - a missing folder is dropped;
    - duplicates are dropped and the first wins;
    - `current` is included;
    - order is kept;
    - `openProjects == nil` reads as `[current]`.
  - `Session.needsYou: Bool` (public), the rule in Global Constraints.

- [ ] **Step 1: Write the failing tests.**
  - `DormantWorkspaceTests.loadSessionListListsRecordedSessionsAndStartsNothing`:
    - write a project store with 2 open records and 1 closed record (use the existing session-store test helpers);
    - call `await ws.loadSessionList()`;
    - `#expect(ws.sessions.count == 2)`, `#expect(ws.sessions.allSatisfy { $0.status == .dormant })`, `#expect(ws.serverURL == nil)`, `#expect(ws.isSessionListLoaded)`;
    - no transport was made (the transport factory records calls; `#expect(made.isEmpty)`).
  - `restoreAfterLoadSessionListDoesNotDuplicate`: `loadSessionList()` then `restore()`, then `#expect(ws.sessions.count == 2)` and `#expect(ws.serverURL != nil)`.
  - `onSettingsSavedFiresOnlyForPersistingUpdates`: `updateSettings(s)` fires once with `s`, and `updateSettings(s2, persist: false)` does not fire.
  - `RepoSetTests`:
    - `savedRepoSetKeepsOrderDropsMissingAndDuplicates`: with `openProjects = ["/home/me/a", "/home/me/gone", "/home/me/b", "/home/me/a"]`, `current = "/home/me/b"`, and `isDirectory` false for `gone`, the result is `["/home/me/a", "/home/me/b"]`.
    - `oldSettingsReadAsOneRepo`: `openProjects == nil` gives `["/home/me/a"]` for `current "/home/me/a"`.
    - `currentMissingFromListIsAppended`.
    - `openProjectsRoundTripsThroughJSON`.
  - `Session.needsYou`, one test per case in Global Constraints, including `.exited(status: 0, message: "Stopped")` being false.
- [ ] **Step 2: Run** `swift test --no-parallel --filter "DormantWorkspaceTests|RepoSetTests"`. Expect a compile failure or FAIL.
- [ ] **Step 3: Implement** the interfaces above. `restore()` keeps its order: load, UI state, server, then (now skipped if already listed) recorded sessions, first session, baselines.
- [ ] **Step 4: Run the tests again and expect PASS.** Then run the full AlloyCoreTests suite (`swift test --no-parallel --filter AlloyCoreTests`) and expect it green.
- [ ] **Step 5: Commit** `feat(core): dormant session list, saved repo set, needs-you rule`.

### Task 2: `OpenRepo` and the multi-repo `LauncherModel`; the screen reads its stores from the repo

**Files:**
- Create: `Sources/AlloyKit/Window/OpenRepo.swift`.
- Modify: `Sources/AlloyKit/LauncherView.swift`. That covers `LauncherModel` and the `launcherRoot` `.id` at :278-281.
- Modify: `Sources/AlloyKit/RootView.swift`. That covers `AlloyScreen` at :109-166.
- Modify: `Tests/AlloyKitTests/Support.swift`. Add a helper that builds a launcher with N `Rig` workspaces and a scripted terminal factory.
- Test: `Tests/AlloyKitTests/MultiRepoSwitchTests.swift` (new).

**Interfaces:**
- Consumes: `Workspace.loadSessionList()` and `isSessionListLoaded` from Task 1.
- Produces:
  - `@MainActor @Observable public final class OpenRepo: Identifiable`:
    - `public let id: UUID`, `public let workspace: Workspace`, `public internal(set) var isLive: Bool`, `public var isCollapsed: Bool = false`.
    - Internal `store: SessionUIStore`, `panel: CodePanelStore`, `splitStore: UIStateSplitStore` and `terminal: TerminalPanelStore`.
    - `terminal` is created on first access through the launcher's `makeTerminal`. It is never touched for a dormant repo.
    - `public var needsYouCount: Int` counts the sessions whose `needsYou` is true.
  - `LauncherModel`:
    - `public private(set) var repos: [OpenRepo]`, `public private(set) var current: OpenRepo?`, `public var workspace: Workspace? { current?.workspace }`.
    - `@discardableResult public func add(_ workspace: Workspace) -> OpenRepo` appends a dormant repo and starts `loadSessionList()`. If a repo with the same root is already open, it returns that one; roots compare by `resolvingSymlinksInPath().standardizedFileURL.path`.
    - `public func show(_ repo: OpenRepo, opening file: String? = nil) async`. It does these steps in order:
      1. Sets `current` synchronously.
      2. Calls every `onCurrentChange` observer.
      3. If the repo is not live: sets `isLive = true`, calls `startServices?(workspace)` and awaits `workspace.restore(opening: file)`.
      4. If it was already live and `file != nil`: awaits `workspace.open(file)`.
      5. Calls `onRepoSetChanged?()`.
    - `public func addCurrentObserver(_ observer: @escaping @MainActor (OpenRepo) -> Void)`.
    - `public var startServices: (@MainActor (Workspace) -> Void)?`.
    - `public var onRepoSetChanged: (@MainActor () -> Void)?`.
    - `var makeTerminal: @MainActor (Workspace) -> TerminalPanelStore = TerminalPanelStore.forWindow`.
    - `public func repo(forRoot url: URL) -> OpenRepo?` and `public func repo(containing fileURL: URL) -> OpenRepo?`.
    - `adopt(_:)` makes `repos` that single repo, already live, as current, and notifies observers. It keeps today's single-repo meaning for remote windows and scratch swaps. `replaceScratch(with:)` is updated to match.
  - `AlloyScreen`:
    - `init(repo: OpenRepo, themes:updates:center:)` reads the stores from the repo.
    - The existing `init(workspace:themes:updates:center:terminal:)` stays for tests. It builds a private `OpenRepo` held in `@State`.
    - `launcherRoot` renders `AlloyScreen(repo: current…)` with `.id("screen-\(current.id)")`.

**Ruling:** this task uses one re-pointed screen, not one screen per repo. It is cheaper: one view tree. The stores live on `OpenRepo`, so a rebuild loses nothing. If Step 1's scroll assertion fails, move the editor scroll offset into `CodePanelStore`'s per-document state, which survives because it lives on the repo. Do not keep N screens to fix it.

- [ ] **Step 1: Write the failing tests** in `MultiRepoSwitchTests`. Use a launcher with two `Rig`s and a scripted terminal factory that counts spawns.
  - `switchingKeepsTerminalsEditorTabsAndScroll`:
    - show A;
    - open a terminal in A and feed it the scripted output `"hello-a"`;
    - open a file in A in Code mode and scroll it to line 120;
    - show B, then show A;
    - `#expect(spawner.spawnCount == 1)`;
    - A's terminal transcript still contains `"hello-a"`;
    - A's open tabs are unchanged;
    - the editor's first visible line is still 120;
    - A's mode is still `.code` and B's is `.chat`.
  - `dormantRepoStartsNothingUntilShown`:
    - add B without showing it, and await `isSessionListLoaded`;
    - `#expect(startServicesCalls == [A.root])`, `#expect(B.workspace.serverURL == nil)`, `#expect(!B.isLive)`, `#expect(spawner.spawnCount == 0)` for B, and `B.workspace.sessions` lists its records;
    - after `show(B)`: `startServicesCalls == [A.root, B.root]` and `B.isLive`.
  - `addingTheSameFolderTwiceReturnsTheOpenRepo`: the second spelling ends with `/` and the third is a symlink to the root (Review Focus 5). Then `#expect(model.repos.count == 1)`.
  - `observersSeeEveryCurrentChange`.
- [ ] **Step 2: Run** `swift test --no-parallel --filter MultiRepoSwitchTests` and expect FAIL.
- [ ] **Step 3: Implement** `OpenRepo` and the `LauncherModel` and `AlloyScreen` changes above. Every existing caller of `model.workspace` keeps working through the computed property.
- [ ] **Step 4: Run** the new tests and expect PASS. Then run the full `AlloyKitTests` with `--no-parallel` and expect it green with no new failures; earlier flakes are listed in `.superpowers/ux-todo-2026-12-05.md`.
- [ ] **Step 5: Commit** `feat(window): open repos with their own stores; switching keeps them`.

### Task 3: Window-wide settings, theme, and command/plugin binding on switch

**Files:**
- Modify: `Sources/AlloyKit/LauncherView.swift`. `add`/`adopt` install `onSettingsSaved` on every repo's workspace.
- Modify: `Sources/AlloyKit/Commands/CommandCenter.swift`. In `init`, register a current-observer on the launcher that calls `bind(repo.workspace)`.
- Modify: `Sources/AlloyKit/Plugins/PluginCoordinator.swift`, `bind` at :204, plus the `install*` helpers in `PluginCoordinator+Decorations/Panels/Events.swift`.
- Test: `Tests/AlloyKitTests/MultiRepoSettingsTests.swift` (new).

**Interfaces:**
- Consumes: `Workspace.onSettingsSaved` (Task 1); `LauncherModel.addCurrentObserver` and `add` (Task 2).
- Produces:
  - A settings save in any repo is applied to every other repo with `updateSettings(s, persist: false)`, so each repo's callbacks run (git settings, keybindings, language servers, plugins).
  - `CommandCenter` follows `launcher.current` without the entry point calling `bind`.
  - `PluginCoordinator.bind` installs its workspace hooks and its stop hook **once per workspace**, tracked in a weak set. Document, panel and session events from a workspace that is not `self.workspace` are ignored.

- [ ] **Step 1: Write the failing tests.**
  - `aSettingsChangeInOneRepoReachesTheOthers`: with A current, `try B.workspace.updateSettings(s with followEdits toggled)` gives A's settings equal to B's, and settings.json decoded equal to them.
  - `settingsWrittenThroughTheBoundWorkspaceKeepTheRepoList` (Review Focus 3):
    - set `openProjects` through A;
    - switch to B;
    - change the theme through a `ThemeController` bound to B;
    - settings.json still has `openProjects` and both copies are equal.
  - `commandsActOnTheCurrentRepoAfterASwitch`: `center.registry.run(id: "session.new")` after `show(B)` adds a session to B, not A.
  - `switchingTenTimesInstallsPluginHooksOnce` (Review Focus 4): after 10 switches each workspace's stop-hook count is unchanged since its first bind (expose an internal `stopHookCount` for the test). A session event fired on the background workspace is not delivered to the plugin coordinator; use a recording plugin service or the coordinator's event counter.
- [ ] **Step 2: Run** `swift test --no-parallel --filter MultiRepoSettingsTests` and expect FAIL.
- [ ] **Step 3: Implement** the interfaces above.
- [ ] **Step 4: Run** the new tests and the existing plugin and command suites (`--filter "Plugin|Command|MultiRepo"`) and expect PASS.
- [ ] **Step 5: Commit** `feat(window): one settings copy per window; commands and plugins follow the current repo`.

### Task 4: Quit, window close, update check and Close Repo across repos

**Files:**
- Modify: `Sources/AlloyKit/LauncherView.swift`. That covers `shutdownRequested`, `continueShutdown`, `beginShutdown`, the alerts in `launcherRoot`, and a new close-repo alert.
- Modify: `Sources/AlloyCore/Model/Workspace+Untitled.swift`. `UntitledPrompt.question` is at :88.
- Test: `Tests/AlloyKitTests/MultiRepoCloseTests.swift` (new).

**Interfaces:**
- Consumes: `repos`, `current`, `show` and `isLive` (Task 2).
- Produces:
  - `UntitledPrompt.question(for title: String, repo: String? = nil) -> String`. With a repo it returns `Save changes to “<title>” in <repo>?`; without one, today's text.
  - `LauncherModel.untitledPromptOwner: OpenRepo?`: the repo whose workspace has a non-nil `untitledPrompt`. The alert reads the prompt from it and names the repo when it is not current.
  - `LauncherModel.busySessionCount: Int`: sessions with status `.working` or `.awaitingPermission`, summed over live repos. The entry point passes it to `UpdateController`.
  - `LauncherModel.busyTerminalCount: Int`: the sum over live repos.
  - `public func requestClose(_ repo: OpenRepo)` and `public private(set) var closeRepoPrompt: CloseRepoPrompt?`.
    - `CloseRepoPrompt` carries `title` and `message`, using the wording in Global Constraints.
    - `public func answerCloseRepoPrompt(_ close: Bool)`.
    - Alert button ids: `close-repo-confirm` and `close-repo-cancel`.
  - Shutdown (quit or window close):
    1. Ask about Untitled tabs repo by repo, in sidebar order, without switching the window.
    2. Show one busy-terminal alert with the summed count.
    3. Run save, stop, settle, save, settle on each **live** repo.
    4. Dormant repos are skipped entirely.
  - Close Repo:
    1. Ask about that repo's Untitled tabs, then its busy terminals.
    2. Run save, stop and settle for that repo only, if it is live.
    3. Remove it.
    4. If it was current, show the repo above it, or the one below if it was first. If it was the last repo, set `current = nil`, which shows the welcome view.
    5. Call `onRepoSetChanged`.

- [ ] **Step 1: Write the failing tests.** Reuse `TerminalQuitTests.busyRig`'s busy-pty technique (`pty.foreground = pty.processID + 500`).
  - `quitWarnsAboutABusyTerminalInABackgroundRepo`: B is busy and A is current. `model.quitPrompt == "1 terminal is running a process. Quit anyway?"`.
  - `quitAsksAboutAnUntitledTabInABackgroundRepoNamingIt`: `UntitledPrompt.question(for: "Untitled", repo: "b")` is shown, `model.current` is still A, and `.cancel` refuses the quit.
  - `quitLeavesADormantRepoUntouched` (Review Focus 1): C was added and never shown. Its `ui-state.json` and `sessions.json` bytes are equal before and after a confirmed quit, and C's `isShuttingDown == false`.
  - `closeRepoWithABusyTerminalAsksFirst`: the prompt title is `Close “b”?` and the message is `1 terminal is running a process. Close anyway?`. Cancel keeps B; Close removes it and stops its sessions.
  - `closingTheCurrentRepoShowsTheOneAbove`, and the first repo shows the one below.
  - `closingTheLastRepoShowsTheWelcomeView`: `model.current == nil`, and the window has element `choose-folder`.
  - `busySessionCountSumsLiveRepos`.
- [ ] **Step 2: Run** `swift test --no-parallel --filter MultiRepoCloseTests` and expect FAIL.
- [ ] **Step 3: Implement** the interfaces above. Keep remote-window behaviour (`saveRemoteThenShutDown`) for the single remote repo.
- [ ] **Step 4: Run** the new tests together with `TerminalQuitTests`, `UntitledPromptTests` and `CloseDeleteSessionUITests`, and expect PASS.
- [ ] **Step 5: Commit** `feat(window): quit, close and Close Repo cover every repo`.

### Task 5: Sidebar repo headers

**Files:**
- Modify: `Sources/AlloyKit/SidebarView.swift`. That covers `SidebarView` and its sessions `List` at :50-60.
- Modify: `Sources/AlloyKit/RootView.swift`. `IslandRow` passes the launcher.
- Create: `Sources/AlloyKit/Window/RepoHeaderRow.swift`.
- Test: `Tests/AlloyKitTests/SidebarRepoTests.swift` (new).

**Interfaces:**
- Consumes: `LauncherModel.repos`, `current`, `show`, `requestClose`; `OpenRepo.isCollapsed` and `needsYouCount`.
- Produces:
  - `SidebarView(workspace:updates:launcher:)`, where `launcher: LauncherModel?` defaults to nil.
  - With fewer than 2 repos, the sidebar is exactly today's. This is the builder's call from the spec: no header for a single repo.
  - With 2 or more repos, each repo gets:
    - a header row, id `repo-header-<repo.id>`, with a disclosure id `repo-disclosure-<repo.id>` and the folder's `displayName`;
    - when collapsed with `needsYouCount > 0`, the summary `● N needs you`, id `repo-attention-<repo.id>`;
    - under the header, when expanded, its sessions as today's `SessionRow`s with today's row ids.
  - Only the current repo's selected session is highlighted.
  - Clicking a header shows that repo, keeping its selected session.
  - Clicking a session row in another repo shows that repo and selects that session.
  - The header's right-click menu has:
    - `Close Repo` (id `repo-close-<id>`), which calls `requestClose`;
    - `Reveal in Finder` (id `repo-reveal-<id>`), through `FileTreeHooks.revealInFinder`;
    - `Copy Path` (id `repo-copy-path-<id>`), through the clipboard API the app already uses (find it from `TerminalPanelStore.copySelection`).
  - The **+** button and ⌘N act on the current repo, as today.

- [ ] **Step 1: Write the failing tests.**
  - `oneRepoLooksAsToday`: no `repo-header-` element.
  - `twoReposShowHeadersWithTheirSessions`.
  - `clickingASessionInAnotherRepoSwitchesAndSelectsIt`: `model.current === B` and `B.workspace.selectedSessionID == s.id`.
  - `clickingAHeaderSwitchesAndKeepsItsSelection`.
  - `aCollapsedRepoWithAPermissionRequestShowsNeedsYou`: put B's session in `.awaitingPermission` through the rig's transport, then expect the text `● 1 needs you`. This also covers the spec test "a background repo's session shows Needs approval", together with the row's existing status text.
  - `headerMenuOffersCloseRevealCopy`: choosing Close Repo raises `closeRepoPrompt`, or closes at once when nothing is busy.
- [ ] **Step 2: Run** `swift test --no-parallel --filter SidebarRepoTests` and expect FAIL.
- [ ] **Step 3: Implement** the sidebar changes above.
- [ ] **Step 4: Run** the new tests together with `SessionDeleteKeyTests` and the existing sidebar tests, and expect PASS.
- [ ] **Step 5: Commit** `feat(sidebar): repos with their sessions; needs-you summary; header menu`.

### Task 6: Title-bar repo menu, Next/Previous Repo, Switch to Repo…

**Files:**
- Modify: `Sources/AlloyKit/Islands/TitleIsland.swift`. `title-project` is at :37.
- Create: `Sources/AlloyKit/Window/RepoMenu.swift`, modelled on `Git/BranchMenu.swift`.
- Modify: `Sources/AlloyKit/Commands/BuiltinCommands.swift`, near the Window-menu commands at :319-331.
- Modify: `Sources/AlloyKit/Terminal/TerminalKeys.swift:12`.
- Test: `Tests/AlloyKitTests/RepoMenuTests.swift` (new).

**Interfaces:**
- Consumes: `LauncherModel.repos`, `current`, `show`; `OpenRepo.needsYouCount`.
- Produces:
  - `LauncherModel.repoMenuOpen: Bool`.
  - `TitleIsland` takes `launcher: LauncherModel?`. With 2 or more repos, the `title-project` text is replaced by the menu (id `title-repo-menu`, label `<name> ⌄`). It shows in both modes.
  - Menu items:
    - `title-repo-item-<index>`, in sidebar order, with a check on the current repo and the suffix `● needs you` when `needsYouCount > 0`;
    - a divider;
    - `Open…` (id `title-repo-open`), which runs `file.open`.
  - A dot, id `title-repo-attention`, sits beside the name when any non-current repo needs you.
  - Commands:
    - `window.nextRepo`, "Next Repo", ⌥⌘↓, `menu: .window`;
    - `window.previousRepo`, "Previous Repo", ⌥⌘↑, `menu: .window`;
    - both wrap around and are enabled only with 2 or more repos;
    - `window.switchRepo`, "Switch to Repo…", no shortcut, in the palette. It sets `repoMenuOpen = true` and is enabled only with 2 or more repos.
  - ⌥⌘↑ and ⌥⌘↓ are added to `TerminalKeys.exceptions`.

- [ ] **Step 1: Write the failing tests.**
  - `oneRepoShowsPlainTitle`.
  - `menuListsReposWithCheckAndNeedsYou`.
  - `choosingAMenuItemSwitches`.
  - `attentionDotShowsForABackgroundRepoOnly`.
  - `nextAndPreviousWrap`: 3 repos.
  - `newShortcutsRegisterWithoutClash`: `register` returns success. Also extend the existing keymap or menu clash test if there is one.
  - `terminalLetsRepoShortcutsThrough`: `TerminalKeys.exceptions(platform: .macOS)` contains both.
  - `switchToRepoOpensTheMenu`.
  - The menu works in Code mode: `setMode(.code)`, then choose a repo item.
- [ ] **Step 2: Run** `swift test --no-parallel --filter RepoMenuTests` and expect FAIL.
- [ ] **Step 3: Implement** the menu, the commands and the terminal exceptions above.
- [ ] **Step 4: Run** the new tests together with the existing keybinding and terminal-key suites (`--filter "RepoMenu|Keymap|Shortcut|TerminalKeys"`), and expect PASS.
- [ ] **Step 5: Commit** `feat(window): title-bar repo menu and repo switching commands`.

### Task 7: Opening into the window, and the entry point

**Files:**
- Modify: `Sources/AlloyKit/LauncherView.swift`. Add `open(_:)`, `resolveProject` and `makeDormantWorkspace`.
- Modify: `Sources/AlloyKit/Commands/BuiltinCommands.swift`. The local branch of `file.open` (:122-158) calls `launcher.open(urls)`.
- Modify: `Sources/AlloyKit/Commands/CommandCenter.swift`. `openInThisWindow` is now unused, so remove it.
- Modify: `Sources/Alloy/main.swift`:
  - split `makeWorkspace` into `makeDormantWorkspace(root:)` (the `Workspace` init and `claudeDefaults`, nothing started) and `startServices(_:)` (LSP, git, watcher, `detectAgents`);
  - wire `model.resolveProject = { choose([$0]) }`, `model.makeDormantWorkspace`, `model.startServices`, `model.onRepoSetChanged` and a current-observer;
  - `center.openOutsideProject = { url in Task { await model.open([url]) } }` for local windows;
  - the chooser's `chooseFolder` and `openRecent` (local) call `model.open`;
  - the launch with no argument restores the saved set;
  - `UpdateController(busySessions: { model.busySessionCount })`.
- Test: `Tests/AlloyKitTests/MultiRepoOpenTests.swift` (new). Extend `Tests/AlloyKitTests/NewWindowTests.swift` where it asserts today's new-window behaviour for ⌘O.

**Interfaces:**
- Consumes: everything from Tasks 1-4.
- Produces:
  - `public var resolveProject: (@MainActor (String) -> (choice: ProjectChoice, reason: String?))?`.
  - `public var makeDormantWorkspace: (@MainActor (URL) -> Workspace?)?`.
  - `public func open(_ urls: [URL]) async`. It handles each URL in order:
    - **A folder:** if a repo with that root is open, use it; otherwise resolve it, make a dormant workspace and `add` it. A refusal sets `message` to the resolver's reason.
    - **A file inside an open repo:** use that repo, with the file's path relative to its root.
    - **A file outside every repo:** resolve it. The resolver gives the root and the relative file; add the repo, or find it if that root is already open.
    - **An unused scratch window** (`isScratch && !hasScratchConversation`) is replaced by the first folder, as `replaceScratch` does today. A used scratch folder is a repo like any other.
    - **Showing:** only the last item is shown, with `show(repo, opening: file)`. A file in an earlier, non-last item is opened when that repo is shown: its `restore` is awaited before `open` (Review Focus 2). My call: earlier files open after their repo goes live on its first show; they are queued on the `OpenRepo`.
  - Persisting (in main.swift, through `themeController`'s commit, so Task 3's sync applies):
    - on `onRepoSetChanged`, save `openProjects` (non-scratch roots in order) and `lastProjectPath` (the current non-scratch root);
    - record a Recents entry for each repo the user opened;
    - an unused scratch window saves nothing.
  - `public func openSaved(_ paths: [String], current: String) async`: adds every path dormant in order (through `makeDormantWorkspace`), then shows `current`, and calls `onRepoSetChanged` once. main.swift's launch with no argument calls it with `ProjectChoice.savedRepoSet(...)` instead of opening `lastProjectPath` alone, so a dropped folder is saved out of the list.
  - Launch with an argument: only that argument, as today.
  - The NSWindow title is the current repo's `displayName` (a current-observer in main.swift). An unused Untitled window keeps "Untitled".

- [ ] **Step 1: Write the failing tests.** Stub `resolveProject` with `ProjectChoice.resolveDetailed` on temp dirs, and `makeDormantWorkspace` with `Rig`-style workspaces.
  - `openingAnOpenRepoSwitchesAndDoesNotAdd`.
  - `openingTwoFoldersAddsBothAndShowsTheLast`.
  - `openingAFileInAnotherOpenRepoSwitchesAndOpensIt`.
  - `openingAFileInADormantRepoOpensAfterRestore` (Review Focus 2): the file is in B's open tabs and `B.isLive`.
  - `openingAFileOutsideEveryRepoAddsItsProject`: the temp project has a `.git` folder and the file sits two levels down.
  - `anUnusedScratchWindowIsReplaced`.
  - `aRefusedFolderSetsTheMessage`: the home folder.
  - `openSavedRestoresTheSetWithOnlyCurrentLive`: 3 paths, current the middle one → `repos.map(root)` in order, only the middle `isLive`, `startServicesCalls.count == 1`.
  - `fileOpenCommandRoutesThroughTheLauncher`: stub `center.chooseFiles` to return two folders, run `file.open`, and expect both added with no `startNewInstance` call.
- [ ] **Step 2: Run** `swift test --no-parallel --filter "MultiRepoOpenTests|NewWindowTests"` and expect FAIL.
- [ ] **Step 3: Implement** the AlloyKit side and the main.swift wiring above. `main.swift` has no unit tests. Build the app with `swift build`, then run `scripts/bundle-macos.sh` only after checking that no Alloy is running (`pgrep -fl "Alloy.app/Contents/MacOS/Alloy"`). Launch it with a fresh `ALLOY_DATA_DIR` and two throwaway repos to smoke-test:
  1. ⌘O adds;
  2. switching works;
  3. after a quit and relaunch, both come back and only the current one is live (`pgrep -P <alloy pid>` shows no child for the dormant repo).

  Kill only that Alloy, by PID. Remove the data dir and repos afterwards.
- [ ] **Step 4: Run** the new tests, then the full `AlloyKitTests` and `AlloyCoreTests` with `--no-parallel`, and expect them green.
- [ ] **Step 5: Commit** `feat(window): ⌘O, Open Recent and launch restore open repos in this window`.

### Task 8: Measurements

**Files:**
- Modify: `Bench/Sources/BenchScenarios/Scenarios.swift`. Add a scenario option that pre-seeds N repos in the run's `ALLOY_DATA_DIR` settings (`openProjects`).
- Append: `Bench/results/perf-history.jsonl`, using the format in `Bench/results/README-perf-history.md`.

**Interfaces:**
- Consumes: the `openProjects` restore from Task 7.

- [ ] **Step 1:** Add a `repos: Int` option (default 1) to `IdleCPUScenario` and `TypingLatencyScenario`. It writes N throwaway repos (copies of `Bench/Corpus/small`) and `openProjects` into the run's settings before launch. Add a `RepoSwitchScenario`. It launches with 2 repos, clicks `repo-header-…` of the dormant one, and measures from the click to the first changed frame. It runs once for the first switch (the repo going live) and once for a switch back (already live). Unit-test the settings seeding in `Bench/Tests/BenchCoreTests`.
- [ ] **Step 2:** Before any run, check `ps` for orphaned scratchpad loops and confirm the desktop is quiet. Ask the controller to message the other local Claude sessions first.
- [ ] **Step 3: Run** these with `swift build -c release` first, 3 runs each:
  - idle CPU and memory with 1 repo versus 5 repos (1 shown), plus the child-process count (`pgrep -P`);
  - repo switch, first and warm;
  - typing latency with 1 repo, and with 5 repos where 1 background repo has a scripted streaming agent. If streaming can't be scripted in the bench, record that and measure with 5 idle repos.
- [ ] **Step 4:** Append one JSON line per scenario to `perf-history.jsonl`. **Targets:**
  - 5 dormant repos add 0 child processes;
  - idle CPU within noise of 1 repo;
  - typing p95 within noise of 1 repo.

  Report any miss to the controller. Do not tune the targets away.
- [ ] **Step 5: Commit** the bench code (the results file is git-ignored) with `bench: multi-repo idle, switch and typing scenarios`.

---

After Task 8, the controller runs the hands-on UX pass from the spec's Testing section (`tools/ux-pass/`, fresh `ALLOY_DATA_DIR`, throwaway repos, screenshots by window id only), then ships by the normal routine.
