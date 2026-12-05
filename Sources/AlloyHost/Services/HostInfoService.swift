import AlloyCore
import AlloyRemote
import AlloyRPC
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum JSONRPCErrors {
    /// -32602, "invalid params": the request is well formed but cannot be served as asked.
    static func invalid(_ message: String) -> JSONRPCError { JSONRPCError(code: -32602, message: message) }
}

/// `host.hello`, `host.upgrade`, `ping` and `stop`.
struct HostInfoService: HostService {
    let projects: Projects

    /// The Alloy release this daemon reports: `ALLOY_HOST_RELEASE` when set (tests, packaging), else `HostBuild.release`.
    static var release: String {
        if let override = ProcessInfo.processInfo.environment["ALLOY_HOST_RELEASE"], !override.isEmpty { return override }
        return HostBuild.release
    }

    /// The server user's home: the daemon's own `HOME` when it has one (the home its shells and agents get), else the passwd entry's.
    static func userHome() -> String? {
        if let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix("/") { return home }
        return PtyService.passwordEntry().map(\.home).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// What this daemon offers beyond the base protocol. "agents" only with a GUI session (launchd): an agent needs the user's
    /// logins and keychain, which a daemon started outside the login session does not have. "whileAwayCursor" (with "agents"):
    /// `agent.whileAway` honours `after`.
    /// A client whose stream-channel window is below the default (`streamWindow`) is told of none of the stream features: every stream's items
    /// are one fixed size, sized for the default window, and it could not take them (`StreamRegistry.attach` would refuse it).
    static func features(agentsAvailable: Bool, streamWindow: Int = Handshake.Windows.otherDefault) -> [String] {
        #if DEBUG
        // TEST ONLY (debug builds, with test hooks): the features a test names, comma separated, to stand in for an older daemon.
        let env = ProcessInfo.processInfo.environment
        if env["ALLOY_HOST_TEST_HOOKS"] == "1", let named = env["ALLOY_HOST_TEST_FEATURES"] {
            return named.split(separator: ",").map(String.init)
        }
        #endif
        guard streamWindow >= Handshake.Windows.otherDefault else { return [] }
        return agentsAvailable ? ["pty", "agents", "whileAwayCursor"] : ["pty"]
    }

    func register(on router: RPCRouter) {
        router.register(.ping) { (_, _: HostRPC.Empty) -> String in "pong" }
        router.register(.stop) { (_, _: HostRPC.Empty) -> HostRPC.Empty in
            DispatchQueue.global().async { Daemon.stopProcess() }
            return HostRPC.Empty()
        }
        router.register(.hello) { [projects] (connection, params: HostRPC.HelloParams) -> HostRPC.HelloResult in
            let identity = HostConnection.Identity(clientID: params.clientID, clientName: params.clientName)
            connection.identity = identity
            projects.connected(connection, identity)
            let home = HostPaths.home()
            let agentsAvailable = LaunchAgent.isRunningUnderLaunchd()
            var info = utsname()
            uname(&info)
            let arch = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return HostRPC.HelloResult(home: home.path, storeRoot: home.appendingPathComponent("projects").path,
                                       os: "macOS", arch: arch, version: HostPaths.version,
                                       agentsAvailable: agentsAvailable, release: Self.release,
                                       features: Self.features(agentsAvailable: agentsAvailable,
                                                               streamWindow: connection.mux?.peerWindows.other ?? Handshake.Windows.otherDefault),
                                       loginShell: PtyService.passwordEntry()?.shell, userHome: Self.userHome())
        }
        // Not counted as work: it waits for the work to end, and must not wait for itself.
        router.register(.upgrade, countsAsWork: false) { (_, params: HostRPC.UpgradeParams) -> HostRPC.UpgradeResult in
            try Self.upgrade(to: params.version)
        }
    }

    /// "same": already running that version. "now": no work is running, so `current` is repointed, the answer is queued, every
    /// connection's queued output is flushed and the daemon exits with `restartExitCode` (launchd starts `current`; without
    /// launchd the next bridge does). "deferred": busy; the same happens, without an answer to wait for, when the work count
    /// reaches 0. A switch that fails then is logged and the daemon keeps running.
    static func upgrade(to version: String) throws -> HostRPC.UpgradeResult {
        let home = HostPaths.home()
        Daemon.logger.notice("upgrade requested: \(HostPaths.version, privacy: .public) -> \(version, privacy: .private)")
        if version == HostPaths.version {
            Idle.cancelAfterWork()  // a switch away that was waiting for idle is off
            if let current = HostPaths.current(home: home), current != version { try HostPaths.setCurrent(version: version, home: home) }
            return HostRPC.UpgradeResult(state: "same")
        }
        // A plain directory name, and a directory that holds the binary.
        guard !version.isEmpty, !version.contains("/"), !version.hasPrefix("."),
              FileManager.default.isExecutableFile(atPath: HostPaths.versionDir(home: home, version: version)
                .appendingPathComponent("alloy-host").path)
        else { throw JSONRPCErrors.invalid("version \(version) is not installed") }

        let failure = Locked<(any Error)?>(nil)
        @Sendable func switchCurrent() -> Bool {
            do { try HostPaths.setCurrent(version: version, home: home); return true } catch {
                Daemon.logger.error("upgrade: cannot switch to version \(version, privacy: .private): \(String(describing: error), privacy: .private)")
                failure.withLock { $0 = error }
                return false
            }
        }
        let ranNow = Idle.afterWork(now: {
            // The answer must leave first: restart once it is queued.
            if switchCurrent() { RequestContext.afterReply { Daemon.restart() } }
        }, later: {
            if switchCurrent() { Daemon.restart() }
        })
        if ranNow, let error = failure.withLock({ $0 }) { throw error }
        Daemon.logger.notice("upgrade to \(version, privacy: .private): \(ranNow ? "restarting now" : "deferred until idle", privacy: .public)")
        return HostRPC.UpgradeResult(state: ranNow ? "now" : "deferred")
    }
}
