import AlloyRPC
@testable import AlloyRemote
import AlloyTestSupport
@testable import AlloyHost
import Foundation
import Testing

/// A stand-in for `launchctl`: a script that records its arguments to `calls.log` beside it. It "has" a GUI session unless
/// `nogui` exists, and the agent is "loaded" only while `loaded` exists (`bootout` removes it). Nothing here touches launchd.
private final class FakeLaunchctl: @unchecked Sendable {
    let dir = TempDir("alloy-fakectl")
    var script: URL { dir.file("launchctl") }
    var logURL: URL { dir.file("calls.log") }

    init() throws {
        let body = """
        #!/bin/sh
        D="$(dirname "$0")"
        echo "$*" >> "$D/calls.log"
        [ -e "$D/slow" ] && sleep 6
        case "$1" in
          print) case "$2" in
                   */dev.alloy.host) [ -e "$D/loaded" ] || exit 113 ;;
                   *) [ -e "$D/nogui" ] && exit 113 ;;
                 esac ;;
          bootstrap) if [ -e "$D/failbootstrap" ]; then [ -e "$D/loadonfail" ] && touch "$D/loaded"; exit 1; fi ;;
          bootout) rm -f "$D/loaded" ;;
        esac
        exit 0

        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    func set(_ flag: String) { FileManager.default.createFile(atPath: dir.file(flag).path, contents: Data()) }
    func has(_ flag: String) -> Bool { FileManager.default.fileExists(atPath: dir.file(flag).path) }
    var calls: [String] {
        ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
}

/// `<home>/current` -> a version directory holding an executable `alloy-host`, so the bridge may use launchd.
private func installCurrent(_ host: HostFixture) throws {
    let dir = host.home.file("v1")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let exe = dir.appendingPathComponent("alloy-host")
    try "#!/bin/sh\nexit 0\n".write(to: exe, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    try FileManager.default.createSymbolicLink(atPath: host.home.file("current").path, withDestinationPath: "v1")
}

@Suite(.serialized) struct LaunchAgentTests {
    private let gui = "gui/\(getuid())"

    @Test func plistHasKeepAliveAndArgs() throws {
        let home = URL(fileURLWithPath: "/tmp/some/alloy-home", isDirectory: true)
        let object = try PropertyListSerialization.propertyList(from: LaunchAgent.plist(home: home), format: nil)
        let plist = try #require(object as? [String: Any])
        #expect(plist["Label"] as? String == "dev.alloy.host")
        #expect(plist["ProgramArguments"] as? [String] == ["/tmp/some/alloy-home/current/alloy-host", "daemon"])
        #expect(plist["KeepAlive"] as? [String: Bool] == ["SuccessfulExit": false])
        #expect(LaunchAgent.restartExitCode == 75)
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect((plist["EnvironmentVariables"] as? [String: String])?["ALLOY_HOST_HOME"] == "/tmp/some/alloy-home")
        #expect(plist["StandardOutPath"] == nil && plist["StandardErrorPath"] == nil)
    }

    @Test func runningUnderLaunchdFollowsXPCServiceName() {
        #expect(LaunchAgent.isRunningUnderLaunchd(environment: ["XPC_SERVICE_NAME": "dev.alloy.host"]))
        #expect(!LaunchAgent.isRunningUnderLaunchd(environment: ["XPC_SERVICE_NAME": "0"]))
        #expect(!LaunchAgent.isRunningUnderLaunchd(environment: ["XPC_SERVICE_NAME": "com.apple.Terminal"]))
        #expect(!LaunchAgent.isRunningUnderLaunchd(environment: [:]))
    }

    @Test func bridgeFallsBackToSetsidWhenLaunchdDisabled() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "0", "ALLOY_LAUNCHCTL": fake.script.path]
        try installCurrent(host)
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        #expect(try await bridge.ping(mux) == .string("pong"))
        #expect(fake.calls.isEmpty, "\(fake.calls)")
        #expect(!FileManager.default.fileExists(atPath: host.agentsDirectory.appendingPathComponent("dev.alloy.host.plist").path))
        await mux.close()
    }

    // launchd only: on Linux the bridge uses the systemd user service (SystemdUnitTests), never launchctl.
    #if os(macOS)
    @Test func bridgeFallsBackToSetsidWithoutGUISession() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        fake.set("nogui")
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        try installCurrent(host)
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        #expect(try await bridge.ping(mux) == .string("pong"))
        #expect(fake.calls == ["print \(gui)"], "\(fake.calls)")
        await mux.close()
    }

    @Test func bridgeBootstrapsThePlistWhenNotLoaded() throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        try installCurrent(host)
        let bridge = try host.startBridge()
        // The fake bootstrap starts nothing, so the socket never appears and the bridge gives up after its 5 s wait.
        #expect(bridge.waitExit())
        #expect(bridge.process.terminationStatus == 1)
        let plistPath = host.agentsDirectory.appendingPathComponent("dev.alloy.host.plist").path
        #expect(fake.calls == ["print \(gui)", "print \(gui)/dev.alloy.host", "bootstrap \(gui) \(plistPath)"], "\(fake.calls)")
        let plist = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: plistPath)), format: nil) as? [String: Any])
        #expect(plist["KeepAlive"] as? [String: Bool] == ["SuccessfulExit": false])
    }

    @Test func bridgeKicksTheLoadedAgentInsteadOfBootstrappingAgain() throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        fake.set("loaded")
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        try installCurrent(host)
        let bridge = try host.startBridge()
        #expect(bridge.waitExit())
        #expect(fake.calls == ["print \(gui)", "print \(gui)/dev.alloy.host", "kickstart \(gui)/dev.alloy.host"], "\(fake.calls)")
    }

    /// Stop Server deletes the plist, but launchd keeps the job loaded until logout. The reconnect's bridge kickstarts that job
    /// and writes the plist back, so the daemon starts at the next login again.
    @Test func reconnectAfterStopServerWritesThePlistBack() throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        fake.set("loaded")
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        try installCurrent(host)
        let plistPath = host.agentsDirectory.appendingPathComponent("dev.alloy.host.plist").path
        #expect(!FileManager.default.fileExists(atPath: plistPath), "as Stop Server leaves it")
        let bridge = try host.startBridge()
        #expect(bridge.waitExit())
        #expect(fake.calls == ["print \(gui)", "print \(gui)/dev.alloy.host", "kickstart \(gui)/dev.alloy.host"], "\(fake.calls)")
        let plist = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: plistPath)), format: nil) as? [String: Any])
        #expect(plist["KeepAlive"] as? [String: Bool] == ["SuccessfulExit": false])
        #expect(plist["RunAtLoad"] as? Bool == true)
    }

    @Test func bridgeSkipsLaunchdWhenCurrentIsNotInstalled() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        #expect(try await bridge.ping(mux) == .string("pong"))
        #expect(fake.calls.isEmpty, "\(fake.calls)")
        await mux.close()
    }

    @Test func stopBootsOutWhenAgentLoaded() throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        fake.set("loaded")
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        #expect(try host.run(["stop"]) == 0)
        #expect(fake.calls == ["print \(gui)/dev.alloy.host", "bootout \(gui)/dev.alloy.host"], "\(fake.calls)")
        #expect(!fake.has("loaded"))
    }

    @Test func stopLeavesLaunchdAloneWhenAgentNotLoaded() throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        #expect(try host.run(["stop"]) == 0)
        #expect(fake.calls == ["print \(gui)/dev.alloy.host"], "\(fake.calls)")
    }

    @Test func bootstrapFailureRechecksBeforeFallback() throws {
        // Bootstrap fails but the job is loaded: the bridge waits on it and spawns no daemon of its own.
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        fake.set("failbootstrap"); fake.set("loadonfail")
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        try installCurrent(host)
        let bridge = try host.startBridge()
        #expect(bridge.waitExit())
        #expect(bridge.process.terminationStatus == 1)
        let plistPath = host.agentsDirectory.appendingPathComponent("dev.alloy.host.plist").path
        #expect(fake.calls == ["print \(gui)", "print \(gui)/dev.alloy.host", "bootstrap \(gui) \(plistPath)",
                               "print \(gui)/dev.alloy.host"], "\(fake.calls)")
        #expect(host.daemonPID() == nil, "no setsid daemon")
    }

    @Test func bootstrapFailureNotLoadedBootsOutThenFallsBack() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        fake.set("failbootstrap")
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        try installCurrent(host)
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        #expect(try await bridge.ping(mux) == .string("pong"))
        let plistPath = host.agentsDirectory.appendingPathComponent("dev.alloy.host.plist").path
        #expect(fake.calls == ["print \(gui)", "print \(gui)/dev.alloy.host", "bootstrap \(gui) \(plistPath)",
                               "print \(gui)/dev.alloy.host", "bootout \(gui)/dev.alloy.host"], "\(fake.calls)")
        #expect(host.daemonPID() != nil)
        await mux.close()
    }

    @Test func stopDeletesThePlist() throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        let plist = host.agentsDirectory.appendingPathComponent("dev.alloy.host.plist")
        try Data("x".utf8).write(to: plist)
        #expect(try host.run(["stop"]) == 0)
        #expect(!FileManager.default.fileExists(atPath: plist.path))
    }

    /// A launchctl that hangs past `stop`'s 5 s budget: the plist is gone before the first launchctl call, so the stop still
    /// holds across logins.
    @Test func stopDeletesThePlistBeforeASlowLaunchctl() throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let fake = try FakeLaunchctl()
        fake.set("loaded")
        fake.set("slow")
        // The fixture's own `stop` at the end need not wait out the slow launchctl again.
        defer { try? FileManager.default.removeItem(at: fake.dir.file("slow")) }
        host.extraEnv = ["ALLOY_HOST_LAUNCHD": "1", "ALLOY_LAUNCHCTL": fake.script.path]
        let plist = host.agentsDirectory.appendingPathComponent("dev.alloy.host.plist")
        try Data("x".utf8).write(to: plist)
        _ = try host.run(["stop"])
        #expect(!FileManager.default.fileExists(atPath: plist.path))
        #expect(fake.calls.first == "print \(gui)/dev.alloy.host", "\(fake.calls)")
    }

    @Test func daemonStopRequestDeletesThePlistOnlyUnderLaunchd() async throws {
        for underLaunchd in [true, false] {
            let host = HostFixture()
            defer { host.shutdown() }
            host.extraEnv = ["XPC_SERVICE_NAME": underLaunchd ? "dev.alloy.host" : "0"]
            let plist = host.agentsDirectory.appendingPathComponent("dev.alloy.host.plist")
            try Data("x".utf8).write(to: plist)
            let bridge = try host.startBridge()
            let mux = try await bridge.connect()
            let pid = try #require(host.daemonPID())
            let rpc = JSONRPCConnection(channel: await mux.open(Handshake.controlChannel))
            await rpc.start()
            _ = try? await rpc.request("stop", nil)
            #expect(await host.waitDead(pid))
            #expect(FileManager.default.fileExists(atPath: plist.path) == !underLaunchd)
            await mux.close()
        }
    }
    #endif

    @Test func sigtermCleansUpAndExitsZero() async throws {
        let host = HostFixture()
        defer { host.shutdown() }
        let bridge = try host.startBridge()
        let mux = try await bridge.connect()
        let pid = try #require(host.daemonPID())
        kill(pid, SIGTERM)
        #expect(await host.waitDead(pid))
        #expect(!FileManager.default.fileExists(atPath: try host.socketURL.path))
        #expect(!FileManager.default.fileExists(atPath: HostPaths.pidFile(home: host.home.url).path))
        await mux.close()
    }
}
