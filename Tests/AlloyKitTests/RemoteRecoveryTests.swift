@testable import AlloyCore
@testable import AlloyKit
@testable import AlloyRemote
import AlloyTestSupport
import Darwin
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

/// The final review's recovery paths, end to end over the fake ssh to a real daemon (`RemoteWindowRig`): closing a window
/// whose edits can't reach the server, a window that went offline by itself on a live link, and "Reopen here" after the
/// other Mac wrote the shared store.
@MainActor
@Suite(.serialized) struct RemoteRecoveryTests {
    // MARK: Closing with edits the server can't take

    /// Dirty buffers, the link killed, the window closes: it asks instead of dropping them. Keep Window Open keeps it; Save
    /// Copies to This Mac… writes each buffer under the folder chosen here (relative paths kept, a taken name not
    /// overwritten) and closes, and nothing reaches the server.
    @Test func closingAnOfflineWindowAsksAndSavesCopiesOnThisMac() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        let dir = rig.project.url
        try RemoteE2EFixtures.makeRepository(dir)
        let autosave = ManualClock()
        try await rig.open(make: { host in
            Workspace(projectRoot: rig.root, appSupport: rig.support.url, settings: AlloySettings(), host: host,
                      makeTransport: { _ in rig.transports.make() }, autosaveClock: autosave)
        })
        let ws = try #require(rig.workspace)
        await ws.open("a.swift")
        await ws.open("src/b.swift")
        let a = try #require(ws.document("a.swift")), b = try #require(ws.document("src/b.swift"))
        _ = a.buffer.replace(0..<0, with: "// typed offline\n")
        _ = b.buffer.replace(0..<0, with: "// also typed\n")
        try rig.killLink()
        await rig.until("offline") { ws.remoteAvailability == .offline(reason: Workspace.reconnectingReason(to: rig.alias)) }
        let hostHome = try #require(rig.connection.host?.processes.home)
        let watched = RemoteE2EFixtures.serverRoots(dir, rig: rig, home: hostHome)
        let server = RemoteE2EFixtures.files(under: watched)

        let copies = TempDir("u2-copies", resolveSymlinks: true)
        try "an older copy\n".write(to: copies.file("a.swift"), atomically: true, encoding: .utf8)
        var asked = 0
        rig.launcher.chooseCopiesFolder = { asked += 1; return copies.url }
        var replies: [Bool] = []

        // Close: the prompt, and the close waits on it.
        #expect(rig.launcher.shutdownRequested { replies.append($0) } == .later)
        await rig.until("prompt") { rig.launcher.unsavedPrompt != nil }
        let prompt = try #require(rig.launcher.unsavedPrompt)
        #expect(prompt.title == "2 unsaved changes can't be saved to \(rig.alias) right now.")
        #expect(prompt.paths == ["a.swift", "src/b.swift"])
        #expect(replies.isEmpty)
        // The prompt as the window shows it: Keep Window Open (the default) keeps the window and the edits.
        let shown = try TestWindow(size: Size(width: Pixels(900), height: Pixels(600))) {
            launcherRoot(model: rig.launcher, center: rig.center)
        }
        shown.tick(); shown.tick()
        let alert = try #require(shown.platformWindow.presentedAlerts.last, "no alert is showing")
        #expect(alert.title == prompt.title)
        #expect(alert.message == "a.swift\nsrc/b.swift")
        #expect(alert.buttons.map(\.title) == ["Keep Window Open", "Save Copies to This Mac\u{2026}", "Discard Changes"])
        #expect(alert.buttons.map(\.isDefault) == [true, false, false], "Keep Window Open is the default")
        try shown.respondToAlert(button: "Keep Window Open")
        shown.tick()
        #expect(replies == [false])
        #expect(rig.launcher.unsavedPrompt == nil && a.isDirty && b.isDirty)

        // Close again, then Save Copies to This Mac….
        _ = rig.launcher.shutdownRequested { replies.append($0) }
        await rig.until("prompt again") { rig.launcher.unsavedPrompt != nil }
        shown.tick(); shown.tick()
        try shown.respondToAlert(button: "Save Copies to This Mac\u{2026}")
        await rig.until("closed") { replies == [false, true] }
        #expect(asked == 1)
        #expect(RemoteE2EFixtures.read(copies.file("a 2.swift")) == "// typed offline\nlet a = 1\n")
        #expect(RemoteE2EFixtures.read(copies.file("a.swift")) == "an older copy\n", "a file on this Mac is never overwritten")
        #expect(RemoteE2EFixtures.read(copies.file("src/b.swift")) == "// also typed\nlet b = 1\n")
        #expect(RemoteE2EFixtures.files(under: watched) == server, "nothing was written to the server")
        await rig.close()
    }

    /// Discard Changes closes without saving those files.
    @Test func discardClosesWithoutSavingTheFiles() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        let autosave = ManualClock()
        try await rig.open(make: { host in
            Workspace(projectRoot: rig.root, appSupport: rig.support.url, settings: AlloySettings(), host: host,
                      makeTransport: { _ in rig.transports.make() }, autosaveClock: autosave)
        })
        let ws = try #require(rig.workspace)
        await ws.open("a.swift")
        _ = try #require(ws.document("a.swift")).buffer.replace(0..<0, with: "// discard me\n")
        try rig.killLink()
        await rig.until("offline") { ws.remoteAvailability != .online }
        var replies: [Bool] = []
        _ = rig.launcher.shutdownRequested { replies.append($0) }
        await rig.until("prompt") { rig.launcher.unsavedPrompt != nil }
        #expect(rig.launcher.unsavedPrompt?.title == "1 unsaved change can't be saved to \(rig.alias) right now.")
        rig.launcher.answerUnsavedPrompt(.discard)
        await rig.until("closed") { replies == [true] }
        #expect(RemoteE2EFixtures.read(rig.project.file("a.swift")) == "let a = 1\n")
        await rig.close()
    }

    /// An online window whose saves reach the server closes as before: no prompt.
    @Test func closingAnOnlineWindowSavesWithoutAsking() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let ws = try #require(rig.workspace)
        await ws.open("a.swift")
        _ = try #require(ws.document("a.swift")).buffer.replace(0..<0, with: "// saved on close\n")
        var replies: [Bool] = []
        _ = rig.launcher.shutdownRequested { replies.append($0) }
        await rig.until("closed") { replies == [true] }
        #expect(rig.launcher.unsavedPrompt == nil)
        #expect(RemoteE2EFixtures.read(rig.project.file("a.swift")) == "// saved on close\nlet a = 1\n")
        await rig.close()
    }

    // MARK: Offline on a live link

    /// A save that times out on a live link (the link stays up) turns the window offline by itself; it pings the host, which
    /// answers, and comes back online on its own: the same link, no reconnect, and the edit saved. Retry now in a connected,
    /// owned window runs the same ping.
    @Test func saveTimingOutOnALiveLinkComesBackOnline() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        let autosave = ManualClock()
        try await rig.open(make: { host in
            Workspace(projectRoot: rig.root, appSupport: rig.support.url, settings: AlloySettings(), host: host,
                      makeTransport: { _ in rig.transports.make() }, autosaveClock: autosave)
        })
        let ws = try #require(rig.workspace)
        let host = try #require(rig.connection.host)
        let link = rig.ssh.lastSSHPID
        await ws.open("a.swift")
        let a = try #require(ws.document("a.swift"))
        _ = a.buffer.replace(0..<0, with: "// typed\n")
        let seen = AvailabilityLog(ws)
        host.failNextReplaces(1)
        await #expect(throws: HostUnavailable.self) { try await ws.save("a.swift") }
        await rig.until("online again") { ws.remoteAvailability == .online && rig.remote.probesFinished == 1 }
        #expect(seen.all == [.offline(reason: Workspace.reconnectingReason(to: rig.alias)), .online], "offline by itself, then back")
        #expect(rig.connection.state == .connected)
        await rig.until("saved") {
            autosave.advance(by: 1.1)
            return RemoteE2EFixtures.read(rig.project.file("a.swift")) == "// typed\nlet a = 1\n" && !a.isDirty
        }
        #expect(rig.connection.state == .connected && rig.connection.failedAttempts == 0)
        #expect(rig.ssh.lastSSHPID == link, "the same link: no reconnect")
        // Retry now while connected and owned: one more ping, and the window stays online.
        rig.remote.perform(.retryNow)
        await rig.until("pinged") { rig.remote.probesFinished == 2 }
        #expect(ws.remoteAvailability == .online)
        await rig.close()
    }

    /// The same, with a daemon that doesn't answer (stopped): the ping goes unanswered, the link closes and the normal
    /// reconnect brings the window back once the daemon runs again.
    @Test func offlineOnALinkWhoseHostDoesNotAnswerReconnects() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        let autosave = ManualClock()
        try await rig.open(make: { host in
            Workspace(projectRoot: rig.root, appSupport: rig.support.url, settings: AlloySettings(), host: host,
                      makeTransport: { _ in rig.transports.make() }, autosaveClock: autosave)
        })
        let ws = try #require(rig.workspace)
        let host = try #require(rig.connection.host)
        let daemon = try #require(rig.ssh.daemonPID)
        await ws.open("a.swift")
        let a = try #require(ws.document("a.swift"))
        _ = a.buffer.replace(0..<0, with: "// typed\n")
        // The daemon this rig started stalls; it runs again before the test ends whatever happens.
        #expect(kill(daemon, SIGSTOP) == 0)
        var stopped = true
        defer { if stopped { kill(daemon, SIGCONT) } }
        host.failNextReplaces(1)
        await #expect(throws: HostUnavailable.self) { try await ws.save("a.swift") }
        #expect(ws.remoteAvailability != .online)
        await rig.until("link closed") { rig.connection.state != .connected && rig.remote.probesFinished == 1 }
        kill(daemon, SIGCONT)
        stopped = false
        await rig.until("online again") { rig.connection.state == .connected && ws.remoteAvailability == .online }
        await rig.until("saved") {
            autosave.advance(by: 1.1)
            return RemoteE2EFixtures.read(rig.project.file("a.swift")) == "// typed\nlet a = 1\n" && !a.isDirty
        }
        await rig.close()
    }

    // MARK: Reopen here

    /// The other Mac writes ledger and session entries while it has the project; "Reopen here" loads the store again before
    /// this Mac persists, so both Macs' entries survive.
    @Test func reopenHereKeepsTheOtherMacsStoreEntries() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try "let b = 1\n".write(to: rig.project.file("b.swift"), atomically: true, encoding: .utf8)
        let autosave = ManualClock()
        try await rig.open(make: { host in
            Workspace(projectRoot: rig.root, appSupport: rig.support.url, settings: AlloySettings(), host: host,
                      makeTransport: { _ in rig.transports.make() }, autosaveClock: autosave)
        })
        let ws = try #require(rig.workspace)
        // This Mac's entries: an edit of a.swift, and a session record.
        await ws.open("a.swift")
        let a = try #require(ws.document("a.swift"))
        _ = a.buffer.replace(0..<0, with: "// mine\n")
        try await ws.save("a.swift")
        let mine = UUID()
        ws.records.append(SessionRecord(id: mine, name: "Mine", colorIndex: 0, hasConversation: false))
        ws.persistSessions()
        await RemoteE2EFixtures.drain(ws, autosave)

        // The other Mac takes the project, loads the store, edits b.swift and adds a session.
        let target = try SSHTarget(rig.alias)
        let otherLink = try await rig.ssh.open(target, name: "Other Mac")
        let otherHost = RemoteHost(target: target, link: otherLink)
        _ = try await otherHost.attach(root: rig.root)
        await rig.until("taken over") { ws.remoteAvailability == .takenOver(by: "Other Mac") }
        let otherSupport = TempDir("u2-other-support")
        let otherClock = ManualClock()
        let other = Workspace(projectRoot: rig.root, appSupport: otherSupport.url, settings: AlloySettings(), host: otherHost,
                              makeTransport: { _ in rig.transports.make() }, autosaveClock: otherClock)
        await other.restore()
        await other.open("b.swift")
        _ = try #require(other.document("b.swift")).buffer.replace(0..<0, with: "// theirs\n")
        try await other.save("b.swift")
        let theirs = UUID()
        other.records.append(SessionRecord(id: theirs, name: "Theirs", colorIndex: 1, hasConversation: false))
        other.persistSessions()
        await RemoteE2EFixtures.drain(other, otherClock)
        await other.stopAll()
        let store = ws.storeDirectory
        let ledgerFile = URL(fileURLWithPath: store.appendingHostPath("ledger.json").path)
        let sessionsFile = URL(fileURLWithPath: store.appendingHostPath("sessions.json").path)
        func ledger() throws -> ProjectLedger { try JSONDecoder().decode(ProjectLedger.self, from: Data(contentsOf: ledgerFile)) }
        func sessionIDs() throws -> Set<UUID> {
            Set(try JSONDecoder().decode([SessionRecord].self, from: Data(contentsOf: sessionsFile)).map(\.id))
        }
        #expect(try ledger().files["b.swift"]?.edits.count == 1)
        #expect(try sessionIDs() == [mine, theirs])

        // Reopen here, then this Mac persists: an edit and its sessions.
        await rig.remote.reopenHere()
        #expect(ws.remoteAvailability == .online)
        await rig.until("store loaded again") { ws.loaded && !ws.remoteState.suspended }
        _ = a.buffer.replace(0..<0, with: "// mine again\n")
        try await ws.save("a.swift")
        ws.persistSessions()
        await RemoteE2EFixtures.drain(ws, autosave)

        let after = try ledger()
        #expect(after.files["b.swift"]?.edits.count == 1, "the other Mac's edit survives")
        #expect(after.files["a.swift"]?.edits.count == 2, "this Mac's edits, once each")
        #expect(Set(after.files["a.swift"]?.edits.map(\.id) ?? []).count == 2)
        #expect(after.files["a.swift"]?.text.text == "// mine again\n// mine\nlet a = 1\n")
        #expect(try sessionIDs() == [mine, theirs], "both Macs' sessions survive")
        #expect(ws.session(theirs) != nil, "the other Mac's session shows here too")
        await otherLink.close()
        await rig.close()
    }
}

/// Every availability a workspace takes, in order, as an observer of `remoteAvailability` sees it.
@MainActor
final class AvailabilityLog {
    private(set) var all: [RemoteAvailability] = []
    private let workspace: Workspace

    init(_ workspace: Workspace) {
        self.workspace = workspace
        follow()
    }

    private func follow() {
        withObservationTracking { _ = workspace.remoteAvailability } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                all.append(workspace.remoteAvailability)
                follow()
            }
        }
    }
}
