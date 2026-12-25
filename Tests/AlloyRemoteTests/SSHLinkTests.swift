import AlloyCore
import AlloyRPC
@testable import AlloyRemote
import Foundation
import Testing

@Suite(.serialized) struct SSHLinkTests {
    @Test
    func openPerformsHandshakeAndHello() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let link = try await fixture.open()
        #expect(link.hello.version == fixture.remoteVersion)
        #expect(link.hello.release == HostBuild.release)
        #expect(link.hello.os == expectedHostOS)
        #expect(link.hello.arch == expectedHostArch)
        await link.close()
    }

    @Test
    func newerAppAttachesToOlderCompatibleDaemonAndUpgradesWhenIdle() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        _ = try await fixture.ensureInstalled()
        // An older release's daemon is already running: the overrides only change what it reports as version and release.
        fixture.host.extraEnv["ALLOY_HOST_APP_VERSION"] = "00000000000000aa"
        fixture.host.extraEnv["ALLOY_HOST_RELEASE"] = "0.1.0"
        let old = try fixture.host.startBridge()
        _ = try await old.ping(try await old.connect())
        fixture.host.extraEnv["ALLOY_HOST_APP_VERSION"] = nil
        fixture.host.extraEnv["ALLOY_HOST_RELEASE"] = nil
        // The newer app attaches, finds the older (compatible) daemon idle, and moves it to its own version: the daemon answers
        // "now" and exits (75), the bridge exits with it, the link ends well inside the 5 s wait, and the one reconnect starts the
        // new daemon.
        let oldPID = try #require(fixture.host.daemonPID())
        let started = ContinuousClock.now
        let link = try await fixture.open()
        #expect(ContinuousClock.now - started < .seconds(4), "the old link ended by itself, not by the 5 s wait running out")
        #expect(link.hello.version == fixture.remoteVersion)
        #expect(link.hello.release == HostBuild.release)
        #expect(await fixture.host.waitDead(oldPID))
        #expect(fixture.host.daemonPID() != oldPID)
        await link.close()
    }

    @Test func connectCompletesHandshakeAndServesRPC() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let link = try await fixture.connectInstalled()
        #expect(try await link.rpc.request("ping", nil) == .string("pong"))
        #expect(link.appVersion == fixture.remoteVersion)
        await link.close()
    }

    @Test func bridgePointsCurrentAtItsOwnBuildWhenStartingTheDaemon() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let remote = try await fixture.ensureInstalled()
        // A stale `current` (an older build) is replaced when the bridge has to start the daemon.
        try HostPaths.setCurrent(version: "00000000000000aa", home: fixture.host.home.url)
        let link = try await fixture.connect(remoteBinary: remote)
        #expect(try await link.rpc.request("ping", nil) == .string("pong"))
        #expect(HostPaths.current(home: fixture.host.home.url) == fixture.remoteVersion)
        await link.close()
    }

    @Test func argvIsExact() throws {
        let argv = SSHLink.argv(try SSHTarget("me@host"), remoteCommand: "~/.alloy/host/0123456789abcdef/alloy-host bridge",
                                environment: ["ALLOY_SSH": "/opt/fake-ssh"])
        #expect(argv == ["/opt/fake-ssh", "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                         "-o", "ConnectTimeout=10", "-o", "RemoteCommand=none", "-o", "ClearAllForwardings=yes",
                         "-o", "ControlMaster=no", "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "PermitLocalCommand=no",
                         "--", "me@host", "~/.alloy/host/0123456789abcdef/alloy-host bridge"])
        #expect(SSHLink.argv(try SSHTarget("h"), remoteCommand: "x", environment: ["ALLOY_SSH": nil])[0] == "/usr/bin/ssh")
        #expect(SSHLink.argv(try SSHTarget("h"), remoteCommand: "x", environment: ["ALLOY_SSH": ""])[0] == "/usr/bin/ssh")
    }

    @Test func authFailureIsClassified() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_FAIL", "auth")
        guard case .authFailed(let detail)? = await connectError(fixture) else { Issue.record("expected authFailed"); return }
        #expect(detail.contains("Permission denied (publickey)"))
    }

    @Test func changedHostKeyKeepsFingerprintLine() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_FAIL", "hostkeychanged")
        #expect(await connectError(fixture) == .hostKey("SHA256:abc123fingerprint."))
    }

    @Test func unknownHostKeyCarriesNoFingerprint() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_FAIL", "hostkey")
        #expect(await connectError(fixture) == .hostKey(""))
    }

    @Test func unreachableIsClassified() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_FAIL", "unreachable")
        guard case .unreachable(let detail)? = await connectError(fixture) else { Issue.record("expected unreachable"); return }
        #expect(detail.contains("Could not resolve hostname"))
    }

    @Test func missingRemoteBinaryIsNotInstalled() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        // A valid path whose version was never installed: the remote shell answers 127.
        #expect(await connectError(fixture) == .notInstalled)
    }

    @Test func garbageInsteadOfHandshakeIsRefused() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_FAIL", "garbage")
        guard case .bridgeRefused? = await connectError(fixture) else { Issue.record("expected bridgeRefused"); return }
    }

    @Test func differentProtocolMajorIsAVersionMismatch() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_REPLY", #"{"handshake":{"protocolMajor":9,"appVersion":"x","role":"daemon"}}"#)
        guard case .versionMismatch? = await connectError(fixture) else { Issue.record("expected versionMismatch (daemon's major)"); return }
        // The daemon refusing the app's major says so in its reply.
        fixture.set("FAKE_SSH_REPLY", #"{"error":"protocol major 1 is not supported (host speaks 9)"}"#)
        guard case .versionMismatch? = await connectError(fixture) else { Issue.record("expected versionMismatch (refusal)"); return }
    }

    @Test func silentHostTimesOutTheHandshake() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_SLEEP", "30")
        let started = ContinuousClock.now
        do {
            _ = try await fixture.connect(handshakeTimeout: .milliseconds(300))
            Issue.record("a silent host must time out")
        } catch let error as SSHError {
            guard case .timedOut = error else { Issue.record("got \(error)"); return }
        }
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test func classifyMapsStatusAndStderr() {
        #expect(SSHError.classify(status: 127, stderr: "sh: x: command not found") == .notInstalled)
        #expect(SSHError.classify(status: 255, stderr: "REMOTE HOST IDENTIFICATION HAS CHANGED!\nSHA256:zzz\nHost key verification failed.") == .hostKey("SHA256:zzz"))
        #expect(SSHError.classify(status: 255, stderr: "Host key verification failed.") == .hostKey(""))
        #expect(SSHError.classify(status: 255, stderr: "ssh: connect to host x port 22: Connection refused") == .unreachable("ssh: connect to host x port 22: Connection refused"))
        #expect(SSHError.classify(status: 255, stderr: "Operation timed out") == .unreachable("Operation timed out"))
        #expect(SSHError.classify(status: 255, stderr: "Timeout, server host not responding.") == .unreachable("Timeout, server host not responding."))
        #expect(SSHError.classify(status: 255, stderr: "Connection reset by peer") == .unreachable("Connection reset by peer"))
        #expect(SSHError.classify(status: 255, stderr: "Connection closed by 10.0.0.1 port 22") == .unreachable("Connection closed by 10.0.0.1 port 22"))
        #expect(SSHError.classify(status: 255, stderr: "Received disconnect: Too many authentication failures") == .authFailed("Received disconnect: Too many authentication failures"))
        #expect(SSHError.classify(status: 255, stderr: "Connection to work-mac closed by remote host.\n") == .unreachable("Connection to work-mac closed by remote host."))
        #expect(SSHError.classify(status: 255, stderr: "client_loop: send disconnect: Broken pipe") == .unreachable("client_loop: send disconnect: Broken pipe"))
        #expect(SSHError.classify(status: 3, stderr: "boom\n") == .exited(3, "boom"))
        #expect(SSHError.classify(status: 255, stderr: "something else") == .exited(255, "something else"))
    }

    @Test func aliasesAreWhitelisted() throws {
        for bad in ["-oProxyCommand=x", "a b", "", "a\tb", "a\nb", "-", "a\u{7F}b", "a;b", "a$(x)", "a'b", "a`b`", "a/b", "é", "a=b", "a,b"] {
            #expect(throws: SSHError.badAlias, "\(bad.debugDescription)") { try SSHTarget(bad) }
        }
        for good in ["me@work-mac.local", "host", "[::1]", "user@[fe80::1]", "a_b.c-d:22", "A9"] {
            #expect(throws: Never.self) { try SSHTarget(good) }
        }
        #expect(throws: (any Error).self) { try JSONDecoder().decode(SSHTarget.self, from: Data("\"-oProxyCommand=x\"".utf8)) }
        let ok = try SSHTarget("me@work-mac.local")
        #expect(try JSONDecoder().decode(SSHTarget.self, from: JSONEncoder().encode(ok)) == ok)
    }

    @Test func pathsAreNeverOptionsOrShell() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        // A hostile path never reaches ssh: the link takes only a managed `~/.alloy/host/<hex>/alloy-host` path.
        let pwn = fixture.fakeHome.file("pwn")
        let hostile = "\(fixture.fakeHome.url.path)/x'; touch \(pwn.path); '"
        for path in [hostile, "~/.alloy/host/0123456789abcdef/alloy-host; touch \(pwn.path)", "~/.alloy/host/../x/alloy-host",
                     "~/.alloy/host/0123456789ABCDEF/alloy-host", "~/.alloy/host/0123/alloy-host"] {
            await #expect(throws: SSHError.self) { _ = try await fixture.connect(remoteBinary: path) }
        }
        #expect(!FileManager.default.fileExists(atPath: pwn.path))
        #expect(fixture.sshCommands.isEmpty, "ssh was never started for a bad path")

        // The installer's remote commands are exactly these, built from the hex version and a hex temp suffix only.
        _ = try await fixture.ensureInstalled()
        let v = fixture.remoteVersion
        let bin = "~/.alloy/host/\(v)/alloy-host", dir = "~/.alloy/host/\(v)"
        let commands = fixture.sshCommands
        #expect(commands.count == 4, "\(commands)")
        guard commands.count == 4 else { return }
        // The fixture has one binary for every platform, so each platform maps to the same hex version: the probe is these fixed
        // words, the local versions, and nothing the server said.
        let cases = ["Darwin arm64", "Linux x86_64", "Linux aarch64"].map { "\"\($0)\") v=\(v);;" }.joined(separator: " ")
        // The probe also asks whether the server has gzip (a compressed program is unpacked there): a fixed command, no server text.
        #expect(commands[0] == "/bin/sh -c 'if command -v gzip >/dev/null 2>&1; then echo GZIP; else echo NOGZIP; fi; "
            + "case \"$(uname -sm)\" in \(cases) *) v=;; esac; b=~/.alloy/host/$v/alloy-host; "
            + "if [ -n \"$v\" ] && test -x \"$b\"; then \"$b\" --version </dev/null; else echo MISSING; fi; uname -sm'")
        let upload = try #require(commands[1].wholeMatch(of: Regex("umask 077; mkdir -p \(NSRegularExpression.escapedPattern(for: dir)) && cat > (\(NSRegularExpression.escapedPattern(for: dir))/\\.alloy-host\\.tmp\\.[0-9a-f]{16})")))
        let temp = String(try #require(upload.output[1].substring))
        #expect(commands[2] == "/bin/sh -c 'if command -v sha256sum >/dev/null 2>&1; then sha256sum \(temp); else shasum -a 256 \(temp); fi'")
        #expect(commands[3] == "chmod 0755 \(temp) && mv -f \(temp) \(bin)")
        #expect(!commands.contains { $0.contains(fixture.fakeHome.url.path) })
        #expect(!FileManager.default.fileExists(atPath: pwn.path))
    }

    @Test func linkClosedStreamReportsCleanCloseAndExit() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        // close() ends the link cleanly.
        let first = try await fixture.connectInstalled()
        let firstClosed = first.closed
        await first.close()
        #expect(await next(firstClosed) == .some(nil))
        // A late subscriber still receives the one element.
        #expect(await next(first.closed) == .some(nil))

        // The host stopping the daemon ends the bridge cleanly (status 0).
        let second = try await fixture.connectInstalled()
        _ = try? await second.rpc.request("stop", nil)
        #expect(await next(second.closed) == .some(nil))
        // The JSON-RPC connection closed itself after the remote EOF: calls fail at once.
        await #expect(throws: JSONRPCError.self) { _ = try await second.rpc.request("ping", nil) }
        await second.close()

        // ssh dying on a signal is reported with its status (128 + 9).
        let third = try await fixture.connectInstalled()
        let pid = try #require(pid_t(String(contentsOf: fixture.pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        kill(pid, SIGKILL)  // the ssh child this test started (the fake's pid; the remote command execs in place)
        guard case .some(.some(.exited(let status, _))) = await next(third.closed) else { Issue.record("expected exited"); return }
        #expect(status == 137)
        await third.close()
    }

    @Test func closeDoesNotWaitForAHostThatStoppedReading() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        // A host that answers the handshake and then never reads stdin: writes pile up behind a full pipe.
        fixture.set("FAKE_SSH_REPLY", #"{"handshake":{"protocolMajor":1,"appVersion":"x","role":"daemon"}}"#)
        let link = try await fixture.connect()
        let rpc = link.rpc
        let flood = Task { for _ in 0..<8 { try await rpc.notify("flood", .string(String(repeating: "a", count: 100_000))) } }
        try await Task.sleep(for: .milliseconds(300))
        let grace = Duration.milliseconds(500)
        let started = ContinuousClock.now
        await link.close(grace: grace)
        #expect(ContinuousClock.now - started < grace * 1.5, "close() must finish within about 1.5 times the grace period")
        _ = await flood.result
    }

    @Test func runningDaemonKeepsItsCurrentWhenAnotherBridgeFindsNoSocket() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        _ = try await fixture.ensureInstalled()
        // A daemon that owns daemon.lock (here: held by the test, as while it is still starting) is never switched under:
        // a bridge that finds no socket must leave `current` alone.
        let lockFD = open(HostPaths.lockFile(home: fixture.host.home.url).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(lockFD >= 0)
        defer { close(lockFD) }
        try #require(flock(lockFD, LOCK_EX | LOCK_NB) == 0)
        try HostPaths.setCurrent(version: "00000000000000aa", home: fixture.host.home.url)
        let bridge = Process()
        bridge.executableURL = fixture.installedBinary
        bridge.arguments = ["bridge"]
        bridge.environment = fixture.host.env
        bridge.standardInput = Pipe()
        bridge.standardOutput = FileHandle.nullDevice
        bridge.standardError = FileHandle.nullDevice
        try bridge.run()
        defer { if bridge.isRunning { bridge.terminate() } }
        try await Task.sleep(for: .milliseconds(1500))
        #expect(HostPaths.current(home: fixture.host.home.url) == "00000000000000aa")
        // `Process.waitUntilExit()` can wait forever on a child that is already gone (it hung this suite for minutes: the bridge
        // had exited and was no longer a process, and Foundation never saw it). Wait a bounded time, then SIGKILL our child.
        let pid = bridge.processIdentifier
        bridge.terminate()
        for _ in 0..<100 where bridge.isRunning && kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        if bridge.isRunning && kill(pid, 0) == 0 {
            kill(pid, SIGKILL)
            Issue.record("the bridge outlived SIGTERM by 5 s")
        }
        // With the lock free the same bridge does repoint (the other test covers it through a full link).
        flock(lockFD, LOCK_UN)
    }

    @Test func helloWithoutReleaseDecodesAsZero() throws {
        let json = #"{"home":"/h","storeRoot":"/s","os":"macOS","arch":"arm64","version":"0123456789abcdef","agentsAvailable":true}"#
        let hello = try JSONDecoder().decode(HostRPC.HelloResult.self, from: Data(json.utf8))
        #expect(hello.release == "0.0.0")
        #expect(HostBuild.isNewer(HostBuild.release, than: hello.release))
    }

    @Test func closingInputGivesUpOnAStuckWrite() async throws {
        // The child sleeps and never reads: a large write blocks the write queue.
        let proc = try SSHProcess(argv: ["/bin/sleep", "30"])
        let writer = Task { try? await proc.send(Data(count: 4 << 20)) }
        try await Task.sleep(for: .milliseconds(200))
        let started = ContinuousClock.now
        let done = await proc.closeInput(within: .milliseconds(300))
        #expect(!done)
        #expect(ContinuousClock.now - started < .seconds(2))
        await proc.stop(grace: .milliseconds(200))  // SIGTERM ends our own sleep and fails the blocked write
        _ = await writer.value
        #expect(!proc.isRunning)
    }

    // MARK: -

    /// Connects to a host that the fixture's fake ssh fails (or that lacks the binary) and returns the error.
    private func connectError(_ fixture: SSHFixture) async -> SSHError? {
        do {
            let link = try await fixture.connect(remoteBinary: try HostInstaller.remoteBinary(version: "0123456789abcdef"))
            await link.close()
            return nil
        } catch { return error as? SSHError }
    }

    /// The first element of `stream`, or nil if it does not arrive within 10 s.
    private func next(_ stream: AsyncStream<SSHError?>) async -> SSHError?? {
        await withTaskGroup(of: SSHError??.self) { group in
            group.addTask { for await value in stream { return .some(value) }; return nil }
            group.addTask { try? await Task.sleep(for: .seconds(10)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
