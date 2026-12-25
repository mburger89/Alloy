# Remote Plan 4: Linux Server Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Alloy on a Mac can open a remote workspace on a Linux server (x86_64 or arm64) over ssh, with files, git, search, terminals and agents, the same as on a Mac server today.

**Architecture:**
- `alloy-host` is cross-compiled on the Mac with the Swift static Linux SDK (musl) into two self-contained ELF binaries. They ship inside `Alloy.app` as resources, and the installer uploads the one matching `uname -sm`.
- The daemon replaces each Darwin-only piece with a Linux one:
  - inotify instead of FSEvents;
  - a `systemd --user` service instead of the launchd agent;
  - a small portable SHA-256 instead of CryptoKit;
  - libc calls guarded for musl.
- Apple-framework code that the host never runs is compiled out on Linux. A manifest switch (`ALLOY_LINUX_HOST=1`) drops the UI targets, so the Linux build never resolves Sparkle or tree-sitter.

**Tech Stack:** Swift 6.4.2 from swift.org (swiftly) with the matching Swift static Linux SDK, plus musl, inotify, systemd and Swift Testing. The test server is the local UTM VM `alloy-linux` (Ubuntu 24.04.5 arm64), and Rosetta for Linux runs the x86_64 binary on it.

**Spec:** docs/superpowers/specs/2026-11-27-remote-workspaces-design.md, phase 4 "Linux server", plus §2 (`alloy-host`, Lifetime, idle state) and §3 (install and update). Earlier plans: docs/superpowers/plans/2026-11-27-remote-plan-1-host-seam-and-wire.md (its "Plan 5" bullets are this plan), and the Plan 2 and Plan 3 files.

**User decisions (2026-12-20):**
- Linux is a fast follow to 0.2.0. Remoting into a Linux box is a primary use case.
- Test against the local UTM VM for now. A real x86_64 VPS may come later.

## Global Constraints

- **Worktree:** `~/Developer/worktrees/alloy/linux-host`, branch `linux-host` off master. `../MetalUI` resolves through the symlink in worktrees/alloy.
- **MetalUI is read-only.** Any change it needs (the known one is `PseudoTerminal.swift`'s `Glibc.` calls, which don't build on musl) goes to the "Mini MetalUI" session as a request. Don't patch around it in Alloy.
- **Linux toolchain:** Swift **6.4.2** from swift.org via `swiftly`, never Xcode's toolchain, which the static SDK doesn't support. The SDK is the matching `swift-6.4.2-RELEASE_static-linux-0.0.1`. The scripts pin both versions in one place: `scripts/linux-toolchain.env`.
- **Swift SDK names:** `aarch64-swift-linux-musl` and `x86_64-swift-linux-musl`.
- **Separate Linux build dir:** every Linux build uses `--scratch-path .build-linux`, so it never disturbs the macOS `.build`.
- **The macOS build must not change in behaviour.** The full macOS suite stays green, run with `swift test --no-parallel`, along with the frame and perf guards.
- **Guard style:**
  - Platform guards use `#if canImport(Darwin)`, `#elseif canImport(Glibc)` and `#elseif canImport(Musl)` for libc imports.
  - They use `#if os(Linux)` and `#if os(macOS)` for behaviour.
  - Never `#if arch`.
- **Code the host never runs** may be compiled out on Linux with `#if canImport(<Framework>)`. That covers `LocalServer` (Network/Security), `KnowledgePool` (SQLite3), `ThemeStore` hashing, `AppearanceStyle`'s CF calls and `StartupTrace`. **Code the host runs** gets a real Linux implementation.
- **No new package dependencies.** In particular there is no swift-crypto, and the SHA-256 is our own.
- **No TCP port on the server,** not even loopback. This is spec §3.
- **ssh sign-in is key-only,** with `-o BatchMode=yes` (spec §3).
- **No secrets** in files on either machine.
- **Idle target:** the daemon's own memory stays under 15 MB when idle, at 0% CPU.
  - On Linux "own memory" is `Anonymous + Swap` from `/proc/<pid>/smaps_rollup`, the counterpart of the macOS physical footprint; the binary's clean code pages are not counted (user decision, 2026-12-22).
  - Record RSS too, in Bench/results/perf-history.jsonl.
- **Concurrency limit:** at most 2 concurrent swift processes on this Mac, and other sessions count. Check `pgrep -fl "swift-build|swift-test|swift-frontend"` first.
- **Process hygiene:**
  - No broad pkill. Kill only your own PIDs.
  - Never use git stash.
  - Delete scratch builds, logs and copied test binaries in the VM once you've read them.
- **Commit trailers:** `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` and the session trailer the controller gives. **Never write the session URL into a doc or source file,** because the public privacy gate blocks it.
- **Tests:** neutral paths only (`/home/me`, `/alloy-remote-test/...`). Never put a real home path or user name in a test.
- **The VM:** `ssh alloy-linux` logs in as user `dev`. Use `/Applications/UTM.app/Contents/MacOS/utmctl start|stop|status|ip-address alloy-linux`. Never reinstall or reconfigure the VM beyond what a task says.

## Review Focus

1. **Agent not found because of `.bashrc`.** `claude` (or `node`) is installed by nvm or npm, and its PATH line lives in `~/.bashrc`. Ubuntu's `.bashrc` returns early for non-interactive shells, so a plain `bash -lc` misses it. Expected: Alloy still finds the agent, or names the directories it searched. Pinned in Task 7.
2. **Files created in a brand-new folder are missed.** A folder is created and filled straight away, for example by `git checkout`, `npm install` or `mkdir -p a/b && touch a/b/c`, before its inotify watch exists. Expected: the files show up in the tree and search. Pinned in Task 6.
3. **No systemd user manager.** Examples are a container, a minimal VPS, or an ssh session with no `XDG_RUNTIME_DIR`. Expected: the daemon still starts, using the setsid fallback, and connecting works. Agents warn that they stop at logout. Pinned in Task 8.
4. **Logging out without linger.** The user closes the ssh session or logs out with linger off. Expected: the app said beforehand that sessions stop at logout and offered to turn linger on. If enabling linger needs sudo, the app shows the exact command. Pinned in Tasks 8 and 10.
5. **An unsupported or odd server.** Examples are `Linux armv7l`, `Linux riscv64`, a FreeBSD server, or a server without `sha256sum`. Expected: a clear "This server isn't supported yet (<uname>)" before anything is uploaded, and the hash check falls back between `sha256sum` and `shasum -a 256`. Pinned in Task 10.

---

### Task 1: Linux build harness and a running smoke binary

Spike-shaped. This task proves the toolchain path end to end before any porting starts.

**Files:**
- Create: `scripts/linux-toolchain.env`, `scripts/linux-setup.sh`, `scripts/build-linux-host.sh`, `scripts/linux-test.sh`
- Modify: `Package.swift`
- Create: `Sources/AlloyLinuxSmoke/main.swift`, a test-only executable that imports only Foundation and prints `alloy-linux-smoke ok <uname -m>`
- Test: `Tests/ReleaseScriptTests/LinuxScriptsTests.swift`

**Interfaces:**
- Produces:
  - **Env var `ALLOY_LINUX_HOST=1`.** When set, Package.swift declares only these targets:
    - `AlloyCore`, `AlloyRPC`, `AlloyRemote`, `AlloyACP`, `AlloyTerminal`, `AlloyHost`, `AlloyFakeACP`, `AlloyTestSupport` and `AlloyLinuxSmoke`;
    - the test targets `AlloyRemoteTests`, `AlloyACPTests`, `AlloyTerminalTests` and `AlloyLinuxTests` (an empty placeholder in this task);
    - only the `MetalUI` package dependency.

    When the variable is unset, the manifest is unchanged apart from adding `AlloyLinuxSmoke`.
  - **`scripts/build-linux-host.sh <arch...> [--product <name>]`.**
    - `arch` is `aarch64` or `x86_64`, and the default product is `alloy-host`.
    - It builds with `swiftly run swift build +<pinned> -c release --swift-sdk <arch>-swift-linux-musl --scratch-path .build-linux --product <name>` under `ALLOY_LINUX_HOST=1`.
    - It strips the result with the SDK's `llvm-strip`, or the toolchain's when the SDK has none.
    - It copies the binary to `build/linux/<arch>/<name>`.
    - It prints one line per arch: `<arch> <bytes> <sha256>`.
  - **`scripts/linux-test.sh [--arch aarch64|x86_64] [--filter <regex>]`.**
    - It cross-builds the tests (`swift build --build-tests`, same SDK and scratch path).
    - It copies the test runner, `AlloyPackageTests.xctest`, plus any resource bundles and the `Tests/AlloyRemoteTests/Support` scripts into a fresh `/tmp/alloy-linux-test-<random>/` on `alloy-linux` over ssh.
    - It runs `./AlloyPackageTests.xctest --testing-library swift-testing [--filter …]` there and streams the output.
    - It deletes the remote directory on exit, and exits with the remote exit status.
  - **`scripts/linux-setup.sh`** is idempotent.
    - It installs the pinned toolchain with swiftly if it's missing.
    - It installs the pinned static SDK with `swift sdk install <url> --checksum <sha>`. The URL and checksum come from swift.org's install page for that exact version and are recorded in `linux-toolchain.env`.
    - It checks that `utmctl status alloy-linux` is `started`, and that `ssh -o BatchMode=yes alloy-linux true` works.

- [ ] **Step 1: Write `LinuxScriptsTests`.** It is shell-level: run the scripts with `--help`, and with a fake `swiftly` and `ssh` on PATH, in the style of the existing ReleaseScriptTests fakes. Cases:
  - `buildScriptRejectsUnknownArch`: `armv7` gives exit 2, and stderr contains `unsupported arch`.
  - `buildScriptPassesPinnedToolchainAndSDK`: the fake swiftly's argv contains `+6.4.2`, `--swift-sdk aarch64-swift-linux-musl` and `--scratch-path .build-linux`, and its environment has `ALLOY_LINUX_HOST=1`.
  - `linuxTestCleansRemoteDirOnFailure`: the fake ssh records an `rm -rf /tmp/alloy-linux-test-` command even when the run exits non-zero, and the script's exit status equals the remote one.
- [ ] **Step 2:** Run `swift test --no-parallel --filter LinuxScriptsTests`. Expected: they FAIL, because the scripts don't exist yet.
- [ ] **Step 3:** Write the env file, the three scripts, the manifest switch and `AlloyLinuxSmoke`. Read `ProcessInfo.processInfo.environment["ALLOY_LINUX_HOST"]` in the manifest, and build the targets array conditionally. Don't fork the file.
- [ ] **Step 4:** Run `swift test --no-parallel --filter LinuxScriptsTests`. Expected: PASS.
- [ ] **Step 5: real smoke on the VM.**
  - Run `scripts/linux-setup.sh`, then `scripts/build-linux-host.sh aarch64 x86_64 --product AlloyLinuxSmoke`.
  - Copy both binaries to the VM and run them: `ssh alloy-linux /tmp/s-aarch64` prints `alloy-linux-smoke ok aarch64`.
  - Enable Rosetta for the VM first, as follows. Stop the VM, then set the UTM Apple-backend config's Rosetta option, via the AppleScript `configuration` or `config.plist` `Virtualization > Rosetta = true`. Start it. In the guest, mount the `rosetta` virtiofs share at `/media/rosetta` and register binfmt with `update-binfmts` or `/proc/sys/fs/binfmt_misc/register`, as Apple's "Running Intel Binaries in Linux VMs with Rosetta" describes. Make both persistent in `/etc/fstab` and a systemd-binfmt `.conf`.
  - Then `/tmp/s-x86_64` prints `alloy-linux-smoke ok x86_64`.
  - If Rosetta can't be made to work, record a ledger ruling and continue with x86_64 build-only. Task 11 then says so.
- [ ] **Step 5b:** Record the stripped smoke binary sizes in the report.
  - The `alloy-host` sizes come in Task 5. If stripped `alloy-host` is over 40 MB per arch, the controller raises it with the user before Task 10 bundles it. The choice is to bundle both arches, or to download from the GitHub release on first connect.
- [ ] **Step 6:** Run `ALLOY_LINUX_HOST=1 scripts/build-linux-host.sh aarch64` for `alloy-host`. It is **expected to fail.** Save the compiler's error list, sorted by file, to the SDD workspace as `linux-build-errors-baseline.txt`. That list is the work list for Tasks 2–5.
  - If MetalUI's `MetalUITerminal` or `CPseudoTerminal` fails on musl, write the exact errors into a request to Mini MetalUI right away, and note the request in the ledger. Tasks 2–4 don't depend on it, but Task 5 links it.
- [ ] **Step 7:** Commit with the message `build(linux): static-SDK harness, manifest switch, VM test runner`.

### Task 2: Portable SHA-256

**Files:**
- Create: `Sources/AlloyCore/Hashing/SHA256Digest.swift`
- Modify: every CryptoKit user. In the host closure that is `Ledger/ProjectLedger.swift`, `Agents/WhileAwayEntry.swift`, `AlloyHost/Agents/EditSnapshots.swift`, `AlloyRemote/ProjectStoreKey.swift`, `AlloyRemote/HostSocket.swift` and `AlloyRemote/HostInstaller.swift`. `Themes/ThemeStore.swift` stays on CryptoKit behind `#if canImport(CryptoKit)`, because the host never loads themes.
- Test: `Tests/AlloyCoreTests/SHA256DigestTests.swift`

**Interfaces:**
- Produces:
  - `public enum SHA256Digest`, with:
    - `static func hash(_ data: some DataProtocol) -> [UInt8]` (32 bytes);
    - `static func hex(_ data: some DataProtocol) -> String` (64 lowercase hex characters);
    - `static func hashFile(at url: URL, chunkSize: Int = 1 << 20) throws -> [UInt8]`, which streams the file and never reads it whole.
  - It uses CryptoKit where `canImport(CryptoKit)`, and otherwise a pure-Swift FIPS 180-4 implementation, `PortableSHA256`. That type stays `internal` but is testable everywhere.

- [ ] **Step 1: Write the tests.**
  - `portableMatchesKnownVectors`: `""` gives `e3b0c442…b855`; `"abc"` gives `ba7816bf…15ad`; the 448-bit NIST message `"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"` gives `248d6a61…06c1`; one million `"a"` gives `cdc76e5c…c0`. Write out the full digests from FIPS 180-4.
  - `portableMatchesCryptoKitOnRandomInputs`: 200 inputs, with lengths 0…4097 including 55, 56, 63, 64 and 65 (the padding edges), from a seeded generator, compared with CryptoKit.
  - `hashFileStreamsInChunks`: a 5 MB temp file with `chunkSize: 4096` equals the hash of the whole data.
  - `portableThroughput`: hashing 64 MB takes under 0.5 s in a release build. Mark it with `.enabled(if: isReleaseBuild)`, and record the figure in the report.
- [ ] **Step 2:** Run the tests. Expected: FAIL (the symbols are undefined).
- [ ] **Step 3:** Implement it, then switch every listed caller. `HostPaths.version` and `HostInstaller` must give byte-identical results to before, because they're the first 16 hex characters of the same digest.
- [ ] **Step 4:** Run `swift test --no-parallel --filter "SHA256Digest|HostSocket|HostInstaller|ProjectLedger|EditSnapshot"`. Expected: PASS.
- [ ] **Step 5:** Commit with the message `feat(core): portable SHA-256; host closure off CryptoKit`.

### Task 3: AlloyCore compiles for Linux

**Files:** the AlloyCore files on Task 1's baseline error list. Known from the survey:
- `Editor/FileWatcher.swift`: guard the whole FSEvents file with `#if canImport(CoreServices)`. Move `FileChangeSource` and `realPath(_:)` (plain `realpath(3)`) to a new `Editor/FileChangeSource.swift` that compiles everywhere, and update the four `FSEventsSource.realPath` callers.
- `Coordination/LocalServer.swift`: put `#if canImport(Network)` around the type. Move `LocalServer.maxBodyBytes` to a constant the host can see (`MCPLimits.maxBodyBytes` in a new small file). Guard its callers that the host doesn't use.
- `Knowledge/KnowledgePool.swift` and its dependants: `#if canImport(SQLite3)`, since notes stay on the laptop per spec §Inventory.
- `Model/Workspace.swift`: `OSAllocatedUnfairLock` becomes a small `UnfairLock` wrapper, a `pthread_mutex_t` box on Linux and `os_unfair_lock` on Darwin, in `Concurrency/UnfairLock.swift`. `trashItem` goes behind `#if os(macOS)`, and Linux throws `CocoaError(.featureUnsupported)`.
- `Host/LocalFileSystem.swift` and `Model/ScratchFolder.swift`: replace `Darwin.`-qualified calls with unqualified libc calls through a portable import.
- `Host/HostTypes.swift`: the `st_mtimespec`/`st_ctimespec` fields become `st_mtim`/`st_ctim` on Linux.
- `Knowledge/NotesTools.swift`: `F_GETPATH` becomes `readlink("/proc/self/fd/<fd>")` on Linux.
- `StartupTrace.swift` and `Themes/AppearanceStyle.swift`: guard them.
- `Process/ProcessRunner.swift` and `ClaudeProcess.swift`: put `F_SETNOSIGPIPE` behind `#if canImport(Darwin)`. On Linux, SIGPIPE is ignored process-wide by the daemon (Task 5), and the pipes rely on `EPIPE`.
- `Git/GitExecutable.swift`: do the `xcode-select` shim check only on macOS. On Linux, `/usr/bin/git` (or `git` on PATH) is used as is.
- **Create:** `Sources/AlloyCore/Platform/LibC.swift`, a single place doing `@_exported import Darwin`, `Glibc` or `Musl`.
- **Test:** `Tests/AlloyCoreTests/UnfairLockTests.swift` and `Tests/AlloyCoreTests/GitExecutableTests.swift` (add a case).

**Interfaces:**
- Produces:
  - `FileChangeSource` (unchanged protocol);
  - `FileWatchPaths.realPath(_ path: String) -> String`;
  - `UnfairLock<State>`, with `withLock<R>(_ body: (inout State) throws -> R) rethrows -> R`;
  - `MCPLimits.maxBodyBytes: Int` (same value as before).

- [ ] **Step 1: Write the tests.**
  - `unfairLockSerialisesConcurrentIncrements`: 8 tasks each add 10 000. Expected: 80 000.
  - `gitOnLinuxSkipsXcodeSelect`: give the resolver an `os: .linux` parameter, or an injected `xcodeSelect` probe. With `/usr/bin/git` and no `DEVELOPER_DIR`, it resolves to `/usr/bin/git` without calling the probe.
- [ ] **Step 2:** Run them. Expected: FAIL.
- [ ] **Step 3:** Make the changes. The rule is from Global Constraints: compile out what the host never runs, and port what it runs. For any type where you're unsure whether the host runs it, check whether `AlloyHost`'s sources reach it, and say which way you decided in the report.
- [ ] **Step 4:** Run `ALLOY_LINUX_HOST=1 scripts/build-linux-host.sh aarch64`. Expected: no AlloyCore errors left. Later targets may still fail.
- [ ] **Step 5:** Run the full macOS suite with `swift test --no-parallel`. Expected: green, apart from the known AlloyLSPTests flakes. Confirm any flake on a rerun.
- [ ] **Step 6:** Commit with the message `port(core): AlloyCore builds for Linux musl`.

### Task 4: AlloyRPC, AlloyACP, AlloyTerminal and AlloyRemote compile for Linux

**Files:** from the baseline list. Known:
- `AlloyRPC/ServerProcess.swift`, `AlloyACP/ACPProcess.swift` and `AlloyRemote/SSHProcess.swift`: put `F_SETNOSIGPIPE` behind a guard.
- Each `#if canImport(Darwin) … #else import Glibc` gets a `#elseif canImport(Musl)` branch, or is replaced by `LibC.swift`'s re-export.
- `AlloyRemote/HostSocket.swift`: on Linux, `maxSocketPathBytes` becomes 108.
- `AlloyRemote/SystemNetworkEvents.swift`: check that the non-Darwin branch builds.

**Interfaces:** no new API.

- [ ] **Step 1:** Run `ALLOY_LINUX_HOST=1 scripts/build-linux-host.sh aarch64`, then fix until the only remaining errors are in `AlloyHost` or MetalUI.
- [ ] **Step 2:** Run `swift test --no-parallel --filter "AlloyRPCTests|AlloyACPTests|AlloyTerminalTests|AlloyRemoteTests"` on macOS. Expected: PASS.
- [ ] **Step 3:** Commit with the message `port: RPC, ACP, terminal and remote layers build for Linux`.

### Task 5: `alloy-host` links and serves on Linux; the host test suite runs on the VM

**Files:**
- Modify:
  - `AlloyHost/Bridge.swift`: use the portable `posix_spawn` types, following `ServerProcess.swift:155-161`, and confirm that `posix_spawn_file_actions_addclosefrom_np` exists in this musl. If it doesn't, close fds in the child via `POSIX_SPAWN_CLOEXEC_DEFAULT` or an fd sweep.
  - `AlloyHost/Idle.swift` and `ConnectionWriter.swift`: `malloc_trim` exists only on glibc. Musl needs no call, because mallocng returns memory itself. Guard with `#if canImport(Glibc)`.
  - `AlloyHost/WorkerPool.swift`: put `autoreleasepool` behind `#if canImport(ObjectiveC)`.
  - `AlloyHost/Daemon.swift`: on Linux, call `signal(SIGPIPE, SIG_IGN)` at `run` start.
  - `AlloyHost/Services/HostInfoService.swift`: `os` comes from `uname().sysname`, giving `"Darwin"`→`"macOS"` and `"Linux"`→`"Linux"`.
- Create: `Tests/AlloyLinuxTests/HostOnLinuxTests.swift`
- Modify: AlloyRemoteTests files that import `OSLog` or `CryptoKit`. Guard them, or switch them to `SHA256Digest`.

**Interfaces:**
- Consumes: Task 2's `SHA256Digest` and Task 3's `LibC`.
- Produces: `HelloResult.os` is `"Linux"` on Linux. Task 10 reads it.

- [ ] **Step 1: Write `HostOnLinuxTests`, compiled only `#if os(Linux)`.**
  - `versionIsFirst16HexOfOwnBinary`: `HostPaths.version` equals the first 16 characters of `SHA256Digest.hex` of `/proc/self/exe`'s bytes. Spawn `alloy-host --version` from the test bundle's sibling build product.
  - `helloReportsLinux`: an in-process daemon on a temp `ALLOY_HOST_HOME` answers `host.hello` with `os == "Linux"` and `arch` either `aarch64` or `x86_64`.
  - `daemonSurvivesClientEPIPE`: a client connects, sends a read request for a 4 MB file, and closes mid-reply. Expected: the daemon is still accepting connections 200 ms later.
- [ ] **Step 2:** Build. If MetalUI's musl fix hasn't landed yet, the ledger records "blocked on Mini MetalUI". Continue with Task 6, which doesn't link the terminal, then come back.
- [ ] **Step 3:** Run `scripts/build-linux-host.sh aarch64` (expected: an ELF `build/linux/aarch64/alloy-host`), then `ssh alloy-linux` and run `--version`. Expected: 16 hex characters.
- [ ] **Step 4:** Run `scripts/linux-test.sh`.
  - **Expected:** AlloyRemoteTests, AlloyACPTests, AlloyTerminalTests and AlloyLinuxTests all pass on the VM.
  - **macOS-only tests:** a test that is about macOS-only behaviour (launchd and `LaunchAgentTests` are the expected ones) gets `.enabled(if: isMacOS)` with a one-line reason.
  - **Never weaken an assertion** to make it pass on Linux. A real Linux failure is a bug to fix.
  - **Report:** list every test you gated and why.
- [ ] **Step 5:** Run the macOS suite. Expected: green.
- [ ] **Step 6:** Commit with the message `port(host): alloy-host links and passes the host suite on Linux`.

### Task 6: inotify watcher

**Files:**
- Create: `Sources/AlloyCore/Editor/InotifySource.swift` (`#if os(Linux)`)
- Modify: `AlloyHost/Services/WatchService.swift:135`. It builds its source via `FileChangeSources.make(root:)`, which returns FSEvents on macOS and inotify on Linux.
- Test: `Tests/AlloyLinuxTests/InotifySourceTests.swift`

**Interfaces:**
- Produces:
  - `enum FileChangeSources { static func make(root: URL) -> any FileChangeSource }`;
  - `final class InotifySource: FileChangeSource`.
- Event contract: the same as `FSEventsSource`.
  - Absolute file paths, batched.
  - The same `isIgnored` rules: `.build/`, `node_modules/` and `.swiftpm/` are dropped, and `.git/` is forwarded.
  - `IN_Q_OVERFLOW`, or a watch it couldn't add (`ENOSPC` from `max_user_watches`), becomes the `<root>/` rescan marker. Log it once with the limit's value.

**Behaviour (decided):**
- One inotify fd per source. It is read on a dedicated `DispatchSource.makeReadSource`.
- The mask is `IN_CREATE | IN_DELETE | IN_MODIFY | IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR` for directories.
- Watches are added on every non-ignored directory, walking the tree at start. The walk runs on the worker queue, not the read source.
- On `IN_CREATE|IN_ISDIR` or `IN_MOVED_TO|IN_ISDIR`: add the watch first, **then** list the new directory and emit every entry already there. That closes the race in Review Focus #2.
- Batches are coalesced over 50 ms, matching the existing FSEvents latency constant. Use the same constant, not a new number.
- `stop()` closes the fd. Watches are dropped on idle, as spec §2 says.

- [ ] **Step 1: Write the tests.** All run on Linux through `scripts/linux-test.sh --filter InotifySource`.
  - `reportsFileWriteInNestedDir`.
  - `newDirFilledImmediatelyIsReported`: `mkdir -p a/b && touch a/b/c` in one shell call. Expected: `a/b/c` is reported.
  - `renameReportsBothPaths`.
  - `ignoredDirsAreSilent`: writes under `node_modules/x` give no batch within 300 ms.
  - `gitDirIsForwarded`.
  - `overflowBecomesRescan`: lower `max_queued_events` in a test-only path by injecting a fake fd reader that yields `IN_Q_OVERFLOW`. Expected: `<root>/`.
  - `watchLimitBecomesRescan`: the injected `addWatch` returns `ENOSPC`. Expected: `<root>/` and one log line.
- [ ] **Step 2:** Run them on the VM. Expected: FAIL.
- [ ] **Step 3:** Implement it, and wire `FileChangeSources`.
- [ ] **Step 4:** Run the tests on the VM. Expected: PASS. Then run the WatchService tests on the VM.
- [ ] **Step 5:** Run the macOS suite. Expected: green, since the FSEvents path is unchanged.
- [ ] **Step 6:** Commit with the message `feat(host): inotify watcher on Linux`.

### Task 7: Login shell PATH and agents on Linux

**Files:**
- Modify:
  - `AlloyCore/Process/ClaudeLocator.swift:77-114,159-174`. On Linux, the login shell is `getpwuid(getuid()).pw_shell`, falling back to `/bin/sh`. It runs with `-l -i -c <same probe>`, with stdin `/dev/null`, and the same 5 s timeout and marker parsing. macOS keeps `/bin/zsh -lc` unchanged.
  - Extra fallback directories on Linux, after the shell result:
    - `~/.local/bin`, where Claude Code's native installer puts it;
    - `~/.npm-global/bin`;
    - every `~/.nvm/versions/node/*/bin`, newest first by version sort;
    - `~/.bun/bin`;
    - `/usr/local/bin`;
    - `/usr/bin`.
  - `AlloyHost/Services/HostInfoService.swift:60`. On Linux `agentsAvailable` is true. Agents use the server's own logins (spec §Inventory), and Linux has no GUI-session Keychain problem.
- Test: `Tests/AlloyLinuxTests/LoginShellTests.swift` and `Tests/AlloyCoreTests/ClaudeLocatorTests.swift` (macOS: unchanged argv).

**Interfaces:**
- Produces: `ClaudeLocator.loginShellArgv(platform:) -> [String]`, injectable for tests. It returns `["/bin/zsh","-lc"]` on macOS and `[pw_shell,"-l","-i","-c"]` on Linux.

- [ ] **Step 1: Write the tests.**
  - `bashrcOnlyPathIsFound` (Linux). Use a temp HOME with a `.bashrc` that has the Ubuntu early return for non-interactive shells (`case $- in *i*) ;; *) return;; esac`), followed by `export PATH=$HOME/fakebin:$PATH`. Put an executable `fakebin/claude` there, and set `SHELL=/bin/bash`. Expected: the located path is that file.
  - `noisyInteractiveShellStillParses`: a `.bashrc` that echoes a banner and runs `stty` doesn't break the marker parsing.
  - `nvmNewestWins`: `~/.nvm/versions/node/v18.0.0/bin/claude` and `v22.1.0/bin/claude` both exist. Expected: v22 is chosen.
  - `macOSArgvUnchanged`: `loginShellArgv(platform: .macOS) == ["/bin/zsh","-lc"]`.
  - `agentsFeatureOnLinux`: `host.hello` features contain `agents` on Linux without launchd.
- [ ] **Step 2:** Run them. Expected: FAIL.
- [ ] **Step 3:** Implement it.
- [ ] **Step 4:** Run them on the VM and on macOS. Expected: PASS.
- [ ] **Step 5:** Commit with the message `feat(host): login-shell PATH and agents on Linux servers`.

### Task 8: `systemd --user` service, linger status and the setsid fallback

**Files:**
- Create: `Sources/AlloyHost/SystemdUnit.swift` (`#if os(Linux)`)
- Modify:
  - `AlloyHost/Bridge.swift` `connectStartingDaemon`. Use launchd on macOS. On Linux, try `SystemdUnit.start`, then fall back to the existing setsid `startDaemon()`.
  - `AlloyHost/main.swift` `stop`.
  - `Daemon.stopProcess`.
  - `HostInfoService`, which adds `linger` and `supervisor` to `HelloResult`.
- Test: `Tests/AlloyLinuxTests/SystemdUnitTests.swift`

**Interfaces:**
- Produces:
  - `HelloResult.supervisor: String?`, one of `"launchd"`, `"systemd"` or `"none"`.
  - `HelloResult.linger: Bool?`, which is nil on macOS.
  - Both fields are optional on the wire, so an older app ignores them. No protocol-major bump.
- **Unit (decided):**
  - The file is `~/.config/systemd/user/alloy-host.service`, or under `$XDG_CONFIG_HOME` when set.
  - It contains:
    ```
    [Unit]
    Description=Alloy remote workspace server
    [Service]
    ExecStart=<home>/current/alloy-host daemon
    Environment=ALLOY_HOST_HOME=<home>
    Restart=on-failure
    RestartSec=1
    [Install]
    WantedBy=default.target
    ```
  - Exit 75 (`restartExitCode`) is a failure, so systemd restarts into the new `current`. That matches launchd's `KeepAlive {SuccessfulExit:false}`.
  - Start with `systemctl --user daemon-reload` and then `systemctl --user enable --now alloy-host.service`. Rewrite the file only when its bytes differ.
  - Stop with `systemctl --user disable --now alloy-host.service`, then remove the file and reload.
  - `systemctl` is overridable through `ALLOY_SYSTEMCTL` for tests, as `ALLOY_LAUNCHCTL` is today.
  - **Usable test:** `systemctl --user is-system-running` exits 0, or prints `degraded`, **and** `XDG_RUNTIME_DIR` is set. Otherwise use the fallback.
  - **Linger:** `loginctl show-user "$USER" -p Linger --value` equals `yes`. A failure counts as false.
- **Setsid fallback logging:** stderr goes to `<home>/daemon.log`, opened `O_APPEND|O_CREAT`, mode 0600, and truncated at start when it's over 1 MB. Under systemd, stderr goes to the journal unchanged.

- [ ] **Step 1: Write the tests.** They use a fake `systemctl` and `loginctl` that record their argv.
  - `writesUnitAndEnablesIt`: the unit text is exactly as above, with `<home>` substituted, and the argv sequence is `daemon-reload`, then `enable --now alloy-host.service`.
  - `unchangedUnitIsNotRewritten`: the mtime is unchanged on a second start.
  - `noUserManagerFallsBackToSetsid`: the fake `is-system-running` exits 1 and `XDG_RUNTIME_DIR` is unset. Expected: the daemon starts via the fallback, and hello says `supervisor == "none"`.
  - `stopDisablesAndRemovesUnit`.
  - `lingerReported`: the fake `loginctl` prints `yes`, then `no`, and `hello.linger` follows.
  - `fallbackLogsToFile`.
- [ ] **Step 2:** Run them on the VM. Expected: FAIL.
- [ ] **Step 3:** Implement it.
- [ ] **Step 4:** Run them on the VM. Expected: PASS. Then try the real thing: after `alloy-host bridge </dev/null` from an ssh session, `systemctl --user status alloy-host` is active. After `alloy-host stop` it's gone.
- [ ] **Step 5:** Commit with the message `feat(host): systemd user service and linger status on Linux`.

### Task 9: Idle memory on Linux

**Files:**
- Modify: `Bench/Sources/...`, the existing alloy-host idle bench (find it with `grep -rn "footprint" Bench/Sources`). Add a `--ssh <alias>` mode that reads `/proc/<pid>/smaps_rollup` on the server.
- Test: `Bench/Tests/.../HostIdleLinuxParseTests.swift`, which parses a `smaps_rollup` fixture.

**Interfaces:**
- Produces: perf-history lines with `"platform":"linux-aarch64"`, `private_kb` and `rss_kb`.

- [ ] **Step 1:** Write the parse test with a real `smaps_rollup` sample. Expected private = Private_Clean + Private_Dirty, in kB.
- [ ] **Step 2:** Run it. Expected: FAIL. Implement it. Run it again. Expected: PASS.
- [ ] **Step 3:** Measure on the VM: the daemon idle after one attach and detach, 3 runs, median. **Target: Anonymous + Swap under 15 MB (user decision, 2026-12-22), and 0% CPU over 60 s** (`/proc/<pid>/stat` utime+stime unchanged). Record to perf-history.
  - Ask the local Claude sessions for a quiet window first, following the GPU and perf-run turn-taking rule. Any load on the Mac affects the VM.
- [ ] **Step 4:** If over target, report the breakdown. Don't change the target.
- [ ] **Step 5:** Commit with the message `bench: alloy-host idle memory on Linux servers`.

### Task 10: The app installs on Linux servers

**Files:**
- Modify:
  - `AlloyRemote/HostInstaller.swift`:
    - Accept `Darwin arm64`, `Linux x86_64` and `Linux aarch64`. Anything else throws `.unsupported(uname)` **before** any upload.
    - Pick the binary per platform via `HostBinary.locate(for: ServerPlatform)`.
    - The verify command becomes `if command -v sha256sum >/dev/null 2>&1; then sha256sum <tmp>; else shasum -a 256 <tmp>; fi`.
  - `AlloyRemote/HostBinary` (in the same file):
    - macOS uses `Contents/Helpers/alloy-host` (unchanged).
    - Linux uses `Contents/Resources/linux/<arch>/alloy-host`, a resource, not a Helper: codesign must not treat ELF as nested code.
    - Dev fallback: `build/linux/<arch>/alloy-host`.
    - The version hash stays per binary, cached per path.
  - `scripts/bundle-macos.sh`:
    - Run `scripts/build-linux-host.sh aarch64 x86_64`, then copy into `Contents/Resources/linux/<arch>/`. Don't sign the ELF files.
    - `--no-linux` skips them for quick local bundles. Releases never pass it.
  - `scripts/release-macos.sh`:
    - Verify both ELF files exist, and that `file` reports `ELF 64-bit` with the right machine.
    - Print their sizes into the release log.
  - The `Tests/ReleaseScriptTests` fixtures and the `PackagingTests` fake build: both gain the two Linux binaries.
  - `AlloyKit`:
    - When `hello.os == "Linux"`, `supervisor == "systemd"` and `linger == false`, the remote window shows a one-time banner: "Sessions on <host> stop when you log out. Keep them running?" Its buttons are **Keep running** and **Not now**.
    - **Keep running** runs `loginctl enable-linger` over the existing ssh link. On success the banner goes away. On failure, for example when polkit says no, the banner shows "Run this on <host>: `sudo loginctl enable-linger <user>`" with **Copy**.
    - With `supervisor == "none"` the banner says "Sessions on <host> stop when you log out (no systemd user session)", with no button.
    - "Not now" is remembered per host in the window's settings. Never run linger silently (spec §2).
  - `ConnectWindow` copy: "This server isn't supported yet (<uname>)" stays as is. Remove any "Apple silicon Mac" wording that now misleads.
- Test: `Tests/AlloyRemoteTests/HostInstallerTests.swift` (new cases), `Tests/AlloyKitTests/LingerBannerTests.swift`, and the ReleaseScript and Packaging tests.

**Interfaces:**
- Consumes: Task 5's `HelloResult.os` and Task 8's `supervisor` and `linger`.
- Produces:
  - `enum ServerPlatform: Equatable { case macOSArm64, linuxX86_64, linuxAarch64; init?(uname: String) }`;
  - `HostBinary.locate(for:) -> URL?`.

- [ ] **Step 1: Write the tests.**
  - `ServerPlatform(uname:)`:
    - `"Linux x86_64"` gives `.linuxX86_64`, and `"Linux aarch64"` gives `.linuxAarch64`.
    - `"Linux armv7l"`, `"Linux riscv64"`, `"FreeBSD amd64"`, `"Darwin x86_64"` and `""` give nil.
  - `unsupportedServerUploadsNothing`: the fake ssh sees only the probe command.
  - `linuxUploadsTheMatchingBinary`: the uploaded stdin bytes' SHA equals `build/linux/aarch64/alloy-host`'s.
  - `verifyFallsBackToShasum`: the fake server has no `sha256sum`, and the install still succeeds.
  - `LingerBannerTests`:
    - systemd with linger off shows the banner.
    - Keep running succeeding hides it.
    - Keep running failing shows the sudo command.
    - `supervisor none` shows the no-button text.
    - Not now persists per host.
  - Release script: a missing Linux binary fails with `linux/x86_64/alloy-host missing`.
  - Packaging: the bundle contains both, and codesign verification still passes.
- [ ] **Step 2:** Run them. Expected: FAIL.
- [ ] **Step 3:** Implement it.
- [ ] **Step 4:** Run the full macOS suite. Expected: green.
- [ ] **Step 5:** Commit with the message `feat(remote): install and run alloy-host on Linux servers`.

### Task 11: End to end on the VM, x86_64, and docs

**Files:**
- Modify:
  - `README.md` (remote section);
  - `docs/remote-acceptance.md`: add a Linux section. Also fix its stale "come in a later update" line to match what ships.
  - `Bench/Sources/BenchCore/LandingContent.swift`: the FAQ answer becomes "…another Mac or a Linux server (x86_64 or arm64)…". Remove "Linux servers are not supported yet". Regenerate `Bench/site/index.html` the way the 0.2.0 site change did. **This waits until the release that ships this.**

- [ ] **Step 1: Hands-on acceptance.** Use a bundle built with `scripts/bundle-macos.sh`, a fresh `ALLOY_DATA_DIR` and a throwaway demo repo on the VM (`git init` under `~/demo`). Check each of these:
  - Connect to `alloy-linux` installs, and the window opens.
  - The tree shows the repo.
  - Open, edit and save a file; `cat` it over ssh to confirm.
  - Create a file on the VM over ssh, and it appears in the tree.
  - Search works.
  - Git status and diff work.
  - A terminal runs `uname -m` and prints `aarch64`.
  - The linger banner flow works.
  - Stop Server Sessions and Stop Server work, and `systemctl --user status alloy-host` shows it inactive afterwards.
  - Reconnect after `utmctl stop` and `start`.
  - **An agent turn needs the user:** Claude Code must be installed and signed in on the VM with its own login (spec: server-side logins). Ask the controller to ask the user. Until then, cover agents with the fake agent in the test suite.
  - Screen use follows the UX-pass rules: message the local sessions first, take window-id shots only, and keep shots on the Mac.
- [ ] **Step 2: x86_64.** With Rosetta enabled in Task 1, the installer test path runs the x86_64 binary on the VM. Force it with a test hook, `ALLOY_SERVER_PLATFORM=linux-x86_64`, which is read only in DEBUG builds. Run `scripts/linux-test.sh --arch x86_64 --filter "HostOnLinux|InotifySource|SystemdUnit"`. Expected: PASS. If Rosetta was ruled out in Task 1, record "x86_64 built, not run" in the report and the docs.
- [ ] **Step 3:** Update the docs. Linux requirements are a systemd user session for persistence (optional) and `sha256sum` or `shasum`. Explain linger in one sentence.
- [ ] **Step 4:** Full macOS suite and `scripts/linux-test.sh`, both arches. Expected: green.
- [ ] **Step 5:** Commit with the message `docs(remote): Linux servers`.
