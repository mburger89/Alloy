@testable import AlloyCore
@testable import AlloyKit
@testable import AlloyRemote
import AlloyTestSupport
import Foundation
import MetalUITesting
import Testing

/// The offer to keep sessions running after logout on a Linux server (`loginctl enable-linger`). The window's hello facts and the
/// daemon's `host.enableLinger` are stood in for (the daemon here is a Mac's); the rest is the real window and banner.
@MainActor
@Suite(.serialized) struct LingerBannerTests {
    private struct Refused: Error {}

    /// An open window whose server says it is Linux with systemd and linger off.
    private func lingerOff(_ configure: (RemoteWindow) -> Void = { _ in }) async throws -> RemoteWindowRig {
        let rig = try RemoteWindowRig()
        rig.remote.serverFactsOverride = ("Linux", "systemd", false)
        configure(rig.remote)
        try await rig.open()
        return rig
    }

    @Test func systemdWithLingerOffShowsTheOffer() async throws {
        let rig = try await lingerOff()
        defer { rig.ssh.shutdown() }
        let banner = try #require(rig.remote.banner)
        #expect(banner.text == "Sessions on \(rig.alias) stop when you log out. Keep them running?")
        #expect(banner.action == .keepRunning && banner.alternate == .notNow)
        #expect(rig.label("remote-banner-text") == banner.text)
        #expect(rig.label("remote-banner-action") == "Keep running")
        #expect(rig.label("remote-banner-alternate") == "Not now")
        await rig.close()
    }

    @Test func noOfferWhenLingerIsOnOrTheServerIsNotLinux() async throws {
        for facts: (String, String?, Bool?) in [("Linux", "systemd", true), ("Linux", "systemd", nil), ("macOS", "launchd", nil),
                                               ("macOS", "none", false), ("Linux", nil, false)] {
            let rig = try RemoteWindowRig()
            defer { rig.ssh.shutdown() }
            rig.remote.serverFactsOverride = facts
            try await rig.open()
            #expect(rig.remote.banner == nil, "\(facts)")
            await rig.close()
        }
    }

    @Test func keepRunningSucceedingHidesTheBannerAndAsksTheDaemonOnce() async throws {
        let rig = try await lingerOff()
        defer { rig.ssh.shutdown() }
        var asked = 0
        rig.remote.enableLingerOverride = { _ in asked += 1 }
        try rig.click("remote-banner-action")
        await rig.until("the banner goes") { rig.remote.banner == nil && !rig.exists("remote-banner") }
        #expect(asked == 1)
        #expect(rig.remote.lingerEnabled)
        await rig.close()
    }

    @Test func keepRunningWaitsForTheDaemonAndShowsNoButtons() async throws {
        let rig = try await lingerOff()
        defer { rig.ssh.shutdown() }
        let gate = AsyncGate()
        rig.remote.enableLingerOverride = { _ in await gate.wait() }
        try rig.click("remote-banner-action")
        await rig.until("working") { rig.remote.lingerPhase == .enabling }
        #expect(rig.remote.banner?.action == nil && rig.remote.banner?.alternate == nil)
        // A second press while it runs does nothing.
        await rig.remote.keepRunning()
        gate.open()
        await rig.until("done") { rig.remote.lingerEnabled }
        await rig.close()
    }

    @Test func keepRunningFailingShowsTheSudoCommandWithCopy() async throws {
        let rig = try await lingerOff()
        defer { rig.ssh.shutdown() }
        rig.remote.enableLingerOverride = { _ in throw Refused() }
        try rig.click("remote-banner-action")
        await rig.until("the command shows") { rig.remote.lingerPhase == .failed }
        let banner = try #require(rig.remote.banner)
        #expect(banner.text == "Run this on \(rig.alias): sudo loginctl enable-linger $USER")
        #expect(banner.action == .copyCommand)
        #expect(rig.label("remote-banner-action") == "Copy")
        try rig.click("remote-banner-action")
        #expect(rig.window.window.clipboard.read(String.self) == "sudo loginctl enable-linger $USER", "Copy puts only the command on the clipboard")
        #expect(rig.remote.banner != nil, "copying does not dismiss it")
        await rig.close()
    }

    @Test func anOlderDaemonWithoutTheMethodIsAFailureToo() async throws {
        // The real daemon here is a Mac's and refuses `host.enableLinger`, as an older daemon answers "method not found".
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        rig.remote.serverFactsOverride = ("Linux", "systemd", false)
        try await rig.open()
        await rig.remote.keepRunning()
        #expect(rig.remote.lingerPhase == .failed)
        #expect(rig.remote.banner?.action == .copyCommand)
        await rig.close()
    }

    @Test func theCommandNamesTheSSHUserOrLeavesItToTheServersShell() {
        #expect(RemoteWindow.lingerCommand(alias: "me@example") == "sudo loginctl enable-linger me")
        #expect(RemoteWindow.lingerCommand(alias: "example") == "sudo loginctl enable-linger $USER")
        #expect(RemoteWindow.lingerCommand(alias: "dev-box") == "sudo loginctl enable-linger $USER")
        #expect(RemoteWindow.lingerCommand(alias: "@example") == "sudo loginctl enable-linger $USER")
        #expect(RemoteWindow.lingerCommand(alias: "a.b_c-d@example") == "sudo loginctl enable-linger a.b_c-d")
        // A name with anything a shell reads is quoted.
        #expect(RemoteWindow.lingerCommand(alias: "me:x@example") == "sudo loginctl enable-linger 'me:x'")
    }

    @Test func noSystemdUserSessionSaysSoWithoutAButton() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        rig.remote.serverFactsOverride = ("Linux", "none", false)
        try await rig.open()
        let banner = try #require(rig.remote.banner)
        #expect(banner.text == "Sessions on \(rig.alias) stop when you log out (no systemd user session)")
        #expect(banner.action == nil && banner.alternate == nil)
        #expect(!rig.exists("remote-banner-action") && !rig.exists("remote-banner-alternate"))
        #expect(rig.exists("remote-banner"))
        await rig.close()
    }

    @Test func notNowIsRememberedPerHost() async throws {
        let rig = try await lingerOff()
        defer { rig.ssh.shutdown() }
        try rig.click("remote-banner-alternate")
        await rig.until("the banner goes") { rig.remote.banner == nil }
        #expect(rig.remote.lingerDeclined)
        // Saved in the settings file, under this host name only.
        let saved = AlloySettings.load(appSupport: rig.support.url)
        #expect(saved.lingerDeclinedHosts == [rig.alias])
        await rig.close()

        // A later window on the same host (the same settings) does not offer it again.
        try await rig.reopen(make: { host in
            Workspace(projectRoot: rig.root, appSupport: rig.support.url, settings: AlloySettings.load(appSupport: rig.support.url), host: host,
                      makeTransport: { _ in rig.transports.make() })
        }, configure: { $0.serverFactsOverride = ("Linux", "systemd", false) })
        #expect(rig.remote.lingerDeclined)
        #expect(rig.remote.banner == nil)
        await rig.close()
    }

    @Test func notNowForOneHostDoesNotSilenceAnother() async throws {
        let rig = try await lingerOff()
        defer { rig.ssh.shutdown() }
        var settings = rig.workspace.settings
        settings.lingerDeclinedHosts = ["other-host"]
        try rig.workspace.updateSettings(settings)
        #expect(!rig.remote.lingerDeclined)
        #expect(rig.remote.banner?.action == .keepRunning)
        await rig.close()
    }

    @Test func lingerDeclinedHostsSurviveALoadAndAnOlderFileLoads() throws {
        let dir = TempDir("linger-settings")
        var s = AlloySettings()
        s.lingerDeclinedHosts = ["a", "b"]
        try s.save(appSupport: dir.url)
        #expect(AlloySettings.load(appSupport: dir.url).lingerDeclinedHosts == ["a", "b"])
        let old = TempDir("linger-settings-old")
        try AlloySettings.ensureSupportDirectory(appSupport: old.url)
        try Data("{\"theme\":\"dracula\"}".utf8).write(to: old.url.appendingPathComponent("Alloy/settings.json"))
        #expect(AlloySettings.load(appSupport: old.url).lingerDeclinedHosts == [])
    }
}

/// Holds a test's fake daemon call until the test lets it go.
private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { c in
            let go = lock.withLock { () -> Bool in if !opened { waiters.append(c) }; return opened }
            if go { c.resume() }
        }
    }
    func open() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in opened = true; defer { waiters = [] }; return waiters }
        for c in all { c.resume() }
    }
}
