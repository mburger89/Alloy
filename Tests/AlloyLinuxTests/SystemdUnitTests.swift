#if os(Linux)
import AlloyCore
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing
@testable import AlloyHost
@testable import AlloyRemote

/// Stand-ins for `systemctl` and `loginctl`: scripts that record their arguments to `calls.log` beside them. Nothing here
/// touches the real user manager: the unit goes to a temp `XDG_CONFIG_HOME`.
private final class FakeSystemd: @unchecked Sendable {
    let dir = TempDir("alloy-fakesd")
    let config = TempDir("alloy-fakesd-config")
    var systemctl: URL { dir.file("systemctl") }
    var loginctl: URL { dir.file("loginctl") }
    var unit: URL { config.file("systemd/user/alloy-host.service") }

    /// `state` is what `is-system-running` prints (exit 0 only for "running"); `active` is what `is-active` prints.
    init(state: String = "running") throws {
        try state.write(to: dir.file("state"), atomically: true, encoding: .utf8)
        let ctl = """
        #!/bin/sh
        D="$(dirname "$0")"
        echo "$*" >> "$D/calls.log"
        [ -e "$D/slow" ] && exec sleep 30
        case "$2" in
          is-system-running) cat "$D/state"; [ "$(cat "$D/state")" = running ] ;;
          is-active) if [ -e "$D/active" ]; then cat "$D/active"; else echo inactive; fi; [ "$(cat "$D/active" 2>/dev/null)" = active ] ;;
          enable) [ -e "$D/failenable" ] && exit 1; exit 0 ;;
          *) exit 0 ;;
        esac

        """
        try ctl.write(to: systemctl, atomically: true, encoding: .utf8)
        // `loginctl`: prints the next word of `linger` (one per line, the last one repeats).
        let login = """
        #!/bin/sh
        D="$(dirname "$0")"
        echo "$*" >> "$D/login.log"
        [ -e "$D/failuser" ] && exit 1
        if [ "$1" = --no-ask-password ] && [ -e "$D/denied" ]; then cat "$D/denied" >&2; exit 1; fi
        [ -e "$D/slowlogin" ] && exec sleep 30
        N=$(cat "$D/n" 2>/dev/null || echo 0)
        N=$((N + 1))
        echo "$N" > "$D/n"
        W=$(sed -n "${N}p" "$D/linger")
        [ -z "$W" ] && W=$(tail -n 1 "$D/linger")
        echo "$W"

        """
        try login.write(to: loginctl, atomically: true, encoding: .utf8)
        for url in [systemctl, loginctl] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
        try "yes\n".write(to: dir.file("linger"), atomically: true, encoding: .utf8)
    }

    func set(_ flag: String, _ text: String = "") { try? text.write(to: dir.file(flag), atomically: true, encoding: .utf8) }
    var calls: [String] { lines("calls.log") }
    var loginCalls: [String] { lines("login.log") }
    private func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: dir.file(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// The environment a bridge or daemon sees: the fakes, a temp config folder, and a runtime directory.
    var environment: [String: String] {
        ["ALLOY_SYSTEMCTL": systemctl.path, "ALLOY_LOGINCTL": loginctl.path, "XDG_CONFIG_HOME": config.url.path,
         "XDG_RUNTIME_DIR": "/run/user/alloy-test"]
    }
}

/// `<home>/current` -> a version directory holding an executable `alloy-host` (a symlink to the binary under test).
private func installCurrent(in home: URL, executable: URL? = HostOnLinuxTests.hostBinary()) throws {
    let dir = home.appendingPathComponent("v1")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let exe = dir.appendingPathComponent("alloy-host")
    if let executable {
        try FileManager.default.createSymbolicLink(atPath: exe.path, withDestinationPath: executable.path)
    } else {
        try "#!/bin/sh\nexit 0\n".write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: exe.path)
    }
    try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent("current").path, withDestinationPath: "v1")
}

private func running(_ binary: URL, _ arguments: [String], environment: [String: String], seconds: Int = 15) -> Int32 {
    let p = Process()
    p.executableURL = binary
    p.arguments = arguments
    p.environment = environment
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }
    do { try withDefaultSignalMask { try p.run() } } catch { return -2 }
    if exited.wait(timeout: .now() + .seconds(seconds)) == .timedOut { kill(p.processIdentifier, SIGKILL); return -1 }
    return p.terminationStatus
}

/// A daemon (or bridge) test environment with its own home, config folder and fakes. `cleanUp` stops the daemon by its pid file.
private final class Rig: @unchecked Sendable {
    let home = TempDir("lin-sd-home")
    let fake: FakeSystemd
    var env: [String: String]

    init(state: String = "running", removeRuntimeDir: Bool = false) throws {
        fake = try FakeSystemd(state: state)
        var e = ProcessInfo.processInfo.environment
        e.removeValue(forKey: "ALLOY_HOST_APP_VERSION")
        e.removeValue(forKey: "ALLOY_HOST_LAUNCHD")
        e["ALLOY_HOST_HOME"] = home.url.path
        for (k, v) in fake.environment { e[k] = v }
        if removeRuntimeDir { e.removeValue(forKey: "XDG_RUNTIME_DIR") }
        env = e
        try installCurrent(in: home.url)
    }

    var daemonPID: pid_t? {
        (try? String(contentsOf: HostPaths.pidFile(home: home.url), encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    func cleanUp() {
        let pid = daemonPID
        _ = running(HostOnLinuxTests.hostBinary(), ["stop"], environment: env.merging(["ALLOY_HOST_LAUNCHD": "0"]) { _, new in new })
        if let pid {
            for _ in 0..<60 where kill(pid, 0) == 0 { usleep(50_000) }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
    }

    /// Handshake, then `host.hello` on a fresh connection to the daemon.
    func hello() async throws -> HostRPC.HelloResult {
        try await call(.hello, HostRPC.HelloParams(clientID: UUID(), clientName: "linux-test"))
    }

    /// Handshake, then one request on a fresh connection to the daemon (after a hello, for the methods that want one).
    func call<P: Encodable & Sendable, R: Decodable & Sendable>(_ method: HostRPC.Method, _ params: P, hello first: Bool = false) async throws -> R {
        let socket = try HostPaths.socket(home: home.url)
        var fd: Int32?
        for _ in 0..<200 {
            if let connected = try UnixSocket.connect(socket) { fd = connected; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let socketFD = try #require(fd)
        // Closed only after the reader thread has ended (see StreamedSocket).
        let client = StreamedSocket(fd: socketFD)
        defer { client.close() }
        let handshake = Handshake(appVersion: HostPaths.version, role: .client)
        try fdWriteAll(socketFD, handshake.line())
        let reply = try #require(client.reader.readLine().flatMap(HandshakeReply.decode))
        let daemon = try #require(reply.handshake)
        let mux = Mux(send: { try fdWriteAll(socketFD, $0) }, incoming: client.stream(), role: .client,
                      localWindow: handshake.window, peerWindow: daemon.window)
        let rpc = JSONRPCConnection(channel: await mux.open(Handshake.controlChannel), requestTimeout: .seconds(30))
        await rpc.start()
        if first { let _: HostRPC.HelloResult = try await HostRPC.call(.hello, HostRPC.HelloParams(clientID: UUID(), clientName: "linux-test"), on: rpc) }
        return try await HostRPC.call(method, params, on: rpc)
    }
}

@Suite(.serialized) struct SystemdUnitTests {
    static let plainHome = URL(fileURLWithPath: "/home/me/.alloy/host")

    // MARK: - The unit text

    @Test func writesUnitAndEnablesIt() throws {
        let fake = try FakeSystemd()
        let home = TempDir("lin-sd-plain")
        try installCurrent(in: home.url, executable: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.url.appendingPathComponent("v1/alloy-host").path)
        #expect(SystemdUnit.start(home: home.url, environment: fake.environment))
        let text = try String(contentsOf: fake.unit, encoding: .utf8)
        let path = home.url.standardizedFileURL.path
        let expected = """
        [Unit]
        Description=Alloy remote workspace server
        [Service]
        ExecStart=\(path)/current/alloy-host daemon
        Environment=ALLOY_HOST_HOME=\(path)
        Restart=on-failure
        RestartSec=1
        KillMode=process
        OOMPolicy=continue
        [Install]
        WantedBy=default.target

        """
        #expect(text == expected, "\(text)")
        #expect(fake.calls == ["--user is-system-running", "--user daemon-reload", "--user enable --now alloy-host.service"], "\(fake.calls)")
    }

    @Test func plainPathIsWrittenUnquoted() {
        let text = SystemdUnit.unitText(home: Self.plainHome)
        #expect(text.contains("\nExecStart=/home/me/.alloy/host/current/alloy-host daemon\n"))
        #expect(text.contains("\nEnvironment=ALLOY_HOST_HOME=/home/me/.alloy/host\n"))
    }

    /// systemd.syntax: a word with a space is double-quoted; `%` is `%%` everywhere.
    @Test func spaceAndPercentAreQuotedAndEscaped() {
        let text = SystemdUnit.unitText(home: URL(fileURLWithPath: "/home/me/a b%c", isDirectory: true))
        #expect(text.contains("\nExecStart=\"/home/me/a b%%c/current/alloy-host\" daemon\n"), "\(text)")
        #expect(text.contains("\nEnvironment=\"ALLOY_HOST_HOME=/home/me/a b%%c\"\n"), "\(text)")
    }

    /// systemd does not expand `$$` in the executable (only in arguments), so a `$` in the home goes through env as well: `$$` in
    /// ExecStart arguments only, a plain `$` in Environment (values are not expanded).
    @Test func dollarInThePathRunsThroughEnv() {
        let text = SystemdUnit.unitText(home: URL(fileURLWithPath: "/home/me/a$b", isDirectory: true))
        #expect(text.contains("\nExecStart=/usr/bin/env \"/home/me/a$$b/current/alloy-host\" daemon\n"), "\(text)")
        #expect(text.contains("\nEnvironment=\"ALLOY_HOST_HOME=/home/me/a$b\"\n"), "\(text)")
    }

    /// systemd refuses an executable name with a quote or backslash, so such a home goes through env (an argument may hold them).
    @Test func quoteAndBackslashInThePathRunThroughEnv() {
        let home = URL(fileURLWithPath: "/home/me/a b\"c\\d%e$f", isDirectory: true)
        let text = SystemdUnit.unitText(home: home)
        #expect(text.contains("\nExecStart=/usr/bin/env \"/home/me/a b\\\"c\\\\d%%e$$f/current/alloy-host\" daemon\n"), "\(text)")
        #expect(text.contains("\nEnvironment=\"ALLOY_HOST_HOME=/home/me/a b\\\"c\\\\d%%e$f\"\n"), "\(text)")
        #expect(SystemdUnit.unitText(home: URL(fileURLWithPath: "/home/me/it's", isDirectory: true)).contains("\nExecStart=/usr/bin/env \"/home/me/it's/current/alloy-host\" daemon\n"))
    }

    @Test func newlineAndTabInAPathAreEscaped() {
        let text = SystemdUnit.unitText(home: URL(fileURLWithPath: "/home/me/x\ny\tz", isDirectory: true))
        #expect(text.contains("\nExecStart=/usr/bin/env \"/home/me/x\\ny\\tz/current/alloy-host\" daemon\n"), "\(text)")
        #expect(text.components(separatedBy: "\n").count == SystemdUnit.unitText(home: Self.plainHome).components(separatedBy: "\n").count)
    }

    @Test func unitFileFollowsXDGConfigHome() {
        #expect(SystemdUnit.unitURL(environment: ["XDG_CONFIG_HOME": "/xdg", "HOME": "/home/me"]).path == "/xdg/systemd/user/alloy-host.service")
        #expect(SystemdUnit.unitURL(environment: ["HOME": "/home/me"]).path == "/home/me/.config/systemd/user/alloy-host.service")
        // A relative or empty XDG_CONFIG_HOME is invalid (the XDG specification): the default applies.
        #expect(SystemdUnit.unitURL(environment: ["XDG_CONFIG_HOME": "rel", "HOME": "/home/me"]).path == "/home/me/.config/systemd/user/alloy-host.service")
        #expect(SystemdUnit.unitURL(environment: ["XDG_CONFIG_HOME": "", "HOME": "/home/me"]).path == "/home/me/.config/systemd/user/alloy-host.service")
    }

    @Test func unchangedUnitIsNotRewritten() async throws {
        let fake = try FakeSystemd()
        let home = TempDir("lin-sd-same")
        try installCurrent(in: home.url, executable: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.url.appendingPathComponent("v1/alloy-host").path)
        #expect(SystemdUnit.start(home: home.url, environment: fake.environment))
        func mtime() throws -> Date { try #require(FileManager.default.attributesOfItem(atPath: fake.unit.path)[.modificationDate] as? Date) }
        let first = try mtime()
        try await Task.sleep(for: .milliseconds(1100))
        #expect(SystemdUnit.start(home: home.url, environment: fake.environment))
        #expect(try mtime() == first)
        // Different content (another home) is rewritten.
        let other = TempDir("lin-sd-other")
        try installCurrent(in: other.url, executable: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: other.url.appendingPathComponent("v1/alloy-host").path)
        #expect(SystemdUnit.start(home: other.url, environment: fake.environment))
        #expect(try mtime() > first)
    }

    // MARK: - Is the user manager usable

    @Test(arguments: [("running", true), ("degraded", true), ("starting", true), ("stopping", false), ("offline", false),
                      ("maintenance", false), ("initializing", false), ("", false)])
    func usableDecidesOnThePrintedWord(word: String, usable: Bool) throws {
        let fake = try FakeSystemd(state: word)
        // The fake exits 0 only for "running": "degraded" and "starting" exit non-zero and still count.
        let home = TempDir("lin-sd-usable")
        try installCurrent(in: home.url, executable: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.url.appendingPathComponent("v1/alloy-host").path)
        #expect(SystemdUnit.isUsable(home: home.url, environment: fake.environment) == usable, "\(word)")
    }

    @Test func notUsableWithoutRuntimeDirectorySystemctlOrExecutable() throws {
        let fake = try FakeSystemd()
        let home = TempDir("lin-sd-notusable")
        try installCurrent(in: home.url, executable: nil)  // current/alloy-host exists but is not executable
        #expect(!SystemdUnit.isUsable(home: home.url, environment: fake.environment))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.url.appendingPathComponent("v1/alloy-host").path)
        #expect(SystemdUnit.isUsable(home: home.url, environment: fake.environment))
        var noRuntime = fake.environment
        noRuntime.removeValue(forKey: "XDG_RUNTIME_DIR")
        #expect(!SystemdUnit.isUsable(home: home.url, environment: noRuntime))
        var noSystemctl = fake.environment
        noSystemctl["ALLOY_SYSTEMCTL"] = "/alloy-remote-test/none/systemctl"
        #expect(!SystemdUnit.isUsable(home: home.url, environment: noSystemctl))
        var off = fake.environment
        off["ALLOY_HOST_LAUNCHD"] = "0"
        #expect(!SystemdUnit.start(home: home.url, environment: off))
        #expect(!FileManager.default.fileExists(atPath: fake.unit.path))
    }

    // MARK: - A start that fails

    @Test func failedStartOfAnActiveUnitIsWaitedFor() throws {
        let fake = try FakeSystemd()
        fake.set("failenable")
        fake.set("active", "activating\n")
        let home = TempDir("lin-sd-act")
        try installCurrent(in: home.url, executable: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.url.appendingPathComponent("v1/alloy-host").path)
        #expect(SystemdUnit.start(home: home.url, environment: fake.environment))
        #expect(FileManager.default.fileExists(atPath: fake.unit.path))
        #expect(!fake.calls.contains { $0.contains("disable") }, "\(fake.calls)")
    }

    @Test func failedStartOfAnInactiveUnitIsUndoneBeforeTheFallback() throws {
        let fake = try FakeSystemd()
        fake.set("failenable")
        let home = TempDir("lin-sd-fail")
        try installCurrent(in: home.url, executable: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.url.appendingPathComponent("v1/alloy-host").path)
        #expect(!SystemdUnit.start(home: home.url, environment: fake.environment))
        #expect(!FileManager.default.fileExists(atPath: fake.unit.path))
        #expect(fake.calls == ["--user is-system-running", "--user daemon-reload", "--user enable --now alloy-host.service",
                               "--user is-active alloy-host.service", "--user disable --now --no-block alloy-host.service",
                               "--user daemon-reload"], "\(fake.calls)")
    }

    // MARK: - Am I the service

    @Test func cgroupParserFindsTheService() {
        let v2 = "0::/user.slice/user-1000.slice/user@1000.service/app.slice/alloy-host.service\n"
        let v1 = "12:pids:/user.slice/user-1000.slice\n1:name=systemd:/user.slice/user-1000.slice/user@1000.service/app.slice/alloy-host.service\n0::/user.slice/user-1000.slice/user@1000.service/app.slice/alloy-host.service\n"
        let ssh = "0::/user.slice/user-1000.slice/session-3.scope\n"
        let v1ssh = "1:name=systemd:/user.slice/user-1000.slice/session-3.scope\n"
        #expect(SystemdUnit.isService(cgroup: v2))
        #expect(SystemdUnit.isService(cgroup: v1))
        #expect(!SystemdUnit.isService(cgroup: ssh))
        #expect(!SystemdUnit.isService(cgroup: v1ssh))
        #expect(!SystemdUnit.isService(cgroup: ""))
        #expect(!SystemdUnit.isService(cgroup: "0::/\n"))
        #expect(!SystemdUnit.isService(cgroup: "0::/user.slice/other-alloy-host.service\n"))
        #expect(!SystemdUnit.isService(cgroup: "0::/user.slice/alloy-host.service/child.scope\n"))
        #expect(SystemdUnit.isService(cgroup: "0::/user.slice/alloy-host.service"))  // no trailing newline
    }

    // MARK: - Linger

    @Test func lingerAsksLoginctlForThePasswordEntryName() throws {
        let fake = try FakeSystemd()
        let name = try #require(PasswordEntry.current()?.name)
        fake.set("linger", "yes\nno\n")
        #expect(SystemdUnit.linger(environment: fake.environment))
        #expect(!SystemdUnit.linger(environment: fake.environment))
        #expect(fake.loginCalls == ["show-user \(name) -p Linger --value", "show-user \(name) -p Linger --value"], "\(fake.loginCalls)")
    }

    @Test func lingerFailureCountsAsFalse() throws {
        let fake = try FakeSystemd()
        fake.set("failuser")
        #expect(!SystemdUnit.linger(environment: fake.environment))
        var missing = fake.environment
        missing["ALLOY_LOGINCTL"] = "/alloy-remote-test/none/loginctl"
        #expect(!SystemdUnit.linger(environment: missing))
    }

    @Test func lingerIsBoundedToAboutASecond() throws {
        let fake = try FakeSystemd()
        fake.set("slowlogin")
        let started = ContinuousClock.now
        #expect(!SystemdUnit.linger(environment: fake.environment))
        #expect(started.duration(to: .now) < .seconds(3))
    }

    // MARK: - Enabling linger

    @Test func enableLingerRunsLoginctlForTheDaemonsOwnUserAndReadsItBack() throws {
        let fake = try FakeSystemd()
        let name = try #require(PasswordEntry.current()?.name)
        fake.set("linger", "no\nyes\n")  // enable-linger's own call takes the first word; the read-back sees the second
        try SystemdUnit.enableLinger(environment: fake.environment)
        #expect(fake.loginCalls == ["--no-ask-password enable-linger", "show-user \(name) -p Linger --value"], "\(fake.loginCalls)")
    }

    @Test func enableLingerRefusedReturnsTheTrimmedStderr() throws {
        let fake = try FakeSystemd()
        fake.set("denied", "Failed to enable linger: Access denied\n\n")
        #expect(throws: SystemdUnit.LingerFailure(message: "Failed to enable linger: Access denied")) {
            try SystemdUnit.enableLinger(environment: fake.environment)
        }
        #expect(fake.loginCalls == ["--no-ask-password enable-linger"], "a refusal is not read back: \(fake.loginCalls)")
    }

    @Test func enableLingerThatDoesNotStickIsAFailure() throws {
        let fake = try FakeSystemd()
        fake.set("linger", "no\n")  // exits 0 but the read-back says no
        #expect(throws: SystemdUnit.LingerFailure(message: "loginctl did not turn linger on")) {
            try SystemdUnit.enableLinger(environment: fake.environment)
        }
        var missing = fake.environment
        missing["ALLOY_LOGINCTL"] = "/alloy-remote-test/none/loginctl"
        #expect(throws: SystemdUnit.LingerFailure(message: "loginctl was not found on this server")) {
            try SystemdUnit.enableLinger(environment: missing)
        }
    }

    @Test func enableLingerIsBoundedToFiveSeconds() throws {
        let fake = try FakeSystemd()
        fake.set("slowlogin")
        let started = ContinuousClock.now
        #expect(throws: SystemdUnit.LingerFailure(message: "loginctl did not finish in 5 seconds")) {
            try SystemdUnit.enableLinger(environment: fake.environment)
        }
        let took = started.duration(to: .now)
        #expect(took >= .seconds(5) && took < .seconds(8), "\(took)")
    }

    // MARK: - Through the real bridge and daemon

    @Test func noUserManagerFallsBackToSetsid() async throws {
        let rig = try Rig(state: "offline", removeRuntimeDir: true)
        defer { rig.cleanUp() }
        #expect(running(HostOnLinuxTests.hostBinary(), ["bridge"], environment: rig.env) != -1)
        let pid = try #require(rig.daemonPID, "the fallback did not start a daemon")
        #expect(kill(pid, 0) == 0)
        #expect(!FileManager.default.fileExists(atPath: rig.fake.unit.path))
        #expect(!rig.fake.calls.contains { $0.contains("enable") }, "\(rig.fake.calls)")
        let hello = try await rig.hello()
        #expect(hello.supervisor == "none")
    }

    @Test func lingerReported() async throws {
        let rig = try Rig(state: "offline", removeRuntimeDir: true)
        defer { rig.cleanUp() }
        rig.fake.set("linger", "yes\nno\n")
        #expect(running(HostOnLinuxTests.hostBinary(), ["bridge"], environment: rig.env) != -1)
        let first = try await rig.hello()
        let second = try await rig.hello()
        #expect(first.linger == true)
        #expect(second.linger == false)
        #expect(first.supervisor == "none")
    }

    @Test func hostEnableLingerThroughTheDaemon() async throws {
        let rig = try Rig(state: "offline", removeRuntimeDir: true)
        defer { rig.cleanUp() }
        rig.fake.set("linger", "no\nyes\n")
        #expect(running(HostOnLinuxTests.hostBinary(), ["bridge"], environment: rig.env) != -1)
        // Without a hello first the request is refused, and loginctl is not run.
        do {
            let _: HostRPC.Empty = try await rig.call(.hostEnableLinger, HostRPC.Empty())
            Issue.record("a connection that has not said hello must be refused")
        } catch {}
        #expect(rig.fake.loginCalls.isEmpty, "\(rig.fake.loginCalls)")
        let _: HostRPC.Empty = try await rig.call(.hostEnableLinger, HostRPC.Empty(), hello: true)
        // (The hello before it asked loginctl for the linger state too.)
        #expect(rig.fake.loginCalls.filter { $0 == "--no-ask-password enable-linger" }.count == 1, "\(rig.fake.loginCalls)")
        // Refused: the error carries loginctl's words.
        rig.fake.set("denied", "Access denied\n")
        do {
            let _: HostRPC.Empty = try await rig.call(.hostEnableLinger, HostRPC.Empty(), hello: true)
            Issue.record("a refusal must fail")
        } catch let error as HostRPCRemoteError {
            #expect(error.message == "Access denied")
        }
    }

    @Test func fallbackLogsToFile() async throws {
        let rig = try Rig(state: "offline", removeRuntimeDir: true)
        defer { rig.cleanUp() }
        let log = rig.home.url.appendingPathComponent("daemon.log")
        // A log below the limit is appended to; one over it is truncated first.
        try Data("earlier line\n".utf8).write(to: log)
        #expect(running(HostOnLinuxTests.hostBinary(), ["bridge"], environment: rig.env) != -1)
        _ = try #require(rig.daemonPID)
        func text() -> String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }
        for _ in 0..<100 where !text().contains("daemon started") { try await Task.sleep(for: .milliseconds(50)) }
        #expect(text().hasPrefix("earlier line\n"), "\(text())")
        #expect(text().contains("alloy[host] notice: daemon started"), "\(text())")
        let mode = try #require(FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int)
        #expect(mode & 0o777 == 0o600)
    }

    @Test func fallbackTruncatesALogOverOneMegabyte() async throws {
        let rig = try Rig(state: "offline", removeRuntimeDir: true)
        defer { rig.cleanUp() }
        let log = rig.home.url.appendingPathComponent("daemon.log")
        try Data(repeating: 0x78, count: 1_048_577).write(to: log)
        #expect(running(HostOnLinuxTests.hostBinary(), ["bridge"], environment: rig.env) != -1)
        _ = try #require(rig.daemonPID)
        func size() -> Int { (try? FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int) ?? -1 }
        for _ in 0..<100 where size() == 1_048_577 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(size() < 4096, "\(size())")
        #expect((try? String(contentsOf: log, encoding: .utf8))?.contains("daemon started") == true)
    }

    @Test func fallbackLogHasNoNeedlessGrowthBelowTheLimit() throws {
        // Exactly 1 MB is not over the limit.
        let dir = TempDir("lin-sd-trunc")
        let log = dir.file("daemon.log")
        try Data(repeating: 0x78, count: 1_048_576).write(to: log)
        Bridge.truncateLogIfOver(log.path, limit: 1_048_576)
        #expect((try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int) == 1_048_576)
        try Data(repeating: 0x78, count: 1_048_577).write(to: log)
        Bridge.truncateLogIfOver(log.path, limit: 1_048_576)
        #expect((try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int) == 0)
    }

    @Test func stopDisablesAndRemovesUnit() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        // The fake enables nothing, so the bridge gives up; what counts is the unit it wrote and the calls it made.
        #expect(running(HostOnLinuxTests.hostBinary(), ["bridge"], environment: rig.env, seconds: 20) == 1)
        #expect(FileManager.default.fileExists(atPath: rig.fake.unit.path))
        try Data().write(to: rig.fake.dir.file("calls.log"))
        #expect(running(HostOnLinuxTests.hostBinary(), ["stop"], environment: rig.env) == 0)
        #expect(!FileManager.default.fileExists(atPath: rig.fake.unit.path))
        #expect(rig.fake.calls == ["--user disable --now --no-block alloy-host.service", "--user daemon-reload"], "\(rig.fake.calls)")
    }

    @Test func stopWithLaunchdOffTouchesNoManager() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.env["ALLOY_HOST_LAUNCHD"] = "0"
        #expect(running(HostOnLinuxTests.hostBinary(), ["stop"], environment: rig.env) == 0)
        #expect(rig.fake.calls.isEmpty, "\(rig.fake.calls)")
    }

    @Test func retiringFromInsideDisablesWithoutNowAndRemovesTheFile() throws {
        let fake = try FakeSystemd()
        try FileManager.default.createDirectory(at: fake.unit.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: fake.unit)
        SystemdUnit.retireFromInside(environment: fake.environment)
        #expect(fake.calls == ["--user disable alloy-host.service"], "\(fake.calls)")
        #expect(!FileManager.default.fileExists(atPath: fake.unit.path))
    }

    @Test func retiringFromInsideIsBoundedTo2Seconds() throws {
        let fake = try FakeSystemd()
        fake.set("slow")
        try FileManager.default.createDirectory(at: fake.unit.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: fake.unit)
        let started = ContinuousClock.now
        SystemdUnit.retireFromInside(environment: fake.environment)
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(!FileManager.default.fileExists(atPath: fake.unit.path))
    }
}
#endif
