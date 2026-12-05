# Remote Workspaces — Plan 3: Terminals and Agents on the Server (Phase 2) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** In a remote window you can open terminals and run Claude and ACP agent sessions. They run on the server and keep running while the laptop sleeps, disconnects or quits. Reconnecting replays what you missed: terminal output, chat, and any permission prompt still waiting.

**Architecture:**
- **Streams:** the daemon gains one reusable *stream* layer. A stream is a pty or an agent session. The daemon process owns it, not the connection that started it. Each stream has a `ReplayRing` and a sequence number per item. A client attaches to a stream and gets its own dynamic mux channel, carrying the replay first and then live items. Small control calls stay JSON-RPC on channel 1.
- **Server side:** `alloy-host` links AlloyTerminal (for `LivePtySpawner`) and AlloyACP. It runs `ClaudeProcess` and `ACPTransport` itself.
- **Laptop side:** the laptop gets a host-routed `RemotePtySpawner` and a `RemoteSessionTransport`, built on the existing seams. Everything that must run on the laptop is reached by daemon→client RPC requests: agent file reads and writes through the workspace, MCP tools, hooks, and overlap context. While no client is attached, the daemon answers those itself (detached mode).

**Tech Stack:** Swift 6, Swift Testing, AlloyRemote (`Mux`, `ReplayRing`, `HostRPC`), AlloyRPC (`JSONRPCConnection`), AlloyTerminal (`PtySpawner`, `LivePtySpawner`, `TerminalLaunchPlanner`), AlloyACP (`ACPTransport`), AlloyCore (`ClaudeProcess`, `SessionTransport`, `MCPServer`, `Hooks`, `SessionLaunchFiles`, `ACPPathPolicy`).

**Spec:** `docs/superpowers/specs/2026-11-27-remote-workspaces-design.md`, sections 3 (resumable streams), 4 (agents), 5 (terminals) and 7 (closing and detaching), plus Phase 2. This plan builds on Plans 1 and 2, which are merged on `release/0.2`. The research map behind it is in the session scratchpad (`plan3-research.md`); file:line references below come from it and may have drifted.

## Parallel layout

```
W1 wire encoding for ProcessEvent/OutboundMessage ─┐
S1 streams + dynamic channels + daemon→client RPC ─┼─ T1 daemon ptys ──────────────────────────────── T2 laptop terminals ─┐
                                                   └─ A1 daemon agents ─┬─ A2 agent files (attached + detached) ─┐      │
                                                                        └─ M1 MCP + hook tunnel ─────────────────┴─ A3 laptop agents ─┴─ U1 window + menus ─ F end-to-end
```

- W1 and S1 run in parallel.
- T1 and A1 start once S1 is merged; A1 also needs W1.
- T2 needs T1.
- A2 and M1 run in parallel once A1 is merged.
- A3 needs A2 and M1.
- U1 needs T2 and A3.
- F is last.
- **Memory is tight on this Mac: never more than two concurrent builds.** Every merge into `release/0.2` is followed by `swift build --build-tests` before the next dispatch.

## Global Constraints

- **Plan 1 and 2 rules all carry over.**
  - Local projects behave and perform exactly as today.
  - No silent local fallbacks.
  - No new `await` between a guard and its state on the local path.
  - Shared `HostFileSystem` contracts are only added to, never changed.
  - The A8 boundary guard stays green.
  - A remote window starts nothing on the laptop: no process and no pty.
- **Spec:** "Agents and terminals keep running on the server when the laptop sleeps, loses Wi-Fi or quits." Closing a remote window or quitting Alloy **detaches**. Only these terminate server work:
  - closing that terminal pane;
  - stopping that session;
  - "Stop Server Sessions";
  - "Stop Server".
- **Spec:** "No TCP port is opened on the server, not even loopback." MCP and hooks are a stdio MCP server (`alloy-host mcp --session <id>`) and command hooks (`alloy-host hook --session <id>`). Both reach the daemon over its 0700 Unix socket.
- **Spec:** "Alloy does not forward secrets from the laptop's Keychain." Remote agents use the server's own logins and config. `launchACP` must not resolve `AgentSecrets` for a remote host.
- **Spec:** the session launch files on the server live under `~/.alloy/host/`: 0600 files in a 0700 folder. They are deleted when the session ends. The per-session token is never logged and never appears in argv or the environment.
- **Spec:** replay rings.
  - Agent sessions: everything since the client's last acknowledged sequence, capped at `ReplayRing.agentCap` (32 MB). Beyond that the client reloads from the transcript.
  - Terminals: a byte ring sized from the scrollback setting, capped at `ReplayRing.terminalCap` (8 MB). After a gap, show "earlier output trimmed".
- **Spec:** "Pending permission prompts count as running, so they're never lost." A pending prompt is never evicted by a ring cap, and it reappears on reattach.
- **Spec:** "There's no unbounded buffering anywhere on either side." Every queue and log in this plan has a stated cap.
- **Spec:** the idle state. With no client and nothing running, the daemon drops every closed stream's ring. A running pty or agent brackets `Idle.workStarted()`/`workFinished()`, so `host.upgrade` never re-execs over live work.
- **Spec:** one client per project, with takeover. When another Mac takes over a root, the first Mac's stream channels for that root close and its stream RPCs are refused with `takenOver`.
- **Out of scope:**
  - language servers and plugin processes stay off in remote windows (Plan 4);
  - Linux (Plan 5);
  - password or 2FA SSH;
  - push notifications for prompts;
  - the protocol-major-mismatch "sessions still running on the old server" dialog. This plan adds methods without a major bump. The dialog lands with the first bump.
- **Test rules (unchanged):**
  - Use `ALLOY_HOST_HOME`, the fake ssh, and `ALLOY_HOST_LAUNCHD=0`.
  - Never touch the real `~/.alloy`, `~/.ssh`, `~/.claude` or `~/Library/LaunchAgents`.
  - UI tests use `ScriptedPtySpawner` or the daemon rig, never a laptop shell.
  - Kill only PIDs you started.
  - Run with `--no-parallel`.
  - Never raise timeouts or guards, and never weaken assertions.
- **MetalUI** is read-only; forward any gap to the MetalUI session. Worktrees go in `worktrees/alloy/<task>`. Commits end with the session's attribution trailers.

## Review Focus

1. **The link drops while a forwarded agent file write is in flight.** The daemon falls back to writing on disk itself. The write is content-idempotent, so the file holds the agent's text exactly once, and the ledger records the edit exactly once (deduplicated by session, path and SHA-256 of the content). Tested in A2 `forwardFailureFallsBackOnceAndLedgerDedupes`.
2. **The laptop sleeps through a long agent turn and the ring overflows.** The client gets `gap`, reloads the session from its transcript, then continues live without showing an event twice. Tested in A3 `agentGapReloadsTranscriptThenLiveWithoutDuplicates`.
3. **A permission prompt raised while detached.** The agent waits. On reconnect the card appears, and answering it continues the agent. A prompt that was answered on another Mac is gone. Tested in A1 `pendingPromptSurvivesDetachAndRing` and A3 `promptRaisedWhileAwayShowsOnReattach`.
4. **Quitting Alloy with a remote terminal running `sleep 1000`.** It keeps running. Reopening the window shows the same pane with its scrollback, and typing reaches the same shell. Tested in T2 `quitDetachesAndReopenReattachesTheSameShell`.
5. **The second Mac takes over while the first Mac's agent is mid-turn.** The first Mac's chat stops receiving events and goes read-only. The second Mac attaches to the same running session and sees the turn finish. Tested in A3 `takeoverMovesALiveSessionToTheNewMac`.

---

### Task W1: Wire encoding for agent events and messages

**Files:**
- Create: `Sources/AlloyCore/Wire/WireCoding.swift`
- Modify: `Sources/AlloyCore/Wire/InboundMessage.swift`, `Sources/AlloyCore/Wire/OutboundMessage.swift`, `Sources/AlloyCore/Process/SessionTransport.swift`, `Sources/AlloyCore/Process/LaunchConfiguration.swift`
- Test: `Tests/AlloyCoreTests/WireCodingTests.swift`

**Interfaces (Produces):**
- `ProcessEvent`, `InboundMessage` (every case, including `.controlRequest`, `.agentState`, `.delta`, `.ignored` and `.unknown`, and every nested type), `OutboundMessage`, `ControlSubtype`, `UserContent` and `Priority` all conform to `Codable`. The encoding is lossless: `decode(encode(x)) == x` for every case.
- Use a `type` discriminator key and explicit `CodingKeys`, so the format is stable across builds. Never rely on synthesized enum encoding.
- `LaunchConfiguration: Codable`, with URLs encoded as host path strings.
- `enum WireCoding { static func encode(_ e: ProcessEvent) throws -> Data; static func decode(_ d: Data) throws -> ProcessEvent }` (and the same pair for `OutboundMessage`), using a shared `JSONEncoder` with `.sortedKeys`.

- [ ] **Step 1: Write failing tests.**
  - `everyInboundCaseRoundTrips`: one value per case, built by a helper that switches over the enum, so a new case fails to compile until it is covered.
  - `fixtureTranscriptsRoundTrip`: decode every line of `Tests/AlloyCoreTests/Fixtures/*.jsonl` with `InboundDecoder`, then round-trip each through `WireCoding`.
  - `everyOutboundCaseRoundTrips`
  - `exitedEventRoundTrips`
  - `launchConfigurationRoundTripsAndArgumentsMatch`: `decoded.arguments() == original.arguments()`.
- [ ] **Step 2: Run** `swift test --no-parallel --filter WireCodingTests`. Expected: FAIL to compile.
- [ ] **Step 3: Implement the conformances.** Keep them in `WireCoding.swift` as extensions where the types allow it.
- [ ] **Step 4: Run** the same filter plus `--filter InboundDecoder`. Expected: PASS.
- [ ] **Step 5: Commit** `feat(remote): lossless wire encoding for agent events and messages`.

### Task S1: Streams, dynamic channels and daemon→client requests

**Files:**
- Create:
  - `Sources/AlloyHost/Streams/StreamRegistry.swift`
  - `Sources/AlloyHost/Services/StreamService.swift`
  - `Sources/AlloyRemote/RemoteStream.swift`
- Modify:
  - `Sources/AlloyRemote/HostRPC.swift`
  - `Sources/AlloyRemote/SSHLink.swift`: expose the mux
  - `Sources/AlloyHost/Daemon.swift`: expose the mux
  - `Sources/AlloyHost/Services/Router.swift`: `HostConnection` gains `mux` and `request`
  - `Sources/AlloyRemote/RemoteHost.swift`: client request handlers, stream reattach on `replace(link:)`
  - `Sources/AlloyHost/Services/Projects.swift`: owner connection lookup and takeover hook
  - `Sources/AlloyHost/Idle.swift`
- Test: `Tests/AlloyRemoteTests/HostStreamRegistryTests.swift`, `Tests/AlloyRemoteTests/RemoteStreamTests.swift`

**Interfaces (Produces):**

**Item framing on a stream channel** (binary frames, daemon→client): `seq: UInt64 BE | kind: UInt8 | payload`.
- `kind`:
  - `0` data;
  - `1` end, payload JSON `{"status": Int32, "detail": String}`;
  - `2` note, payload UTF-8, used for "earlier output trimmed".
- Client→daemon binary frames on the same channel are stream *input*. Ptys use them for keystrokes; agents never send any.

**Daemon (`AlloyHost`):**
- `final class HostStream: @unchecked Sendable`:
  - properties: `id: UUID`, `epoch: UInt64` (random), `kind: StreamKind {pty, agent}`, `root: String` (the real root), `ring: ReplayRing`;
  - `func publish(_ kind: UInt8, _ payload: Data)`: appends to the ring and forwards to the live subscriber when one is attached and caught up;
  - `func end(status: Int32, detail: String)`;
  - `var onInput: (@Sendable (Data) -> Void)?`
- `final class StreamRegistry`, one per daemon process; it outlives connections:
  - `func create(kind:root:ringCap:) -> HostStream`
  - `func stream(_ id: UUID) -> HostStream?`
  - `func list(root: String) -> [HostStream]`
  - `func attach(_ id: UUID, epoch: UInt64, after: UInt64?, connection: HostConnection) throws -> StreamAttachResult`
  - `func detach(connection:)`
  - `func drop(_ id: UUID)`
- A stream whose process ended and whose last item is acknowledged is dropped. It is also dropped when the daemon goes idle (`Idle.register`).
- **Work counting:** `create` calls `Idle.workStarted()` and `end` calls `workFinished()`, exactly once each.
- **Takeover:** when `Projects` moves a root to another client, every stream under that root detaches its old subscriber and closes that channel.

**RPC** (`HostRPC.Method`, each case with a `paramsType` and `resultType`):
- `stream.attach {streamID, epoch, after: UInt64?}` → `StreamAttachResult {channel: UInt32, epoch, lastSeq, gap: Bool, oldest: UInt64}`
  - The daemon opens the channel with `mux.openNew()`.
  - `after == nil` means live from `lastSeq`, with no replay.
  - A gap sends what the ring holds, from `oldest`, with a `note` item first.
  - A stale epoch or an unknown id throws `unknownStream`, error code **-33008**.
- `stream.ack {streamID, through}`
- `stream.close {streamID}` closes this client's channel only; it never kills the stream.

**Daemon→client requests:**
- `HostRPC.ClientMethod: String, CaseIterable`, with cases `acp.fs.read`, `acp.fs.write`, `agent.leadingContext`, `mcp.call`, `hook.call`. Each has `paramsType` and `resultType`.
- `HostConnection.request<P: Encodable, R: Decodable>(_ m: HostRPC.ClientMethod, _ p: P, timeout: Duration) async throws -> R`
- `Projects.ownerConnection(root: String) -> HostConnection?`: the live connection of the client that owns the root, or nil when detached.

**Client (`AlloyRemote`):**
- `RemoteHost.handle<P, R>(_ m: HostRPC.ClientMethod, _ h: @escaping @Sendable (P) async throws -> R)`. Handlers are registered once and installed on every link, including links opened by a reconnect.
- `final class RemoteStream: Sendable`, created by `RemoteHost.attachStream(id:epoch:kind:) async throws -> RemoteStream`:
  - properties: `items: AsyncStream<StreamItem>` (`StreamItem {seq, kind, payload}`), `lastSeq`;
  - `func send(_ input: Data) async throws`, for binary input;
  - `func close()`.
  - It acks after every 64 KiB or 256 items received, whichever comes first, with no timer.
  - On reconnect (`RemoteHost.replace(link:)`), every open `RemoteStream` re-attaches with `after: lastSeq` and continues the same `items` stream. Re-attaching never creates a new stream object for the consumer.
- The `link.mux` accessor is `package`-visible, not `public`.

- [ ] **Step 1: Write failing tests.**
  - `streamOutlivesItsConnection`
  - `attachReplaysThenGoesLive`
  - `attachWithNilAfterIsLiveOnly`
  - `gapSendsNoteThenOldest`
  - `ackFreesRing`
  - `endCountsWorkExactlyOnce`
  - `closedAckedStreamIsDroppedOnIdle`
  - `takeoverClosesOldSubscriberChannel`
  - `unknownOrStaleStreamIsMinus33008`
  - `clientRequestReachesOwnerAndTimesOut`
  - `clientHandlersSurviveReconnect`
  - `remoteStreamResumesAcrossReconnectWithoutDuplicates`: kill the link mid-stream; the seqs the consumer sees are strictly increasing with no repeats.
  - `everyClientMethodHasTypes`
- [ ] **Step 2: Run** `swift test --no-parallel --filter 'HostStreamRegistryTests|RemoteStreamTests'`. Expected: FAIL.
- [ ] **Step 3: Implement.** The subscriber delivery copies WatchService's owner/ready pattern: a new subscriber gets no live items until its replay has been queued.
- [ ] **Step 4: Run** the filter plus `HostRPCTests`, `MuxTests` and `HostConformanceTests`. Expected: PASS.
- [ ] **Step 5: Commit** `feat(remote): daemon-owned resumable streams on dynamic channels, daemon→client requests`.

### Task T1: Daemon ptys

**Files:**
- Create: `Sources/AlloyHost/Services/PtyService.swift`
- Modify: `Package.swift` (AlloyHost gains the `AlloyTerminal` dependency), `Sources/AlloyRemote/HostRPC.swift`, `Sources/AlloyHost/Services/Router.swift` (register the service), `Sources/AlloyHost/Services/HostInfoService.swift`
- Test: `Tests/AlloyRemoteTests/HostPtyTests.swift`

**Interfaces:**
- Consumes: S1 (`StreamRegistry`, `HostStream`, `stream.*`).
- **Produces, RPC:**
  - `pty.start {root, paneID: UUID, executable, argv, cwd, envOverrides: [String: String], cols, rows, scrollbackLines}` → `{streamID, epoch, processID}`
    - Refused with `takenOver`/`notAttached` unless the caller owns the root.
  - `pty.resize {streamID, cols, rows}`
  - `pty.signal {streamID, signal: "hangup"|"interrupt"|"terminate"|"kill"}`
  - `pty.list {root}` → `[{streamID, epoch, paneID, processID, running: Bool}]`
- **Ring size:** `min(ReplayRing.terminalCap, max(64 << 10, scrollbackLines * 256))` bytes.
- **Environment:**
  - Start from the daemon's own `ProcessInfo.processInfo.environment` with `ALLOY_*` removed.
  - Fill `SHELL`, `HOME`, `USER` and `LOGNAME` from `getpwuid(getuid())` when they're missing.
  - Then apply `envOverrides`. Overrides win.
- **Wiring:** the pty's output goes to `publish(0, bytes)`; client binary input on the stream channel is written to the pty; on exit, `end(status:)`.
- `HostRPC.HelloResult` gains `loginShell: String?` (from `getpwuid`) and `features: [String]`. This task adds `"pty"`; A1 adds `"agents"`. The client enables a feature only when the daemon lists it, so an older daemon fails closed.

- [ ] **Step 1: Write failing tests**, using a real daemon through `HostFixture` and `/bin/sh`:
  - `ptyEchoesInputThroughTheStream`
  - `ptyKeepsRunningAfterClientDisconnects`: disconnect, reattach with `after`, see the output written while away.
  - `ptyRingIsSizedFromScrollbackAndCapped`
  - `ptyEnvironmentIsTheServersPlusOverrides`: `HOME` is the fixture's home, not the test runner's laptop path, and `TERM` comes from the overrides.
  - `ptyExitEndsStreamAndFinishesWork`
  - `ptyStartRefusedWhenRootNotOwned`
  - `ptyListShowsPaneIDs`
  - `helloListsPtyFeatureAndLoginShell`
- [ ] **Step 2: Run** `swift test --no-parallel --filter HostPtyTests`. Expected: FAIL.
- [ ] **Step 3: Implement.** Spawn with `LivePtySpawner`. Read on the pty's `onReadable` queue in chunks of 64 KiB or less.
- [ ] **Step 4: Run** the filter plus `HostServicesTests`. Expected: PASS. Record the idle RSS with the new dependency (`MemoryProbe`) in the commit message.
- [ ] **Step 5: Commit** `feat(remote): ptys run in alloy-host with replayable output`.

### Task T2: Laptop terminals for remote windows

**Files:**
- Create: `Sources/AlloyKit/Remote/RemotePtySpawner.swift`
- Modify:
  - `Sources/AlloyTerminal/TerminalManager.swift`: add `detach()`
  - `Sources/AlloyKit/Terminal/TerminalPanelStore.swift`: remote spawner, reattach on restore, adopt orphans
  - `Sources/AlloyKit/RootView.swift`
  - `Sources/Alloy/main.swift`: `openRemoteProject` passes the remote spawner
  - the stop hook in `Workspace` that calls `manager.shutdown()`
- Test: `Tests/AlloyKitTests/RemoteTerminalTests.swift`

**Interfaces:**
- Consumes: T1 RPCs, S1 `RemoteStream`, and `HelloResult.loginShell` and `features`.
- Produces: `struct RemotePtySpawner: HostRoutedPtySpawning`, with `init(host: RemoteHost, root: URL, paneID: @escaping () -> UUID, scrollbackLines: @escaping () -> Int)`.
  - `spawn` returns a `RemotePtyHandle` right away. The handle issues `pty.start` asynchronously, or, when the pane already has a stream, `stream.attach`.
  - `read(into:)` drains a buffer capped at 4 MiB. Past the cap the handle stops reading its stream until drained; it doesn't drop bytes.
  - `onReadable` fires when bytes arrive.
  - `foregroundProcessGroup()` returns `nil`, so `TerminalSession`'s `lastOutputTime` fallback applies.
  - `processID` is `0` until `pty.start` answers.
  - `exitStatus` resolves from the stream's `end` item.
  - `close()` only *detaches* (`stream.close`).
  - `signalGroup` maps to `pty.signal`.
  - A `note` item is written into the read buffer as a dim line: `\u{1b}[2m[earlier output trimmed]\u{1b}[0m\r\n`.
- `TerminalManager.detach()` drops every session and closes the handles *without* signalling. Remote workspaces call it on window close and quit, in place of `shutdown()`. Closing a pane still terminates it.
- For a remote host, the `TerminalManager` is built with `environment: ["SHELL": hello.loginShell ?? "/bin/zsh"]` and `home: URL(host.processes.home)`. The laptop's environment and `NSHomeDirectory()` never reach a remote plan.
- **On restore:** `TerminalPanelStore` calls `pty.list{root}`.
  - A pane whose ID is listed reattaches with `after: nil`, then feeds the whole ring once as replay.
  - A running pty with no pane in this Mac's layout is adopted as a new pane, so the second Mac sees the first Mac's shells.
  - An exited pty is acked and dropped.

- [ ] **Step 1: Write failing tests**, using `RemoteWindowRig` with `liveTerminal: true` and the real daemon:
  - `remoteTerminalRunsOnTheServer`: `echo $HOME` prints the fixture home.
  - `quitDetachesAndReopenReattachesTheSameShell` (Review Focus 4): start `sleep 1000 &` and `echo $$`, close the window, reopen, and the same PID prints.
  - `closingAPaneKillsItsShell`
  - `linkDropShowsBannerThenResumesOutput`
  - `ringGapShowsTrimmedNote`
  - `orphanPtyIsAdoptedAsAPane`
  - `localTerminalsUnchanged`: the local `TerminalPanelStore` still uses `LivePtySpawner` and `shutdown()`.
  - Update the classification scan in `RemoteWindowTests.swift:774-806` so it accepts `RemotePtySpawner` as host-routed.
- [ ] **Step 2: Run** `swift test --no-parallel --filter 'RemoteTerminalTests|RemoteWindowTests|TerminalPanel'`. Expected: FAIL.
- [ ] **Step 3: Implement.** Keep `TerminalPanelStore.refusal` for remote windows whose daemon lacks `"pty"`, with the text `RemoteGating.laterUpdate`.
- [ ] **Step 4: Run** the same filter plus `HostTerminalLSPTests` and the local terminal suites. Expected: PASS.
- [ ] **Step 5: Commit** `feat(remote): terminals in remote windows run on the server and survive detach`.

### Task A1: Daemon agent sessions

**Files:**
- Create: `Sources/AlloyHost/Services/AgentService.swift`, `Sources/AlloyHost/Agents/HostAgentSession.swift`, `Sources/AlloyHost/Agents/HostLaunchFiles.swift`
- Modify:
  - `Package.swift`: AlloyHost gains `AlloyACP`.
  - `Sources/AlloyRemote/HostRPC.swift`
  - `Sources/AlloyCore/Agents/ACPLaunchConfiguration.swift`: add `RemoteACPLaunch`
  - `Sources/AlloyCore/Coordination/Hooks.swift`: add a command variant
- Test: `Tests/AlloyRemoteTests/HostAgentTests.swift`, `Tests/AlloyCoreTests/HooksTests.swift`

**Interfaces:**
- Consumes: W1 (`WireCoding`, `LaunchConfiguration: Codable`) and S1.
- **Produces, RPC:**
  - `agent.start {root, sessionID: UUID, backend: AgentLaunch}` → `{streamID, epoch}`
    - `enum AgentLaunch: Codable { case claude(LaunchConfiguration, tools: AlloyToolsRequest); case acp(RemoteACPLaunch, tools: AlloyToolsRequest) }`
    - `struct AlloyToolsRequest: Codable { var mcp: Bool; var hooks: Bool; var guidance: String? }`
    - `struct RemoteACPLaunch: Codable` holds the serialisable part of `ACPLaunchConfiguration`: `agentID`, `executable`, `arguments`, `projectDirectory`, `sessionID`, `acpSessionID`, `resume`, `env` (plain variables only; a secret-backed variable is never sent), `systemPrompt`, `autoAllowAlloyTools`, `autoAllowThemeTools`, `promptWithoutTools` and `toolsUnavailableNotice`.
    - Refused unless the caller owns `root`.
  - `agent.attach {sessionID}` → `{streamID, epoch, status: "running"|"exited", pending: [Data]}`
    - `pending` holds `WireCoding`-encoded `.controlRequest` events that haven't been answered or cancelled, in order.
  - `agent.send {sessionID, message: OutboundMessage}`
  - `agent.stop {sessionID}`, which runs `stopAndWait(timeout: .seconds(2))`
  - `agent.list {root}` → `[{sessionID, streamID, epoch, running}]`
  - `host.stopSessions {}` → `{stopped: Int}` ends every pty and agent of this user.
  - `host.sessions {}` → `{count: Int}`
- **`HostAgentSession`** wraps `ClaudeProcess` or `ACPTransport`:
  - It publishes each `ProcessEvent` as `WireCoding` JSON into a stream whose ring is capped at `ReplayRing.agentCap`.
  - It tracks pending prompts: add on `.controlRequest`; remove on `.controlCancel`, on an outbound `.allow`/`.deny` for that id, and on exit. That list lives *outside* the ring.
- **ACP on the server:**
  - `history = ACPHistory(directory: <storeRoot>/<key>/acp-history, sessionID:, fs: LocalFileSystem(), writable: { nil })`
  - `readFile` = local disk
  - `leadingContext` = a `agent.leadingContext` request to the owner connection; nil when detached
  - `fileService` = A2's `HostACPFiles`. Until A2 lands, use a stub that throws `unavailable`.
  - `mcp` is the stdio descriptor from `HostLaunchFiles`.
- **`HostLaunchFiles`:**
  - It reuses `SessionLaunchFiles` with `supportDirectory: <ALLOY_HOST_HOME>`, which gives `<home>/Alloy/session-launch/<id>/`.
  - It writes three files there:
    - `token`: 32 random bytes, hex;
    - `mcp.json`: `{"mcpServers":{"alloy":{"type":"stdio","command":<daemon binary>,"args":["mcp","--session",<id>]}}}`;
    - `settings.json`, built by `Hooks.settingsJSON(command: String)`. Its command hooks run `<daemon binary> hook --session <id>`, with the same matcher and `timeout: 3`.
  - The token is in neither file.
  - It fills `LaunchConfiguration.mcpConfigArgument` and `settingsArgument` with those paths.
  - It removes the directory when the session ends, and sweeps leftovers once at daemon start.
- `Hooks.settingsJSON(command:) -> String` is a new overload. The HTTP variant is unchanged.
- `HelloResult.features` gains `"agents"`, but only when `agentsAvailable` is true.

- [ ] **Step 1: Write failing tests.** Use the `AlloyFakeACP` binary for ACP, and a fake-claude script that prints fixture lines (`Tests/AlloyRemoteTests/Support/fake-claude`, copied with the existing `Support` resources):
  - `claudeSessionStreamsFixtureEvents`
  - `acpSessionRunsOnServerAndWritesHistoryInServerStore`
  - `sessionKeepsRunningWhileDetachedAndReplays`
  - `pendingPromptSurvivesDetachAndRing` (Review Focus 3): raise a prompt, detach, overflow the ring with 33 MB of deltas, then `agent.attach.pending` still holds the prompt, and answering it continues the session.
  - `answeredPromptLeavesPending`
  - `launchFilesAre0600In0700AndTokenNotInArgvOrEnv`, which reads `ps -o command` of the child and checks its environment.
  - `launchFilesRemovedOnExit`
  - `stopSessionsEndsPtysAndAgents`
  - `secretBackedEnvIsNeverSent`, at the `RemoteACPLaunch` builder.
  - `commandHookSettingsJSON`
  - `featuresOmitAgentsWithoutGUISession`
- [ ] **Step 2: Run** `swift test --no-parallel --filter 'HostAgentTests|HooksTests'`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the filter plus `HostServicesTests` and `ACPTransportTests`. Expected: PASS. Record the daemon's idle RSS with AlloyACP and AlloyTerminal linked. If it is over 15 MB, write that into the ledger as a finding for F; don't hide it.
- [ ] **Step 5: Commit** `feat(remote): Claude and ACP sessions run in alloy-host with pending prompts and server launch files`.

### Task A2: Agent file access, attached and detached

**Files:**
- Create: `Sources/AlloyHost/Agents/HostACPFiles.swift`, `Sources/AlloyHost/Agents/WhileAwayLog.swift`
- Modify:
  - `Sources/AlloyCore/Model/Workspace+ACPFiles.swift`: a public entry point for a forwarded request
  - `Sources/AlloyCore/Model/Workspace.swift`: `importWhileAway`
  - `Sources/AlloyRemote/HostRPC.swift`
- Test: `Tests/AlloyRemoteTests/HostACPFilesTests.swift`, `Tests/AlloyCoreTests/WhileAwayImportTests.swift`

**Interfaces:**
- Consumes: A1 (`HostAgentSession`) and S1 (`HostConnection.request`, `Projects.ownerConnection`).
- **`HostACPFiles: ACPFileHandling`** (on the server, one per session):
  - **Attached** (the root has an owner connection): `acp.fs.read {sessionID, path, line?, limit?}` returns `{content}`, and `acp.fs.write {sessionID, path, content}` returns `{}`. Both go to the owner, with a timeout of 30 s.
  - **Detached, or the request failed with a link error:** resolve the path with `ACPPathPolicy(root:)`, the local synchronous initializer.
    - Read from `LocalFileSystem`, with a 16 MiB limit.
    - Write with `replaceAtomically`.
    - A protected path doesn't write. It raises a pending approval: a synthesized `.controlRequest` with id `acp-fs-<n>` and kind `.canUseTool(toolName: "Write", input: {file_path, content_preview}, …)`, published like any prompt. It waits for `agent.send(.allow/.deny)`.
    - Each detached write appends a `WhileAwayLog` entry: `{sessionID, path, date, beforeSHA256, afterSHA256, before?, after?}`.
- **`WhileAwayLog`:**
  - `public struct WhileAwayEntry: Codable, Sendable, Equatable` lives in `Sources/AlloyCore/Agents/WhileAwayEntry.swift`, so both the daemon and `Workspace` use it.
  - It lives at `<storeRoot>/<key>/while-away.jsonl`, mode 0600.
  - It's capped at 64 MiB. Past the cap, entries keep the hashes but drop `before` and `after`.
  - RPC `agent.whileAway {root}` returns the entries. `agent.whileAwayClear {root, through: Int}`, sent by the client after it has imported them, truncates the log.
- **Laptop, `Workspace`:**
  - `func handleForwardedACPRead(session: UUID, path: String, line: Int?, limit: Int?) async throws -> String`
  - `func handleForwardedACPWrite(session: UUID, path: String, content: String) async throws`
  - Both route into the existing `ACPSessionFiles` for that session, so buffer awareness, overlap, claims, protected approval and the ledger all behave exactly as they do locally.
  - `func importWhileAway(_ entries: [WhileAwayEntry])` records each entry as an agent edit of that session in the ledger and skips duplicates by `(sessionID, path, afterSHA256)`. An open buffer for that path goes through the existing outside-edit flow, so unsaved laptop edits get the conflict choice, never a silent overwrite.

- [ ] **Step 1: Write failing tests.**
  - `attachedReadGoesThroughTheWorkspaceBuffer`: an unsaved buffer's text is what the agent reads.
  - `attachedProtectedWriteAsksOnTheLaptop`
  - `detachedWriteLandsOnDiskAndIsLogged`
  - `detachedProtectedWriteWaitsForApproval`
  - `forwardFailureFallsBackOnceAndLedgerDedupes` (Review Focus 1)
  - `whileAwayImportRaisesConflictForUnsavedBuffer`
  - `whileAwayLogIsCappedAndKeepsHashes`
  - `pathEscapeRefusedDetached`: `../` and a symlink out of the root are both refused.
- [ ] **Step 2: Run** `swift test --no-parallel --filter 'HostACPFilesTests|WhileAwayImportTests'`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the filter plus `ACPFileHandling`, `WorkspaceRemoteTests` and `TripwireFlowTests`. Expected: PASS.
- [ ] **Step 5: Commit** `feat(remote): agent file access forwards to the laptop and falls back to the server's disk while detached`.

### Task M1: MCP and hook tunnel

**Files:**
- Create: `Sources/AlloyHost/Tools/ToolBridge.swift` (the `mcp` and `hook` subcommands), `Sources/AlloyHost/Services/ToolService.swift`
- Modify:
  - `Sources/AlloyHost/main.swift`: the `mcp` and `hook` cases
  - `Sources/AlloyHost/Daemon.swift`: the first line may be a `ToolHello` instead of a `Handshake`
  - `Sources/AlloyCore/Model/Workspace.swift`: `remoteToolCall` and `remoteHook`
- Test: `Tests/AlloyRemoteTests/HostToolBridgeTests.swift`, `Tests/AlloyCoreTests/RemoteToolCallTests.swift`

**Interfaces:**
- Consumes: A1 (session registry and launch dir) and S1 (`ClientMethod.mcp.call`, `hook.call`).
- **`alloy-host mcp --session <id>`:**
  - It reads the token from `<home>/Alloy/session-launch/<id>/token` and connects to the daemon socket.
  - It sends one line, `{"tool":"mcp","session":<id>,"token":<hex>}`.
  - It then relays newline-delimited JSON-RPC between its stdio and the socket.
  - It exits when stdin closes.
- **`alloy-host hook --session <id>`:**
  - It reads the hook JSON on stdin and sends `{"tool":"hook","session":…,"token":…}` followed by the body.
  - It prints the reply JSON and always exits 0.
  - If it gets no answer within `LocalServer.hookDeadline` (1 s), it prints `{}`.
- **Daemon side:**
  - A wrong token or an unknown session closes the connection without a reply. Comparisons are constant-time.
  - Each MCP message goes to the owner as `mcp.call {sessionID, message: JSONValue}`, which returns `{reply: JSONValue?}`.
  - While detached:
    - `initialize` and `ping` are answered locally.
    - `tools/list` returns the session's last attached answer, cached in memory, or `[]` if there's none.
    - `tools/call` returns an MCP tool result with `isError: true` and the text `Alloy is disconnected. Alloy's tools are unavailable until the laptop reconnects.`
  - Hooks go to the owner as `hook.call {sessionID, event, body}`, which returns `{reply: JSONValue}`. While detached the reply is `{}`.
- **Laptop, `Workspace`:**
  - `func remoteToolCall(session: UUID, message: JSONValue) async -> JSONValue?` runs `MCPServer.handle(message, tools: <the same tool list startServer() uses>, caller: MCPCaller(sessionID:scopes: <the session's scopes>))`.
  - `func remoteHook(session: UUID, event: HookEvent, body: JSONValue) async -> JSONValue` runs `answerHook`.
  - No `LocalServer` token is minted for remote sessions.

- [ ] **Step 1: Write failing tests.**
  - `mcpToolsListAndCallReachTheLaptop`
  - `mcpWhileDetachedSaysDisconnected`
  - `toolsListCachedWhileDetached`
  - `hookAnswersWithinDeadlineAndEmptyWhenDetached`
  - `wrongTokenIsDropped`
  - `tokenNeverInArgvEnvOrLogs`, which greps the daemon's log output too.
  - `remoteToolCallUsesSessionScopes`
- [ ] **Step 2: Run** `swift test --no-parallel --filter 'HostToolBridgeTests|RemoteToolCallTests'`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the filter plus `MCPServerTests`, `LocalServerTests` and `OverlapHook`. Expected: PASS.
- [ ] **Step 5: Commit** `feat(remote): stdio MCP and command hooks tunnel to the laptop over the daemon socket`.

### Task A3: Laptop agent sessions for remote windows

**Files:**
- Create: `Sources/AlloyRemote/RemoteSessionTransport.swift`
- Modify:
  - `Sources/AlloyCore/Model/Workspace.swift`: in the remote branch of `launch`, the launch files are skipped and the guard stays for `LocalProcessTransport`
  - `Sources/AlloyCore/Model/Workspace+ACP.swift`: the remote branch skips Keychain secrets
  - `Sources/AlloyKit/Remote/RemoteWindow.swift`: register the client handlers; attach live sessions on open; import while-away entries
  - `Sources/Alloy/main.swift`: `openRemoteProject` factories
- Test: `Tests/AlloyKitTests/RemoteAgentTests.swift`

**Interfaces:**
- Consumes: A1, A2, M1, W1 and S1.
- **`final class RemoteSessionTransport: SessionTransport`.** It must NOT conform to `LocalProcessTransport`. Initializer: `init(host: RemoteHost, root: URL, sessionID: UUID, launch: AgentLaunch?)`.
  - `start()`:
    - It first calls `agent.attach`. If the session is running, it attaches.
    - If it isn't, and `launch != nil`, it calls `agent.start`.
    - It yields the pending prompts first, then the stream's events decoded with `WireCoding`.
  - `send` goes to `agent.send`, and `terminate` to `agent.stop`.
  - **Detach is not terminate:** the workspace's window-close and quit path calls `detach()`, which closes the stream only.
- **Workspace factories for a remote host:**
  - `makeTransport` and `makeACPTransport` build a `RemoteSessionTransport`.
  - `launch` skips `sessionLaunchFiles.write` and `mcpToken`, and passes an `AlloyToolsRequest` with the same scopes and guidance a local launch would get.
  - `launchACP` builds a `RemoteACPLaunch` and never calls `resolveEnvironment(store:)`.
- **On remote window open** (after restore):
  - `agent.list{root}`: each running session in `sessions.json` gets reattached and shows as running. Its transcript has already been replayed by `replayHistory`, so it attaches with `after: nil` (live) plus `pending`.
  - `agent.whileAway{root}`, then `importWhileAway`, then `agent.whileAwayClear`.
- **Gap rule:**
  - In a live session, a `gap` result means: reload that session with `replayHistory`, then continue live from `lastSeq`.
  - Events are keyed by message id or uuid where they have one. An event already shown from the transcript is dropped, and so is a streaming `.delta` for an assistant message the transcript already completed.

- [ ] **Step 1: Write failing tests**, using `RemoteWindowRig` with the real daemon plus fake-claude and `AlloyFakeACP`:
  - `remoteClaudeSessionRunsOnServer`
  - `remoteACPSessionRunsOnServer`
  - `quitDetachesAndReopenShowsRunningSession`
  - `promptRaisedWhileAwayShowsOnReattach` (Review Focus 3)
  - `agentGapReloadsTranscriptThenLiveWithoutDuplicates` (Review Focus 2)
  - `takeoverMovesALiveSessionToTheNewMac` (Review Focus 5)
  - `whileAwayEditsLandInLedgerOnReattach`
  - `remoteLaunchNeverReadsLaptopKeychain`: a spying `AgentSecretStore` records zero reads.
  - `remoteLaunchWritesNoLaptopLaunchFiles`
  - Update the pinned-refusal tests:
    - `HostAgentsRefusalTests.remoteProjectRefusesLocalClaudeAndAgentTransports` stays as it is. A *local* transport on a remote host is still refused.
    - `RemoteWindowTests.newSessionAndTerminalAreOffForRemote` becomes `newSessionAndTerminalAreOnForRemoteWithFeatures`, plus `offWhenDaemonLacksFeatures`.
    - `RemoteEndToEndTests.remoteWindowSpawnsNothingLocally` stays as it is and must pass with agents and terminals running.
- [ ] **Step 2: Run** `swift test --no-parallel --filter 'RemoteAgentTests|RemoteWindowTests|HostAgentsRefusal|RemoteEndToEnd'`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the same filter plus `WorkspaceRemoteTests`, `TripwireFlowTests` and the local `Workspace` launch suites. Expected: PASS.
- [ ] **Step 5: Commit** `feat(remote): agent sessions in remote windows run on the server, survive detach and replay`.

### Task U1: Window gating, menus and notices

**Files:**
- Modify:
  - `Sources/AlloyKit/Remote/RemoteGating.swift`
  - the gating call sites listed in research §3.3: `CodeChatColumn`, `TitleIsland`, `SidebarView`, `TerminalPanel`, `BuiltinCommands`, `FilePanelView`, `PluginCoordinator+Tasks`
  - `Sources/AlloyKit/Remote/RemoteBanner.swift`
  - the connection menu, where "Stop Server" already lives
- Test: `Tests/AlloyKitTests/RemoteGatingTests.swift`

**Interfaces (Produces):**
- `Workspace.remoteProcessesOff` splits into three properties:
  - `remoteTerminalsOff`: true when the daemon lacks `"pty"`;
  - `remoteAgentsOff`: true when the daemon lacks `"agents"`;
  - `remoteToolsOff`, which covers LSP and plugin processes and stays true for every remote window in this plan.
- Every call site picks the matching one. New Session and the `file-new-session` command follow `remoteAgentsOff`.
- When `hello.agentsAvailable == false`, the New Session tooltip and the sidebar empty state read `Log in at <host> once to enable agents.`, with the host alias. Terminals stay on.
- **Server-sessions commands:**
  - **"Stop Server Sessions…"** sits next to "Stop Server". It confirms with `Stop <n> sessions running on <host>? Their processes end and unsaved terminal work is lost.`, where `<n>` comes from `host.sessions`. It then calls `host.stopSessions`.
  - "Stop Server"'s existing confirmation gains the same count line when `n > 0`.
- **While disconnected:** terminals take no input (keystrokes are dropped, with the banner as the explanation). The chat composer keeps drafts and Send is disabled, as Plan 2 already does for files.

- [ ] **Step 1: Write failing tests.**
  - `gatesFollowDaemonFeatures`
  - `agentsLoginNoticeShowsHostAlias`
  - `stopServerSessionsConfirmsWithCount`
  - `stopServerMentionsRunningSessions`
  - `disconnectedTerminalIgnoresKeys`
  - `lspAndPluginsStayOffRemote`
- [ ] **Step 2: Run** `swift test --no-parallel --filter 'RemoteGatingTests|RemoteWindowTests|RemoteReadOnlyKitTests'`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the same filter. Expected: PASS.
- [ ] **Step 5: Commit** `feat(remote): turn on terminals and agents in remote windows, add Stop Server Sessions`.

### Task F: End-to-end, tripwire, perf and acceptance

**Files:**
- Modify: `Tests/AlloyKitTests/RemoteEndToEndTests.swift`, `Tests/AlloyKitTests/TripwireFlowTests.swift`, `Tests/AlloyKitTests/RemotePhase1PerfTests.swift` (renamed to `RemotePerfTests.swift`)
- Modify: `Sources/AlloyTestSupport/TranslatingHost.swift`. Give it an agent-spawn surface so a scripted agent's file calls go through the virtual root.

- [ ] **Step 1: Extend `remoteEndToEnd`.**
  - Open a remote project, start a terminal and an ACP session, and have the agent write a file.
  - Kill the link while the agent waits on a prompt.
  - Reconnect, answer the prompt, and check the file, the ledger and the terminal scrollback.
  - Quit, then reopen: the session and the shell are still there.
  - Stop Server Sessions: everything ends, and the daemon reaches idle (the `idle` marker exists).
- [ ] **Step 2: Extend the tripwire flows** with a forwarded agent read and write, and a while-away import, all against `/alloy-remote-test/<uuid>/proj`.
- [ ] **Step 3: Perf entries in `Bench/results/perf-history.jsonl`:**
  - `remote.terminal.echo_rtt_ms`: keystroke to echo over the fake ssh;
  - `remote.agent.event_latency_ms`;
  - `alloy-host.idle.rss_kb` and `alloy-host.idle.threads`, with AlloyACP and AlloyTerminal linked, after Stop Server Sessions;
  - `alloy-host.work.rss_kb` with one pty and one agent running.
  - A local perf guard must not regress.
  - If idle RSS is over 15 MB, the task is not done: profile it and fix it, or bring the numbers to the user. Don't raise the target.
- [ ] **Step 4: Run the full suite once**, `swift test --no-parallel`, with nothing else building. Known flakes must pass when re-run alone; any other failure blocks the merge.
- [ ] **Step 5: Commit** `test(remote): Plan 3 end-to-end, tripwire, perf`. Then update the memory file `alloy-remote-workspaces.md`: Plan 3 complete, its SHA, and what's deferred.

## Calls I made (for review)

- **Streams use one dynamic mux channel per attached client per stream,** with sequenced binary items. The alternative was multiplexing every stream through notifications on channel 1. Separate channels give per-stream credit, so a chatty terminal can't starve the chat or the file traffic.
- **Agent events are encoded with a new lossless `Codable` form of `ProcessEvent`,** not raw CLI lines. ACP events are synthesised and have no raw line, so one encoding serves both backends.
- **After an app restart, a reattached agent goes live from "now" plus its pending prompts.** It doesn't replay the ring, because the transcript already covers history. Mid-run reconnects resume from `lastSeq`. An in-flight streaming message that was missed shows up when it completes.
- **The MCP and hook token is a third launch file, `token`, mode 0600, in the same 0700 directory.** The spec names `mcp.json` and `settings.json`. Putting the token in its own file keeps it out of argv, the environment and the hook command line, and it is deleted with the other two.
- **Remote shells get the server's environment and login shell, with only Alloy's planner overrides on top** (`TERM`, `COLORTERM` and the `LANG` fix). The laptop's environment never crosses.
- **A running pty with no pane in this Mac's layout is adopted as a new pane,** so a second Mac sees the first Mac's shells.
- **The protocol stays at major 1, and the daemon advertises `features`.** A newer app on an older daemon keeps those features off instead of failing, and the update-when-idle path from Plan 2 brings the daemon up to date.
- **Remote-terminal busy detection uses `TerminalSession`'s output-time fallback.** No foreground-group RPC, because quitting a remote window only detaches, so no busy-quit prompt is needed.
