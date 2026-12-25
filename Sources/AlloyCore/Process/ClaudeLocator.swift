import Foundation

public struct ClaudeNotFound: Error, Equatable {
    public var tried: [String]
    public init(tried: [String]) { self.tried = tried }
}

public enum ClaudeLocator {
    /// Which kind of machine runs the lookup. macOS keeps `/bin/zsh -lc`; a Linux server uses the user's own shell.
    public enum Platform: Sendable {
        case macOS, linux
        public static var current: Platform {
            #if os(Linux)
            .linux
            #else
            .macOS
            #endif
        }
    }

    /// The shell command line before the script: `["/bin/zsh", "-lc"]` on macOS, `[shell, "-l", "-i", "-c"]` on Linux
    /// (interactive, so a `.bashrc` that returns early for non-interactive shells still sets the PATH). `shell` is the
    /// Linux user's shell; nil asks the password entry (see `resolveLoginShell`).
    public static func loginShellArgv(platform: Platform = .current, shell: String? = nil) -> [String] {
        switch platform {
        case .macOS: return ["/bin/zsh", "-lc"]
        case .linux: return [shell ?? resolveLoginShell(entryShell: PasswordEntry.current()?.shell), "-l", "-i", "-c"]
        }
    }

    /// The shell of the password entry when it is set and executable, else `/bin/sh`. A `nologin` or `false` shell is
    /// executable, runs and fails; the fallback folders then answer.
    public static func resolveLoginShell(entryShell: String?,
                                         // host-local: checks the server user's login shell on the machine this runs on
                                         isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String {
        guard let entryShell, !entryShell.isEmpty, isExecutable(entryShell) else { return "/bin/sh" }
        return entryShell
    }

    /// The install folders tried after the login shell's answer, in order. macOS: `~/.local/bin`, Homebrew, `/usr/local/bin`.
    /// Linux: `~/.local/bin` (Claude Code's native installer), `~/.npm-global/bin`, every `~/.nvm/versions/node/<version>/bin`
    /// (newest first), `~/.bun/bin`, `/usr/local/bin`, `/usr/bin`.
    public static func fallbackDirectories(platform: Platform = .current, home: String,
                                           // host-local: lists the nvm versions of the user's home on the machine this runs on
                                           listDirectory: (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }) -> [String] {
        switch platform {
        case .macOS:
            return ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        case .linux:
            let nvm = "\(home)/.nvm/versions/node"
            return ["\(home)/.local/bin", "\(home)/.npm-global/bin"]
                + nodeVersionDirectories(listDirectory(nvm)).map { "\(nvm)/\($0)/bin" }
                + ["\(home)/.bun/bin", "/usr/local/bin", "/usr/bin"]
        }
    }

    /// `vMAJOR[.MINOR[.PATCH...]]` names, newest first by number (v9 < v18 < v22); other names are not versions and are dropped.
    static func nodeVersionDirectories(_ names: [String]) -> [String] {
        func version(_ name: String) -> [Int]? {
            guard name.first == "v" else { return nil }
            let parts = name.dropFirst().split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            guard !parts.isEmpty, !parts.contains(where: { $0 == nil }) else { return nil }
            return parts.compactMap { $0 }
        }
        return names.compactMap { n in version(n).map { (n, $0) } }
            .sorted { a, b in
                for i in 0..<max(a.1.count, b.1.count) {
                    let x = i < a.1.count ? a.1[i] : 0, y = i < b.1.count ? b.1[i] : 0
                    if x != y { return x > y }
                }
                return a.0 < b.0
            }.map(\.0)
    }

    /// The PATH to hand to programs started for this user. macOS: the login shell's, unchanged. Linux: the shell's entries, then
    /// the fallback folders that exist (a tool found only there, such as one under nvm, needs `node` from the same folder),
    /// without duplicates; a shell that failed leaves the fallback folders alone.
    public static func loginPATH(shellPATH: String?, home: String, platform: Platform = .current,
                                 // host-local: checks the install folders of the user's home on the machine this runs on
                                 isDirectory: (String) -> Bool = { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &d) && d.boolValue },
                                 // host-local: lists the nvm versions of the user's home on the machine this runs on
                                 listDirectory: (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }) -> String? {
        guard platform == .linux else { return shellPATH }
        let extra = fallbackDirectories(platform: .linux, home: home, listDirectory: listDirectory).filter(isDirectory)
        return mergePATH(login: shellPATH, existing: extra.joined(separator: ":"))
    }

    public static func locate(override: String?, loginShellLookup: () -> String?,
                              isExecutable: (String) -> Bool, home: String, platform: Platform = .current) throws -> URL {
        var candidates: [String] = []
        if let override, !override.isEmpty { candidates.append(override) }
        if let found = loginShellLookup(), !found.isEmpty { candidates.append(found) }
        candidates += fallbackDirectories(platform: platform, home: home).map { "\($0)/claude" }
        // host-local: locates the claude CLI on this Mac
        for c in candidates where isExecutable(c) { return URL(fileURLWithPath: c) }
        throw ClaudeNotFound(tried: candidates)
    }

    /// What one login-shell call reported.
    public struct LoginShellInfo: Sendable, Equatable {
        public var claude: String?
        public var path: String?
        public init(claude: String?, path: String?) { self.claude = claude; self.path = path }
    }

    private static let marker = "ALLOY_LOGIN_PATH="

    /// Parses the output of the login-shell probe. Login shells may print banners first: the `claude` answer
    /// is the last absolute-path line, and the PATH is the marked line.
    public static func parseLoginShellOutput(_ out: String) -> LoginShellInfo {
        var claude: String?, path: String?
        for line in out.split(whereSeparator: \.isNewline).map(String.init) {
            if line.hasPrefix(marker) {
                let value = String(line.dropFirst(marker.count))
                if !value.isEmpty { path = value }
            } else if line.hasPrefix("/") {
                claude = line
            }
        }
        return LoginShellInfo(claude: claude, path: path)
    }

    /// Merges the login shell's PATH into the existing one: login entries first, then the existing entries
    /// that are not already listed. Nothing is removed.
    public static func mergePATH(login: String?, existing: String?) -> String? {
        guard let login, !login.isEmpty else { return existing }
        var seen = Set<Substring>(), out: [Substring] = []
        for entry in login.split(separator: ":", omittingEmptySubsequences: true) + (existing ?? "").split(separator: ":", omittingEmptySubsequences: true)
        where seen.insert(entry).inserted { out.append(entry) }
        return out.joined(separator: ":")
    }

    private static let cache = NSLock()
    nonisolated(unsafe) private static var cached: LoginShellInfo?
    #if os(Linux)
    private static let linuxCache = LoginShellCache(now: monotonicSeconds, run: {
        probeLoginShellOutcome(shell: nil, environment: nil)
    })
    #endif

    /// The login shell's answers, asked once per run (one shell call serves the `claude` lookup and the PATH). On Linux the PATH
    /// also lists the fallback folders (`loginPATH`), looked at on each call so an nvm version installed later is on it, and a
    /// failed shell run is remembered for 60 s only (`LoginShellCache`).
    public static func loginShell() -> LoginShellInfo {
        #if os(Linux)
        var info = linuxCache.lookup(needClaude: false)
        // host-local: the home of the user the daemon runs as. (The shell comes from the password entry, this from $HOME; they agree on a real server.)
        info.path = loginPATH(shellPATH: info.path, home: NSHomeDirectory())
        return info
        #else
        cache.lock(); defer { cache.unlock() }
        if let cached { return cached }
        let info = runLoginShell()
        cached = info
        return info
        #endif
    }

    /// Forgets the cached login-shell answers so the next call asks the shell again.
    public static func resetLoginShellCache() {
        #if os(Linux)
        linuxCache.reset()
        #else
        cache.lock(); cached = nil; cache.unlock()
        #endif
        CommandLocator.resetCache()
    }

    /// `claude` as the login shell resolves it; nil on any failure. On Linux a lookup that found nothing is not kept: a Claude
    /// Code installed later (the daemon lives for weeks) is found by asking the shell again.
    public static func loginShellLookup() -> String? {
        #if os(Linux)
        return linuxCache.lookup(needClaude: true).claude
        #else
        return loginShell().claude
        #endif
    }

    static func monotonicSeconds() -> Double {
        var t = timespec()
        clock_gettime(CLOCK_MONOTONIC, &t)
        return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
    }

    /// Runs the login shell with the claude probe; empty on any failure or after 5 s.
    private static func runLoginShell() -> LoginShellInfo {
        probeLoginShell(shell: nil, environment: nil)
    }

    private static let claudeProbe = "command -v claude; printf '\\n\(marker)%s\\n' \"$PATH\""

    /// One login-shell call with the `claude` probe. `shell` and `environment` stand in for the password entry's shell and the
    /// daemon's environment (tests); on macOS they are ignored.
    public static func probeLoginShell(shell: String?, environment: [String: String]?) -> LoginShellInfo {
        #if os(Linux)
        let out = runLoginScript(claudeProbe, shell: shell, environment: environment)
        #else
        let out = runLoginScript(claudeProbe)
        #endif
        guard let out else { return LoginShellInfo(claude: nil, path: nil) }
        return parseLoginShellOutput(out)
    }

    #if os(Linux)
    static func probeLoginShellOutcome(shell: String?, environment: [String: String]?) -> LoginShellCache.Outcome {
        LoginShellCache.outcome(output: runLoginScript(claudeProbe, shell: shell, environment: environment))
    }
    #endif

    /// Runs `script` in a zsh login shell; nil on any failure or after 5 s.
    public static func runLoginScript(_ script: String) -> String? {
        #if os(Linux)
        return runLoginScript(script, shell: nil, environment: nil)
        #else
        return runZshLoginScript(script)
        #endif
    }

    #if os(Linux)
    /// The environment variable that carries the probe script to `/bin/sh` (see `runLoginScript(_:shell:environment:)`).
    static let probeVariable = "ALLOY_LOGIN_PROBE"
    /// How long the probe may run before the shell is sent SIGTERM, and how long it then has before SIGKILL.
    static let probeTimeLimit = 5.0, probeKillGrace = 1.0
    /// The most probe output kept (the tail); a login file that prints without end cannot grow the daemon.
    static let outputCap = 1 << 20

    /// Runs `script` the way the user's shell sets up the environment, but with `/bin/sh` as the interpreter: the shell is
    /// started `-l -i -c 'exec /bin/sh -c "$ALLOY_LOGIN_PROBE"'`, so its rc files set the PATH (the probe is POSIX; fish cannot
    /// run it, and an alias cannot hide the real path). The shell has no controlling terminal (its own session), stdin and
    /// stderr are /dev/null, and after 5 s it gets SIGTERM, then 1 s later SIGKILL, with everything it started (an interactive
    /// shell ignores SIGTERM). nil on any failure, a non-zero status or the time limit.
    public static func runLoginScript(_ script: String, shell: String?, environment: [String: String]?) -> String? {
        let shellPath = resolveLoginShell(entryShell: shell ?? PasswordEntry.current()?.shell)
        var env = environment ?? ProcessInfo.processInfo.environment
        // The probe unsets its own variable first, so nothing the probe runs inherits it.
        env[probeVariable] = "unset \(probeVariable)\n" + script
        let argv = loginShellArgv(platform: .linux, shell: shellPath) + ["exec /bin/sh -c \"$\(probeVariable)\""]
        let result = runInNewSession(argv, environment: env, timeLimit: probeTimeLimit, killGrace: probeKillGrace)
        guard let result, result.status == 0 else { return nil }
        return String(decoding: result.output, as: UTF8.self)
    }

    /// Spawns `argv` in a session of its own (no controlling terminal, so no SIGTTOU or SIGTTIN) with stdin and stderr on
    /// /dev/null, and collects stdout. At `timeLimit` the whole group gets SIGTERM, after `killGrace` more SIGKILL, and nil is
    /// returned. When the leader ends, whatever it left running in the group is killed too, and output a grandchild still holds
    /// the pipe open for is not waited for.
    static func runInNewSession(_ argv: [String], environment: [String: String], timeLimit: Double,
                                killGrace: Double) -> (status: Int32, output: Data)? {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawnattr_setflags(&attributes, Int16(LibC.spawnSetsid))
        // Nothing else open in this process (a Pipe's ends, say) may reach the user's shell or what its rc files start.
        for fd in SpawnDescriptors.toClose() { posix_spawn_file_actions_addclose(&actions, fd) }
        let cArgv = argv.map { strdup($0) } + [nil]
        let cEnv = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for p in cArgv { free(p) }; for p in cEnv { free(p) } }
        var pid: pid_t = 0
        // host-local: spawns the user's login shell on the machine this runs on (a Linux server: the daemon itself)
        let rc = withDefaultSignalMask { posix_spawn(&pid, argv[0], &actions, &attributes, cArgv, cEnv) }
        close(writeEnd)
        guard rc == 0 else { close(readEnd); return nil }
        defer { close(readEnd) }

        let monotonic = monotonicSeconds
        var raw: Int32 = 0, lost = false, reapedAlready = false
        func leaderEnded() -> Bool {
            if lost || reapedAlready { return true }
            while true {
                let w = waitpid(pid, &raw, WNOHANG)
                if w == pid { reapedAlready = true; return true }
                if w == 0 { return false }
                if errno != EINTR { lost = true; return true }   // someone else reaped it: no status to read
            }
        }
        func reap() {
            if lost || reapedAlready { return }
            while waitpid(pid, &raw, 0) == -1 {
                if errno != EINTR { lost = true; return }
            }
        }
        let deadline = monotonic() + timeLimit
        var output = Data(), exited = false, eof = false, timedOut = false
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            if !exited { exited = leaderEnded() }
            let left = deadline - monotonic()
            if left <= 0 { timedOut = !exited; break }
            var p = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            let ready = eof ? 0 : poll(&p, 1, Int32(min(left * 1000, 20)))
            if ready > 0 {
                let n = read(readEnd, &buffer, buffer.count)
                // The pipe is always drained (the shell must not block on it); only the last `outputCap` bytes are kept, because
                // the probe's own lines come last. Trimmed at twice the cap, so memory is bounded and appending stays linear.
                if n > 0 {
                    output.append(contentsOf: buffer[0..<n])
                    if output.count > 2 * outputCap { output = Data(output.suffix(outputCap)) }
                } else if n == 0 || errno != EINTR { eof = true }
            } else if exited { break }   // the leader ended and nothing more is waiting in the pipe
            else if eof { usleep(10_000) }
        }
        if timedOut {
            kill(-pid, SIGTERM)
            let graceEnd = monotonic() + killGrace
            while !exited, monotonic() < graceEnd { usleep(20_000); exited = leaderEnded() }
            kill(-pid, SIGKILL)
            reap()
            return nil
        }
        kill(-pid, SIGKILL)   // what the shell's rc files left running in its session
        reap()
        guard !lost, raw & 0x7f == 0 else { return nil }
        return ((raw >> 8) & 0xff, output.count > outputCap ? Data(output.suffix(outputCap)) : output)
    }
    #endif

    #if !os(Linux)
    private static func runZshLoginScript(_ script: String) -> String? {
        // host-local: login-shell PATH probe on this Mac (LocalProcesses.loginPATH, app-local plugins); a remote host answers through host.processes.loginPATH
        let p = Process()
        // host-local: runs a login shell on this Mac to find the claude CLI
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = Array(loginShellArgv(platform: .macOS).dropFirst()) + [script]
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try withDefaultSignalMask { try p.run() } } catch { return nil }
        // Drain stdout concurrently so a chatty shell cannot block on a full pipe.
        let box = DataBox()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            reader.leave()
        }
        if done.wait(timeout: .now() + 5) == .timedOut {
            p.terminate()
            _ = done.wait(timeout: .now() + 1)
            return nil
        }
        reader.wait()
        guard p.terminationStatus == 0 else { return nil }
        return String(decoding: box.data, as: UTF8.self)
    }
    #endif

    private final class DataBox: @unchecked Sendable { var data = Data() }
}

/// Finds any command by name (agents such as `codex-acp`), the way `ClaudeLocator` finds `claude`.
public enum CommandLocator {
    /// The login shell's answer first, then the usual install folders; nil when none is executable.
    public static func locate(name: String, loginShellLookup: () -> String?,
                              isExecutable: (String) -> Bool, home: String, platform: ClaudeLocator.Platform = .current) -> URL? {
        var candidates: [String] = []
        if let found = loginShellLookup(), !found.isEmpty { candidates.append(found) }
        candidates += ClaudeLocator.fallbackDirectories(platform: platform, home: home).map { "\($0)/\(name)" }
        // host-local: locates the claude CLI on this Mac
        for c in candidates where isExecutable(c) { return URL(fileURLWithPath: c) }
        return nil
    }

    private static let prefix = "ALLOY_CMD "

    /// Only plain command names are looked up, so the names can be put in a shell script safely.
    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) }
    }

    /// Parses `ALLOY_CMD <name> <path>` lines; banners and unmarked lines are ignored.
    public static func parse(_ out: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in out.split(whereSeparator: \.isNewline) where line.hasPrefix(prefix) {
            let rest = line.dropFirst(prefix.count)
            guard let space = rest.firstIndex(of: " ") else { continue }
            let path = rest[rest.index(after: space)...].trimmingCharacters(in: .whitespaces)
            if path.hasPrefix("/") { result[String(rest[..<space])] = path }
        }
        return result
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String?] = [:]

    static func resetCache() {
        lock.lock(); defer { lock.unlock() }
        cache = [:]
    }

    /// The login shell's path for each name, asked in one shell call for the names not yet cached. Names it cannot
    /// resolve are absent from the result.
    public static func loginShellLookup(names: [String],
                                        platform: ClaudeLocator.Platform = .current,
                                        run: (String) -> String? = { ClaudeLocator.runLoginScript($0) }) -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        let wanted = names.filter(isPlainName)
        let unknown = wanted.filter { cache[$0] == nil }
        // A miss is remembered on macOS. On Linux it is not: the daemon lives for weeks, and a tool installed later must be found.
        let rememberMisses = platform == .macOS
        if !unknown.isEmpty {
            let script = "for n in \(unknown.joined(separator: " ")); do printf 'ALLOY_CMD %s %s\\n' \"$n\" \"$(command -v \"$n\")\"; done"
            let found = run(script).map(parse) ?? [:]
            for n in unknown where rememberMisses || found[n] != nil { cache[n] = .some(found[n]) }
        }
        var out: [String: String] = [:]
        for n in wanted { if let v = cache[n] ?? nil { out[n] = v } }
        return out
    }
}
