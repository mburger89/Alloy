#if os(Linux)
import AlloyCore
import Foundation

/// The `systemd --user` service that keeps `alloy-host daemon` running on a Linux server: the counterpart of `LaunchAgent`.
///
/// The unit is version-independent; it runs `<home>/current/alloy-host`, so switching `current` needs no new unit. Environment
/// (all optional, for tests and packaging):
/// - `ALLOY_HOST_LAUNCHD=0` means "no supervisor" here too: the bridge then starts the daemon with setsid.
/// - `ALLOY_SYSTEMCTL` / `ALLOY_LOGINCTL` replace `/usr/bin/systemctl` / `/usr/bin/loginctl` (fakes that record their arguments).
/// - `XDG_CONFIG_HOME` replaces `~/.config` (the unit file is `<config>/systemd/user/alloy-host.service`).
enum SystemdUnit {
    static let unitName = "alloy-host.service"

    /// Exit code of a daemon that wants to be started again: `Restart=on-failure` restarts after any non-zero exit, so exit 75
    /// (upgrade) starts the new `current`, and a clean exit 0 (`stop`, losing the start-up lock) stays down.
    static let restartExitCode = LaunchAgent.restartExitCode

    // MARK: - The unit file

    /// A value systemd reads as one word: unquoted when it holds only characters that need no quoting, else in double quotes with
    /// C-style escapes (systemd.syntax). `%` is doubled (specifiers apply in every value); the caller doubles `$` in ExecStart.
    static func quoted(_ value: String, execStart: Bool = false) -> String {
        var text = value.replacingOccurrences(of: "%", with: "%%")
        if execStart { text = text.replacingOccurrences(of: "$", with: "$$") }
        let plain = !text.isEmpty && text.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", "/", "_", ".", "-", "+", "@", ":", ",", "=", "%": return true
            default: return false
            }
        }
        if plain { return text }
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F { out += String(format: "\\x%02x", scalar.value) } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    /// The unit's text. `home` is made absolute. `KillMode=process`: stopping or upgrading the daemon must not kill what the user
    /// started from an Alloy terminal (tmux, nohup); the daemon ends its own terminals and agents. `OOMPolicy=continue`: one
    /// child killed for memory (a compiler) must not stop the whole daemon.
    static func unitText(home: URL) -> String {
        let home = home.standardizedFileURL
        let program = home.appendingPathComponent("current/alloy-host").path
        // systemd refuses an executable whose name holds a quote, a backslash or a control character ("Executable name contains
        // special characters"), and does not expand `$$` in the executable (only in arguments), though any argument may hold
        // them. Such a home is run through env, which execs the same program in the same process; every other home is named
        // directly (a space is quoted, `%` is `%%`).
        let unsafe = program.unicodeScalars.contains { $0 == "\"" || $0 == "'" || $0 == "\\" || $0 == "$" || $0.value < 0x20 || $0.value == 0x7F }
        let command = unsafe ? "/usr/bin/env \(quoted(program, execStart: true))" : quoted(program, execStart: true)
        return """
        [Unit]
        Description=Alloy remote workspace server
        [Service]
        ExecStart=\(command) daemon
        Environment=\(quoted("ALLOY_HOST_HOME=" + home.path))
        Restart=on-failure
        RestartSec=1
        KillMode=process
        OOMPolicy=continue
        [Install]
        WantedBy=default.target

        """
    }

    /// `$XDG_CONFIG_HOME/systemd/user/alloy-host.service` (an absolute `XDG_CONFIG_HOME` only), else under `~/.config`.
    static func unitURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let config: String
        if let xdg = environment["XDG_CONFIG_HOME"], xdg.hasPrefix("/") {
            config = xdg
        } else {
            let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? PasswordEntry.current()?.home ?? "/"
            config = home + "/.config"
        }
        // host-local: the daemon's own user unit, on the server it runs on
        return URL(fileURLWithPath: config, isDirectory: true).appendingPathComponent("systemd/user/\(unitName)")
    }

    // MARK: - Running systemctl and loginctl

    /// Runs `executable` with stdin and stderr on /dev/null and stdout captured; the exit status and stdout, or nil when it cannot
    /// be run or does not end within `timeout` seconds (then it is killed and reaped). The caller holds no lock.
    private static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> (status: Int32, output: String)? {
        guard let result = runCapturingErrors(executable, arguments, timeout: timeout, captureStderr: false) else { return nil }
        return (result.status, result.output)
    }

    /// `run`, optionally with stderr captured too (otherwise it goes to /dev/null).
    private static func runCapturingErrors(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                                           captureStderr: Bool) -> (status: Int32, output: String, errors: String)? {
        let p = ManagedProcess()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        let out = Pipe(), err: Pipe? = captureStderr ? Pipe() : nil
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = err ?? FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try withDefaultSignalMask { try p.run() } } catch { return nil }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            if exited.wait(timeout: .now() + 1) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1)
            }
            try? out.fileHandleForReading.close()
            try? err?.fileHandleForReading.close()
            return nil
        }
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        try? out.fileHandleForReading.close()
        let errors = (try? err?.fileHandleForReading.readToEnd()) ?? Data()
        try? err?.fileHandleForReading.close()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self), String(decoding: errors, as: UTF8.self))
    }

    private static func executable(_ override: String?, _ candidates: [String]) -> String? {
        if let override, !override.isEmpty { return FileManager.default.isExecutableFile(atPath: override) ? override : nil }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func systemctlPath(_ environment: [String: String]) -> String? {
        executable(environment["ALLOY_SYSTEMCTL"], ["/usr/bin/systemctl", "/bin/systemctl"])
    }

    /// `systemctl --user <arguments>`; nil when systemctl is missing, cannot be run or does not finish in `timeout` s.
    private static func systemctl(_ arguments: [String], environment: [String: String], timeout: TimeInterval = 4) -> (status: Int32, output: String)? {
        guard let path = systemctlPath(environment) else { return nil }
        return run(path, ["--user"] + arguments, timeout: timeout)
    }

    // MARK: - Is a user manager usable

    /// A user manager is usable when `XDG_RUNTIME_DIR` is set, systemctl exists, `<home>/current/alloy-host` is an executable and
    /// `systemctl --user is-system-running` prints `running`, `degraded` or `starting` (one slow user service keeps a manager in
    /// `starting` for a minute or more). Decided on the printed word, not the exit status.
    static func isUsable(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let runtime = environment["XDG_RUNTIME_DIR"], !runtime.isEmpty else { return false }
        let program = home.standardizedFileURL.appendingPathComponent("current/alloy-host").path
        guard FileManager.default.isExecutableFile(atPath: program) else { return false }
        guard let answer = systemctl(["is-system-running"], environment: environment, timeout: 2) else { return false }
        return ["running", "degraded", "starting"].contains(answer.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Start

    /// Starts the daemon through the user's systemd, once. Returns false (the caller falls back to setsid) when supervision is
    /// disabled, no user manager is usable, or the start failed and the unit is gone. Writes the unit only when its bytes
    /// differ, reloads, then `enable --now`. A failed or timed-out `enable --now` whose unit is active or activating is waited
    /// on (true): a setsid daemon beside it would win the lock and leave systemd's copy restarting. Otherwise the unit is
    /// disabled and removed first, so there are never two daemons.
    static func start(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard LaunchAgent.isEnabled(environment: environment), isUsable(home: home, environment: environment) else { return false }
        let file = unitURL(environment: environment)
        let text = Data(unitText(home: home).utf8)
        if FileManager.default.contents(atPath: file.path) != text {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: file, options: .atomic)
            } catch {
                AlloyLog.logger(.host).error("cannot write the systemd unit: \(String(describing: error), privacy: .private)")
                return false
            }
        }
        if systemctl(["daemon-reload"], environment: environment)?.status == 0,
           systemctl(["enable", "--now", unitName], environment: environment)?.status == 0 {
            return true
        }
        return settleFailedStart(file: file, environment: environment)
    }

    /// After a failed start: wait on the unit if it is active or activating (true); else take it down and report false.
    private static func settleFailedStart(file: URL, environment: [String: String]) -> Bool {
        if let state = systemctl(["is-active", unitName], environment: environment, timeout: 2)?.output
            .trimmingCharacters(in: .whitespacesAndNewlines), state == "active" || state == "activating" || state == "reloading" {
            return true
        }
        disableAndRemove(environment: environment)
        return false
    }

    // MARK: - Stop

    /// `alloy-host stop`: disables the unit and stops it without waiting (the daemon may need seconds to end its agents),
    /// removes the file and reloads, so the stop holds across logins. Every call is bounded to 2 s. Nothing happens when
    /// supervision is off or there is no unit file.
    static func disableAndRemove(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let file = unitURL(environment: environment)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        _ = systemctl(["disable", "--now", "--no-block", unitName], environment: environment, timeout: 2)
        unlink(file.path)
        _ = systemctl(["daemon-reload"], environment: environment, timeout: 2)
    }

    /// `Daemon.stopProcess` inside the unit (the app's Stop Server): disables without `--now` (stopping would signal this
    /// process), removes the file; the caller then exits 0, which `Restart=on-failure` leaves down. systemctl is bounded to 2 s.
    static func retireFromInside(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let file = unitURL(environment: environment)
        _ = systemctl(["disable", unitName], environment: environment, timeout: 2)
        unlink(file.path)
    }

    // MARK: - Am I the service

    /// True when a line of a `/proc/<pid>/cgroup` listing has a path ending in `/alloy-host.service` (cgroup v2: `0::/path`;
    /// v1: `<n>:<controllers>:/path`). Not `INVOCATION_ID` (children inherit it) and not `SYSTEMD_EXEC_PID` (systemd 248+).
    static func isService(cgroup: String) -> Bool {
        for line in cgroup.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 3, parts[2].hasSuffix("/\(unitName)") { return true }
        }
        return false
    }

    static func isRunningUnderSystemd() -> Bool {
        // host-local: this process's own cgroup
        guard let text = try? String(contentsOfFile: "/proc/self/cgroup", encoding: .utf8) else { return false }
        return isService(cgroup: text)
    }

    // MARK: - Linger

    /// Whether the user's systemd outlives their last login: `loginctl show-user <name> -p Linger --value` prints `yes`. The name
    /// is the password entry's, not `$USER`. A failure, a missing loginctl or no answer within 1 s is false. Spawns one process;
    /// call it off any lock.
    static func linger(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let name = PasswordEntry.current()?.name, !name.isEmpty,
              let path = executable(environment["ALLOY_LOGINCTL"], ["/usr/bin/loginctl", "/bin/loginctl"]),
              let answer = run(path, ["show-user", name, "-p", "Linger", "--value"], timeout: 1), answer.status == 0
        else { return false }
        return answer.output.trimmingCharacters(in: .whitespacesAndNewlines) == "yes"
    }

    /// What `enableLinger` could not do, in words the client shows: loginctl's own stderr, trimmed.
    struct LingerFailure: Error, Equatable { var message: String }

    /// `loginctl --no-ask-password enable-linger` for the daemon's own user (no user argument), with 5 s to finish. Succeeds only
    /// when `linger` then reads back true; otherwise throws loginctl's trimmed stderr (polkit saying no, say). Only the user's
    /// own choice in the app reaches this; nothing in the daemon calls it. Spawns processes: call it off any lock.
    static func enableLinger(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        guard let path = executable(environment["ALLOY_LOGINCTL"], ["/usr/bin/loginctl", "/bin/loginctl"]) else {
            throw LingerFailure(message: "loginctl was not found on this server")
        }
        let result = runCapturingErrors(path, ["--no-ask-password", "enable-linger"], timeout: 5, captureStderr: true)
        let said = result?.errors.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if result?.status == 0, linger(environment: environment) { return }
        if !said.isEmpty { throw LingerFailure(message: said) }
        throw LingerFailure(message: result == nil ? "loginctl did not finish in 5 seconds" : "loginctl did not turn linger on")
    }

    /// `enableLinger` without blocking a cooperative thread.
    static func enableLingerAsync(environment: [String: String] = ProcessInfo.processInfo.environment) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global().async { continuation.resume(with: Result { try enableLinger(environment: environment) }) }
        }
    }

    /// `linger` without blocking a cooperative thread.
    static func lingerAsync(environment: [String: String] = ProcessInfo.processInfo.environment) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: linger(environment: environment)) }
        }
    }
}
#endif
