import AlloyCore
@testable import AlloyRemote
import AlloyTestSupport
import Foundation
import Testing

/// Everything an ssh test needs: a fake `ssh` (`Support/fake-ssh`) that runs the remote command locally with `HOME` set to a
/// temp directory, an isolated `ALLOY_HOST_HOME` (reached as `~/.alloy/host` through a symlink), launchd off. The settings
/// reach the ssh child through `environment` (an override handed to the child process); the test process's own environment is
/// never changed, so other suites running in the same process cannot see it.
final class SSHFixture: @unchecked Sendable {
    let host = HostFixture()
    let fakeHome = TempDir("fakessh-home")
    private let scripts = TempDir("fakessh-bin")
    let logFile: URL
    let pidFile: URL
    private let lock = NSLock()
    private var overrides: [String: String?] = [:]

    var binary: URL { hostBinary() }
    var remoteVersion: String { (try? HostPaths.contentVersion(ofBinaryAt: binary)) ?? "unknown" }
    var environment: [String: String?] { lock.withLock { overrides } }

    init() throws {
        logFile = scripts.file("ssh.log")
        pidFile = scripts.file("ssh.pid")
        let fm = FileManager.default
        try fm.createDirectory(at: fakeHome.file(".alloy"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: fakeHome.file(".alloy/host"), withDestinationURL: host.home.url)
        // Bundle resources need not be executable: run a copy that is.
        let source = try #require(Bundle.module.url(forResource: "fake-ssh", withExtension: nil, subdirectory: "Support"))
        let script = scripts.file("fake-ssh")
        try fm.copyItem(at: source, to: script)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        set("ALLOY_SSH", script.path)
        set("FAKE_SSH_HOME", fakeHome.url.path)
        set("FAKE_SSH_LOG", logFile.path)
        set("FAKE_SSH_PIDFILE", pidFile.path)
        for (key, value) in host.env where ["ALLOY_HOST_HOME", "ALLOY_HOST_LAUNCHD", "ALLOY_LAUNCH_AGENTS_DIR"].contains(key) { set(key, value) }
        for key in ["ALLOY_HOST_APP_VERSION", "ALLOY_LAUNCHCTL"] { set(key, nil) }
    }

    func set(_ key: String, _ value: String?) { lock.withLock { overrides[key] = .some(value) } }

    var target: SSHTarget { get throws { try SSHTarget("fake-host") } }

    /// Remote commands received, one per ssh invocation.
    var sshCommands: [String] {
        ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "").split(separator: "\n").map {
            String($0.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).last ?? "")
        }
    }

    /// The pid the fake ssh last recorded (the bridge it started).
    var pidFileValue: pid_t? {
        (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    var installedBinary: URL { host.home.url.appendingPathComponent(remoteVersion).appendingPathComponent("alloy-host") }

    func ensureInstalled(commandTimeout: Duration = .seconds(30)) async throws -> String {
        try await HostInstaller.ensureInstalled(target, localBinary: binary, environment: environment, commandTimeout: commandTimeout)
    }

    func connect(remoteBinary: String? = nil, handshakeTimeout: Duration = SSHLink.handshakeTimeout) async throws -> SSHLink {
        let remote = try remoteBinary ?? HostInstaller.remoteBinary(version: remoteVersion)
        return try await SSHLink.connect(target, remoteBinary: remote, environment: environment, handshakeTimeout: handshakeTimeout)
    }

    /// Installs `alloy-host` on the fake host and connects through the handshake (without `host.hello`).
    func connectInstalled() async throws -> SSHLink {
        let remote = try await ensureInstalled()
        return try await connect(remoteBinary: remote)
    }

    func open() async throws -> SSHLink {
        let remote = try await ensureInstalled()
        return try await SSHLink.open(target, remoteBinary: remote, clientID: UUID(), clientName: "Test Mac", environment: environment)
    }

    /// Stops the daemon this fixture started.
    func shutdown() { host.shutdown() }
}
