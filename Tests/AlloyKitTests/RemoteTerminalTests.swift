@testable import AlloyCore
@testable import AlloyKit
@testable import AlloyRemote
import AlloyTerminal
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITerminal
import MetalUITesting
import Testing

/// Terminals in a remote window: the shells run in the daemon on the server, a closed window or a quit only lets go of them,
/// and a window opened later (here or on another Mac) gets them back. The real daemon through the fake ssh; no shell ever
/// starts on this Mac.
@MainActor
@Suite(.serialized) struct RemoteTerminalTests {
    /// The rows of a pane's emulator, joined.
    private func screen(_ store: TerminalPanelStore, _ pane: UUID) async -> String {
        guard let session = store.manager?.session(for: pane) else { return "" }
        return await session.withEmulator { e in (e.firstRow..<(e.firstRow + 600)).compactMap { e.rowText($0) }.joined(separator: "\n") }
    }

    private func waitForScreen(_ rig: RemoteWindowRig, _ store: TerminalPanelStore, _ pane: UUID, _ what: String,
                               _ condition: (String) -> Bool) async -> String {
        var text = ""
        for _ in 0..<600 {
            text = await screen(store, pane)
            if condition(text) { return text }
            rig.tick(1)
            try? await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("timed out waiting for \(what); screen: \(text)")
        return text
    }

    /// The window's terminal, shown: its store and the focused pane.
    private func showTerminal(_ rig: RemoteWindowRig) throws -> (TerminalPanelStore, UUID) {
        rig.workspace.setMode(.code)
        rig.tick()
        if !rig.workspace.terminalLayout.visible { rig.workspace.toggleTerminal() }
        rig.tick()
        let store = try #require(rig.workspace.terminalHooksOwner as? TerminalPanelStore)
        let pane = try #require(rig.workspace.terminalLayout.active?.focusedPane)
        return (store, pane)
    }

    private func number(after marker: String, in text: String) -> Int32? {
        guard let range = text.range(of: marker, options: .backwards) else { return nil }
        let digits = text[range.upperBound...].prefix { $0.isNumber }
        return Int32(digits)
    }

    private func gone(_ pid: Int32) -> Bool { kill(pid, 0) != 0 }

    private func waitUntil(_ seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }

    @Test func remoteTerminalRunsOnTheServer() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        let (store, pane) = try showTerminal(rig)
        #expect(store.refusal == nil)
        let manager = try #require(store.manager)
        await rig.until("session") { manager.session(for: pane) != nil }
        manager.write(pane, Array("echo HOME=$(basename $HOME)= MARK=$$=\n".utf8))
        let text = await waitForScreen(rig, store, pane, "echo output") { $0.contains("HOME=u2-fakessh-home") && self.number(after: "MARK=", in: $0) != nil }
        // The server user's home (the daemon's), not this Mac's.
        #expect(text.contains("HOME=\(rig.ssh.fakeHome.url.lastPathComponent)="))
        #expect(!text.contains("HOME=\((NSHomeDirectory() as NSString).lastPathComponent)="))
        // The request the manager made carried the server's login shell and no environment of this Mac's.
        let request = try #require(store.remoteTracker?.lastRequest)
        #expect(request.env["SHELL"] == rig.remote.connection.host?.loginShell)
        #expect(request.env.keys.allSatisfy { ["SHELL", "TERM", "COLORTERM", "LANG"].contains($0) }, Comment(rawValue: "\(request.env.keys.sorted())"))
        #expect(request.cwd == rig.project.url.path)
        #expect(rig.spawner.inner.requests.isEmpty)
        let pid = try #require(number(after: "MARK=", in: text))
        #expect(pid > 0 && !gone(pid))
        await rig.close()
    }

    /// A remote shell starts after the host answered, so the command's focus request comes before the terminal view exists.
    /// The new terminal still takes the keyboard once it does, from the palette and from the strip's "+". Scripted ptys.
    @Test func aNewRemoteTerminalTakesTheKeyboardOnceItExists() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        let ptys = ScriptedPtySpawner()
        try await rig.open(terminalSpawner: ptys)
        rig.workspace.setMode(.code)
        rig.tick()
        let store = try #require(rig.workspace.terminalHooksOwner as? TerminalPanelStore)
        func typed(_ text: String, into index: Int) async {
            await rig.until("focus") { store.hasFocus }
            rig.window.typeText(text)
            await rig.until("\(text) at the pty") { String(decoding: ptys.spawned[index].written, as: UTF8.self).contains(text) }
        }
        // The usual state: a file is open and its editor has the keyboard when the palette opens.
        await rig.workspace.open("a.swift")
        rig.tick()
        rig.workspace.pendingEditorFocus = .group(rig.workspace.codeLayout.focusedGroupID)
        await rig.until("editor focus") { rig.workspace.focusedCodePane != nil }
        rig.window.typeKey("p", modifierFlags: [.command, .shift])
        await rig.until("palette") { rig.exists("command-palette-field") }
        rig.window.typeText("View: New Terminal")
        rig.tick()
        rig.window.typeKey(.return)
        await rig.until("first shell") { ptys.spawned.count == 1 }
        await typed("ls", into: 0)
        // "+" with the keyboard in the editor: the new tab's terminal takes it.
        rig.workspace.pendingEditorFocus = .group(rig.workspace.codeLayout.focusedGroupID)
        await rig.until("editor focus") { rig.workspace.focusedCodePane != nil && !store.hasFocus }
        try rig.click("terminal-new")
        await rig.until("second shell") { ptys.spawned.count == 2 }
        await typed("pwd", into: 1)
        await rig.close()
    }

    /// The user went to the editor while the remote shell was starting: the terminal does not take the keyboard back.
    @Test func aStartingRemoteTerminalDoesNotStealTheKeyboardFromTheEditor() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        let ptys = ScriptedPtySpawner()
        try await rig.open(terminalSpawner: ptys)
        rig.workspace.setMode(.code)
        await rig.workspace.open("a.swift")
        rig.tick()
        let store = try #require(rig.workspace.terminalHooksOwner as? TerminalPanelStore)
        rig.workspace.newTerminalTab()
        // No await: the shell cannot have started yet.
        #expect(ptys.spawned.isEmpty)
        rig.workspace.pendingEditorFocus = .group(rig.workspace.codeLayout.focusedGroupID)
        rig.tick()
        #expect(rig.workspace.focusedCodePane != nil)
        await rig.until("shell") { ptys.spawned.count == 1 }
        rig.tick(6)
        #expect(!store.hasFocus)
        #expect(rig.workspace.focusedCodePane != nil)
        await rig.close()
    }

    /// Any other field counts too: what is typed there never reaches the remote shell.
    @Test func aStartingRemoteTerminalLeavesTheKeyboardInQuickOpen() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        let ptys = ScriptedPtySpawner()
        try await rig.open(terminalSpawner: ptys)
        rig.workspace.setMode(.code)
        await rig.workspace.open("a.swift")
        rig.tick()
        let store = try #require(rig.workspace.terminalHooksOwner as? TerminalPanelStore)
        rig.workspace.newTerminalTab()
        // No await until the field has the keyboard, so the shell cannot have started.
        rig.window.typeKey("p", modifierFlags: .command)
        rig.tick()
        #expect(ptys.spawned.isEmpty && rig.exists("quick-open-field"))
        await rig.until("shell") { ptys.spawned.count == 1 }
        rig.tick(6)
        #expect(!store.hasFocus)
        rig.window.typeText("zz")
        rig.tick()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(ptys.spawned[0].written.isEmpty)
        #expect(rig.exists("quick-open-field"))
        await rig.close()
    }

    @Test func quitDetachesAndReopenReattachesTheSameShell() async throws { try await quitAndReopen(storeFirst: false) }

    /// `main.swift` adopts the window (building its store) before `restore()`: the store learns of the restore from the workspace.
    @Test func quitAndReopenWithTheStoreBuiltBeforeRestore() async throws { try await quitAndReopen(storeFirst: true) }

    private func quitAndReopen(storeFirst: Bool) async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true, storeFirst: storeFirst)
        var (store, pane) = try showTerminal(rig)
        var manager = try #require(store.manager)
        await rig.until("session") { manager.session(for: pane) != nil }
        manager.write(pane, Array("sleep 1000 & echo SLEEP=$!= SHELL=$$=\n".utf8))
        var text = await waitForScreen(rig, store, pane, "pids") { self.number(after: "SLEEP=", in: $0) != nil && self.number(after: "SHELL=", in: $0) != nil }
        let sleeper = try #require(number(after: "SLEEP=", in: text))
        let shell = try #require(number(after: "SHELL=", in: text))
        defer { kill(sleeper, SIGKILL); kill(shell, SIGKILL) }
        // Quit: the window lets go; the shell and its job keep running on the server.
        await rig.closeWindow()
        #expect(!gone(shell) && !gone(sleeper))
        // Open again: the saved layout names the same pane, and it attaches to the same shell, with its history replayed.
        try await rig.reopen(storeFirst: storeFirst)
        (store, pane) = try showTerminal(rig)
        manager = try #require(store.manager)
        await rig.until("session again") { manager.session(for: pane) != nil }
        text = await waitForScreen(rig, store, pane, "replayed history") { $0.contains("SLEEP=\(sleeper)=") }
        manager.write(pane, Array("echo AGAIN=$$=\n".utf8))
        text = await waitForScreen(rig, store, pane, "same shell") { $0.contains("AGAIN=\(shell)=") }
        #expect(text.contains("AGAIN=\(shell)="))
        // The history was replayed once, not twice.
        #expect(text.components(separatedBy: "SLEEP=\(sleeper)=").count == 2)
        await rig.close()
    }

    /// U1: a reopened window replays the pty's whole scrollback ring, not only what the old window had not acknowledged. 400 lines
    /// are far past the client's ack interval (256 items), so an ack that freed the ring would leave only a tail.
    @Test func reopenReplaysTheWholeScrollbackNotTheUnacknowledgedTail() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        var (store, pane) = try showTerminal(rig)
        var manager = try #require(store.manager)
        await rig.until("session") { manager.session(for: pane) != nil }
        manager.write(pane, Array("echo SHELL=$$=; echo L1-FIRST; i=0; while [ $i -lt 400 ]; do i=$((i+1)); echo row-$i; done; echo LAST-$((6*7))\n".utf8))
        var text = await waitForScreen(rig, store, pane, "all rows") { $0.contains("LAST-42") }
        let shell = try #require(number(after: "SHELL=", in: text))
        defer { kill(shell, SIGKILL) }
        await rig.closeWindow()
        try await rig.reopen()
        (store, pane) = try showTerminal(rig)
        manager = try #require(store.manager)
        await rig.until("session again") { manager.session(for: pane) != nil }
        text = await waitForScreen(rig, store, pane, "replayed scrollback") { $0.contains("LAST-42") }
        #expect(text.contains("L1-FIRST"), "the reopened pane lost the start of its scrollback")
        #expect(!text.contains(remotePtyTrimmedNote))
        await rig.close()
    }

    @Test func closingAPaneKillsItsShell() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        let (store, pane) = try showTerminal(rig)
        let manager = try #require(store.manager)
        await rig.until("session") { manager.session(for: pane) != nil }
        manager.write(pane, Array("echo SHELL=$$=\n".utf8))
        let text = await waitForScreen(rig, store, pane, "pid") { self.number(after: "SHELL=", in: $0) != nil }
        let shell = try #require(number(after: "SHELL=", in: text))
        defer { kill(shell, SIGKILL) }
        #expect(!gone(shell))
        store.closeTab(try #require(rig.workspace.terminalLayout.active).id)
        #expect(await waitUntil { gone(shell) }, "the shell is gone")
        await rig.close()
    }

    /// U2: a pane closed while the link is down for longer than the signal's retries still ends its shell: the close does not wait for
    /// a shell it cannot reach, the kill stays pending, and it is done when the link is back (not left to come back as an adopted tab).
    @Test func aPaneClosedWhileTheLinkIsDownIsKilledAfterTheReconnect() async throws {
        RemotePtyHandle.signalPause = .milliseconds(20)
        defer { RemotePtyHandle.signalPause = .milliseconds(500) }
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        let (store, pane) = try showTerminal(rig)
        let manager = try #require(store.manager)
        await rig.until("session") { manager.session(for: pane) != nil }
        manager.write(pane, Array("echo SHELL=$$=\n".utf8))
        let text = await waitForScreen(rig, store, pane, "pid") { self.number(after: "SHELL=", in: $0) != nil }
        let shell = try #require(number(after: "SHELL=", in: text))
        defer { kill(shell, SIGKILL) }
        try rig.killLink()
        await rig.until("backing off") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        let exhaustedBefore = RemotePtyHandle.exhaustedSignals
        store.closeTab(try #require(rig.workspace.terminalLayout.active).id)
        await rig.until("the kill is pending") { !rig.workspace.terminalPendingKills.isEmpty }
        await rig.until("the retries ran out") { RemotePtyHandle.exhaustedSignals > exhaustedBefore }
        #expect(!gone(shell), "the shell cannot have been reached yet")
        rig.clock.advance(by: 60)
        await rig.until("reconnected") { rig.connection.state == .connected }
        #expect(await waitUntil { gone(shell) }, "the shell outlived its closed pane")
        #expect(await waitUntil { rig.workspace.terminalPendingKills.isEmpty })
        #expect(!rig.workspace.terminalLayout.tabs.contains { $0.tree.paneIDs.contains(pane) })
        await rig.close()
    }

    /// U2: the pending kill is saved with the window, so a window that quit before the link came back kills the shell at its next open
    /// instead of adopting it as a tab.
    @Test func aPendingKillSurvivesTheWindowAndTheNextOpenKillsInsteadOfAdopting() async throws {
        RemotePtyHandle.signalPause = .milliseconds(20)
        defer { RemotePtyHandle.signalPause = .milliseconds(500) }
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        let (store, pane) = try showTerminal(rig)
        let manager = try #require(store.manager)
        await rig.until("session") { manager.session(for: pane) != nil }
        manager.write(pane, Array("echo SHELL=$$=\n".utf8))
        let text = await waitForScreen(rig, store, pane, "pid") { self.number(after: "SHELL=", in: $0) != nil }
        let shell = try #require(number(after: "SHELL=", in: text))
        defer { kill(shell, SIGKILL) }
        try rig.killLink()
        await rig.until("backing off") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        let exhaustedBefore = RemotePtyHandle.exhaustedSignals
        store.closeTab(try #require(rig.workspace.terminalLayout.active).id)
        await rig.until("the kill is pending") { !rig.workspace.terminalPendingKills.isEmpty }
        await rig.until("the retries ran out") { RemotePtyHandle.exhaustedSignals > exhaustedBefore }
        await rig.closeWindow()
        #expect(!gone(shell))
        let saved = rig.workspace.terminalPendingKills
        #expect(saved.count == 1, "the pending kill must be in the saved window state")
        try await rig.reopen()
        #expect(await waitUntil { gone(shell) }, "the next open adopted the shell instead of killing it")
        #expect(!rig.workspace.terminalLayout.tabs.contains { $0.tree.paneIDs.contains(pane) }, "the closed pane came back as a tab")
        #expect(await waitUntil { rig.workspace.terminalPendingKills.isEmpty })
        await rig.close()
    }

    @Test func closingAnUnattachedPaneKillsItsShell() async throws {
        // A pane in another tab that this window never spawned: the server runs its shell all the same (it was adopted).
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let host = try #require(rig.remote.connection.host)
        let paneID = UUID()
        let started = try await host.ptyStart(HostRPC.PtyStartParams(
            root: rig.project.url.path, paneID: paneID, executable: "/bin/sh", argv: ["-sh"], cwd: rig.project.url.path,
            envOverrides: [:], cols: 80, rows: 24, scrollbackLines: 1000))
        defer { kill(started.processID, SIGKILL) }
        await rig.closeWindow()
        try await rig.reopen()
        await rig.until("adopted") { rig.workspace.terminalLayout.tabs.contains { $0.tree.paneIDs.contains(paneID) } }
        let store = try #require(rig.workspace.terminalHooksOwner as? TerminalPanelStore)
        let tab = try #require(rig.workspace.terminalLayout.tabs.first { $0.tree.paneIDs.contains(paneID) })
        // Never shown, so never attached: closing the tab still ends the shell.
        #expect(store.manager?.session(for: paneID) == nil)
        store.closeTab(tab.id)
        #expect(await waitUntil { gone(started.processID) }, "the shell is gone")
        await rig.close()
    }

    @Test func linkDropShowsBannerThenResumesOutput() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        let (store, pane) = try showTerminal(rig)
        let manager = try #require(store.manager)
        await rig.until("session") { manager.session(for: pane) != nil }
        manager.write(pane, Array("echo BEFORE-$((1+1))\n".utf8))
        _ = await waitForScreen(rig, store, pane, "first output") { $0.contains("BEFORE-2") }
        // A command that prints while the link is down. The link is cut only once the shell is running the line (its first output is
        // on the screen): a fixed sleep lost the line under load, and the typed line's echo is redrawn by the line editor.
        manager.write(pane, Array("echo GOT-$((1+2)); sleep 2; echo DURING-$((2+2))\n".utf8))
        _ = await waitForScreen(rig, store, pane, "the running line") { $0.contains("GOT-3") }
        try rig.killLink()
        await rig.until("backing off") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        #expect(rig.label("remote-banner-text") == "Reconnecting to \(rig.alias)\u{2026}")
        try rig.click("remote-banner-action")
        await rig.until("reconnected") { rig.connection.state == .connected && rig.workspace.remoteAvailability == .online }
        // What the shell printed meanwhile arrives, once, and the terminal takes input again.
        var text = await waitForScreen(rig, store, pane, "output after the drop") { $0.contains("DURING-4") }
        manager.write(pane, Array("echo AFTER-$((3+3))\n".utf8))
        text = await waitForScreen(rig, store, pane, "input after the drop") { $0.contains("AFTER-6") }
        #expect(text.components(separatedBy: "DURING-4").count == 2)  // once: the replay after the drop repeats nothing
        await rig.close()
    }

    @Test func ringGapShowsTrimmedNote() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let host = try #require(rig.remote.connection.host)
        let tracker = RemotePtyTracker()
        // A 100-line scrollback gives the ring its 64 KiB floor; the shell prints well past it.
        let spawner = RemotePtySpawner(host: host, root: rig.workspace.projectRoot, paneID: { UUID(uuidString: "11111111-1111-1111-1111-111111111111")! },
                                       scrollbackLines: { 100 }, tracker: tracker)
        let request = PtySpawnRequest(executable: "/bin/sh", argv: ["-sh"], env: ["TERM": "dumb"], cwd: rig.project.url.path,
                                      size: TerminalSize(cols: 80, rows: 24))
        let first = try spawner.spawn(request)
        defer { first.signalGroup(.kill) }
        first.write(Array("seq 1 40000; echo DONE-$((7*6))\n".utf8))
        let firstBytes = Collector(first)
        #expect(await waitUntil(20) { firstBytes.contains("DONE-42") })
        let id = try #require(await host.ptyListPaneInfo(root: rig.workspace.projectRoot))
        first.close()
        // Another handle on the same shell: the ring no longer reaches back to the start.
        tracker.record([id])
        let second = try spawner.spawn(request)
        let secondBytes = Collector(second)
        #expect(await waitUntil { secondBytes.contains("DONE-42") }, Comment(rawValue: "got \(secondBytes.count) bytes, prefix \(secondBytes.prefix.map { String($0, radix: 16) })"))
        // The note comes first, ahead of everything the ring still held.
        #expect(secondBytes.prefix.starts(with: Array(remotePtyTrimmedNote.utf8)))
        #expect(secondBytes.count <= RemotePtyHandle.bufferCap)
        second.signalGroup(.kill)
        await rig.close()
    }

    /// B19: signals queue once per kind: a burst of the same signal (a held key, a retry loop) is one waiting request, so the sender's queue
    /// cannot grow with the number of calls.
    @Test func repeatedSignalsOfOneKindQueueOnce() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let host = try #require(rig.remote.connection.host)
        let spawner = RemotePtySpawner(host: host, root: rig.workspace.projectRoot, paneID: { UUID() }, scrollbackLines: { 100 })
        let request = PtySpawnRequest(executable: "/bin/sh", argv: ["-sh"], env: ["TERM": "dumb"], cwd: rig.project.url.path,
                                      size: TerminalSize(cols: 80, rows: 24))
        let handle = try spawner.spawn(request)
        let remote = try #require(handle as? RemotePtyHandle)
        defer { handle.signalGroup(.kill) }
        // The sender is held up (the shell is still being started, then each signal is a round trip): a burst of 500 interrupts and
        // some terminates is at most one of each waiting, whatever the sender has taken meanwhile.
        for _ in 0 ..< 500 { handle.signalGroup(.interrupt) }
        for _ in 0 ..< 500 { handle.signalGroup(.terminate) }
        #expect(remote.queuedSignals <= 2, "\(remote.queuedSignals) signals waiting after 1000 calls")
        await rig.close()
    }

    /// Line 137: input over the handle's cap (a paste that cannot be queued) is dropped, and the window is told of each such write, not silently.
    @Test func eachWriteOverTheCapIsReported() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let host = try #require(rig.remote.connection.host)
        let tracker = RemotePtyTracker()
        let told = Completions()
        tracker.observeDroppedInput { told.record(1) }
        let spawner = RemotePtySpawner(host: host, root: rig.workspace.projectRoot, paneID: { UUID() }, scrollbackLines: { 100 }, tracker: tracker)
        let request = PtySpawnRequest(executable: "/bin/sh", argv: ["-sh"], env: ["TERM": "dumb"], cwd: rig.project.url.path,
                                      size: TerminalSize(cols: 80, rows: 24))
        let handle = try spawner.spawn(request)
        defer { handle.signalGroup(.kill) }
        let big = [UInt8](repeating: 0x61, count: RemotePtyHandle.inputCap + 1)
        handle.write(big)
        handle.write(big)  // nothing was sent in between: this paste is reported too
        #expect(await waitUntil { told.all.count >= 2 })
        #expect(told.all.count == 2, "told \(told.all.count) times for two oversized writes")
        await rig.close()
    }

    /// The exit status of `h` within `seconds`, nil if no answer came: whichever of the waiter and the timer answers first resumes the
    /// caller, and the waiter task is left detached, so a waiter parked forever fails the test instead of hanging it.
    private func exitStatus(of h: RemotePtyHandle, within seconds: Double) async -> PseudoTerminal.ExitStatus? {
        final class First: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func take() -> Bool { lock.withLock { let was = done; done = true; return !was } }
        }
        let first = First()
        return await withCheckedContinuation { (c: CheckedContinuation<PseudoTerminal.ExitStatus?, Never>) in
            Task.detached { let status = await h.exitStatus; if first.take() { c.resume(returning: status) } }
            Task.detached { try? await Task.sleep(for: .seconds(seconds)); if first.take() { c.resume(returning: nil) } }
        }
    }

    /// Line 137: closing (detaching) a handle releases whoever waits for its exit status with a hang-up, not with a clean exit it never saw.
    /// The shell is running when it is closed (the test waits for its process id: no exit is known before the close), and a later failure
    /// of the start (`fail`, which says 127) cannot replace the hang-up.
    @Test func detachingReleasesExitWaitersWithAHangupNotACleanExit() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let h = try handle(rig)
        #expect(await waitUntil(20) { h.processID != 0 }, "the shell never started")
        let before = Task { await h.exitStatus }
        h.close()
        #expect(await before.value == .signaled(1))
        // A start failure that lands after the close does not turn it into a 127.
        h.fail("the start failed after the close")
        // A waiter that comes after the close is released at once too, never parked.
        let late = await exitStatus(of: h, within: 5)
        #expect(late == .signaled(1), "a waiter registered after close() got \(String(describing: late))")
        h.signalGroup(.kill)
        await rig.close()
    }

    @Test func aHandleNeverBuffersPastItsCap() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let host = try #require(rig.remote.connection.host)
        let spawner = RemotePtySpawner(host: host, root: rig.workspace.projectRoot, paneID: { UUID() }, scrollbackLines: { 100_000 })
        let request = PtySpawnRequest(executable: "/bin/sh", argv: ["-sh"], env: ["TERM": "dumb"], cwd: rig.project.url.path,
                                      size: TerminalSize(cols: 80, rows: 24))
        let handle = try spawner.spawn(request)
        defer { handle.signalGroup(.kill) }
        // 6 MiB of output with nobody reading: the handle holds at most its cap and the rest waits on the stream.
        handle.write(Array("head -c 6000000 /dev/zero | tr '\\0' 'Q'; echo END-$((8*8))\n".utf8))
        let buffered = try #require(handle as? RemotePtyHandle)
        try await Task.sleep(for: .seconds(2))
        #expect(await waitUntil(20) { buffered.bufferedBytes >= RemotePtyHandle.bufferCap - (128 << 10) })
        try await Task.sleep(for: .milliseconds(500))
        #expect(buffered.bufferedBytes <= RemotePtyHandle.bufferCap)
        // Draining lets the rest through, in order, with nothing dropped.
        let collected = Collector(handle)
        #expect(await waitUntil(30) { collected.contains("END-64") })
        // Every byte of the 6,000,000 arrived, in one unbroken run.
        #expect(collected.longestRun(of: UInt8(ascii: "Q")) == 6_000_000)
        await rig.close()
    }

    /// A recorder of completion order.
    private final class Completions: @unchecked Sendable {
        private let lock = NSLock()
        private var order: [Int] = []
        func record(_ i: Int) { lock.withLock { order.append(i) } }
        var all: [Int] { lock.withLock { order } }
    }

    private func handle(_ rig: RemoteWindowRig, existing: HostRPC.PtyInfo? = nil) throws -> RemotePtyHandle {
        let host = try #require(rig.remote.connection.host)
        let request = PtySpawnRequest(executable: "/bin/sh", argv: ["-sh"], env: ["TERM": "dumb"], cwd: rig.project.url.path,
                                      size: TerminalSize(cols: 80, rows: 24))
        return RemotePtyHandle(host: host, root: rig.workspace.projectRoot, paneID: UUID(), request: request, scrollbackLines: 1000, existing: existing)
    }

    @Test func aWriteCompletionIsRunOnceWhenTheHandleClosesBeforeTheSend() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let done = Completions()
        let h = try handle(rig)
        h.write(Array("x".utf8)) { done.record(0) }
        h.write(Array("y".utf8)) { done.record(1) }
        h.close()  // before the shell started or the stream attached: nothing was sent
        h.write(Array("z".utf8)) { done.record(2) }  // after the close: completes at once, behind the others
        #expect(await waitUntil { done.all.count == 3 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(done.all == [0, 1, 2], "each exactly once, in order: \(done.all)")
        await rig.close()
    }

    @Test func aWriteCompletionRunsWhenTheAttachFails() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let done = Completions()
        // A pty the daemon never had: the attach fails and the handle reports the shell gone.
        let ghost = HostRPC.PtyInfo(streamID: UUID(), epoch: 1, paneID: UUID(), processID: 1, running: true)
        let h = try handle(rig, existing: ghost)
        for i in 0 ..< 5 { h.write(Array("x".utf8)) { done.record(i) } }
        #expect(await waitUntil { done.all.count == 5 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(done.all == [0, 1, 2, 3, 4], "\(done.all)")
        h.close()
        await rig.close()
    }

    @Test func writeCompletionsKeepTheirOrderAcrossManyWrites() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let done = Completions()
        let h = try handle(rig)
        let n = 200
        for i in 0 ..< n { h.write(Array("\(i % 10)".utf8)) { done.record(i) } }
        h.write([]) { done.record(n) }  // an empty write completes in turn, not ahead of the others
        // A last empty write is the barrier: its completion runs after every one that could have run twice or late (they share one queue).
        h.write([]) { done.record(n + 1) }
        #expect(await waitUntil(20) { done.all.contains(n + 1) })
        #expect(done.all == Array(0 ... n + 1), "completions out of order or duplicated")
        // The shell is ended while the link is up (not by a defer after the window and its server are gone).
        h.signalGroup(.kill)
        await rig.close()
    }

    @Test func orphanPtyIsAdoptedAsAPane() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let host = try #require(rig.remote.connection.host)
        // Another Mac's shell, and one that ended unseen.
        let orphan = UUID(), finished = UUID()
        let started = try await host.ptyStart(HostRPC.PtyStartParams(
            root: rig.project.url.path, paneID: orphan, executable: "/bin/sh", argv: ["-sh"], cwd: rig.project.url.path,
            envOverrides: [:], cols: 80, rows: 24, scrollbackLines: 1000))
        defer { kill(started.processID, SIGKILL) }
        _ = try await host.ptyStart(HostRPC.PtyStartParams(
            root: rig.project.url.path, paneID: finished, executable: "/bin/sh", argv: ["-c", "exit 3"], cwd: rig.project.url.path,
            envOverrides: [:], cols: 80, rows: 24, scrollbackLines: 1000))
        await rig.closeWindow()
        try await rig.reopen()
        await rig.until("adopted") { rig.workspace.terminalLayout.tabs.contains { $0.tree.paneIDs.contains(orphan) } }
        // One tab, for the running shell; the finished one is acknowledged, not shown. The panel stays as it was (hidden).
        #expect(rig.workspace.terminalLayout.tabs.count == 1)
        #expect(!rig.workspace.terminalLayout.tabs.contains { $0.tree.paneIDs.contains(finished) })
        #expect(!rig.workspace.terminalLayout.visible)
        let (store, pane) = try showTerminal(rig)
        #expect(pane == orphan)
        let manager = try #require(store.manager)
        await rig.until("session") { manager.session(for: pane) != nil }
        manager.write(pane, Array("echo ADOPTED=$$=\n".utf8))
        let text = await waitForScreen(rig, store, pane, "adopted shell") { $0.contains("ADOPTED=\(started.processID)=") }
        #expect(text.contains("ADOPTED=\(started.processID)="))
        // The ended one was acknowledged, so the server forgot it.
        let host2 = try #require(rig.remote.connection.host)
        var listed = try await host2.ptyList(root: rig.workspace.projectRoot)
        for _ in 0..<200 where listed.contains(where: { $0.paneID == finished }) {
            try await Task.sleep(for: .milliseconds(25))
            listed = try await host2.ptyList(root: rig.workspace.projectRoot)
        }
        #expect(!listed.contains { $0.paneID == finished })
        await rig.close()
    }

    @Test func attachingAnOpenStreamReturnsIt() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open()
        let host = try #require(rig.remote.connection.host)
        let started = try await host.ptyStart(HostRPC.PtyStartParams(
            root: rig.project.url.path, paneID: UUID(), executable: "/bin/sh", argv: ["-sh"], cwd: rig.project.url.path,
            envOverrides: [:], cols: 80, rows: 24, scrollbackLines: 1000))
        defer { kill(started.processID, SIGKILL) }
        let first = try await host.attachStream(id: started.streamID, epoch: started.epoch, kind: .pty, root: rig.workspace.projectRoot, after: 0)
        let second = try await host.attachStream(id: started.streamID, epoch: started.epoch, kind: .pty, root: rig.workspace.projectRoot, after: 0)
        #expect(first === second)
        #expect(host.openStreams().count == 1)
        // Concurrent attaches of one id get one object too.
        first.close()
        async let a = host.attachStream(id: started.streamID, epoch: started.epoch, kind: .pty, root: rig.workspace.projectRoot, after: 0)
        async let b = host.attachStream(id: started.streamID, epoch: started.epoch, kind: .pty, root: rig.workspace.projectRoot, after: 0)
        let (ra, rb) = try await (a, b)
        #expect(ra === rb)
        #expect(host.openStreams().count == 1)
        ra.close()
        // Once closed, the id attaches afresh.
        first.close()
        let third = try await host.attachStream(id: started.streamID, epoch: started.epoch, kind: .pty, root: rig.workspace.projectRoot, after: 0)
        #expect(third !== first)
        third.close()
        await rig.close()
    }

    @Test func daemonWithoutPtyRefusesTheTerminal() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(windowless: true)  // no store yet: this one becomes the workspace's hooks owner
        let host = try #require(rig.remote.connection.host)
        #expect(host.features.contains("pty"))
        // The same host as a daemon that does not list "pty" would present it.
        let spawner = RemotePtySpawner(host: host, root: rig.workspace.projectRoot, scrollbackLines: { 1000 }, features: { [] })
        let store = TerminalPanelStore(workspace: rig.workspace, spawner: spawner)
        #expect(rig.workspace.terminalHooksOwner === store)
        #expect(store.refusal == RemoteGating.laterUpdate)
        #expect(store.manager == nil)
        rig.workspace.toggleTerminal()
        try await Task.sleep(for: .milliseconds(200))
        #expect(spawner.tracker.lastRequest == nil)
        #expect(try await host.ptyList(root: rig.workspace.projectRoot).isEmpty)
        await rig.close()
    }

    @Test func aWindowThatStopsWhileTheLinkIsDownLeavesNothingRunning() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(windowless: true)
        let host = try #require(rig.remote.connection.host)
        let ws = try #require(rig.workspace)
        // A shell the restore would adopt, if the listing ever got through.
        let orphan = UUID()
        let started = try await host.ptyStart(HostRPC.PtyStartParams(
            root: rig.project.url.path, paneID: orphan, executable: "/bin/sh", argv: ["-sh"], cwd: rig.project.url.path,
            envOverrides: [:], cols: 80, rows: 24, scrollbackLines: 1000))
        defer { kill(started.processID, SIGKILL) }
        try rig.killLink()
        await rig.until("backing off") { if case .reconnecting = rig.connection.state { rig.clock.sleeping > 0 } else { false } }
        weak var weakStore: TerminalPanelStore?
        var store: TerminalPanelStore? = TerminalPanelStore(
            workspace: ws, spawner: RemotePtySpawner(host: host, root: ws.projectRoot, scrollbackLines: { 1000 }))
        weakStore = store
        try await Task.sleep(for: .milliseconds(300))  // the listing is failing and retrying
        await ws.stopAll()
        let uiStateAtStop = try? Data(contentsOf: ws.uiStateURL)
        // The link comes back; the stopped window adopts nothing.
        rig.clock.advance(by: 60)
        await rig.until("reconnected") { rig.connection.state == .connected }
        try await Task.sleep(for: .seconds(2))
        #expect(ws.terminalLayout.tabs.isEmpty)
        #expect((try? Data(contentsOf: ws.uiStateURL)) == uiStateAtStop, "no ui-state write after the stop")
        // And nothing keeps the store alive.
        store = nil
        try await Task.sleep(for: .seconds(1))
        #expect(weakStore == nil)
        await rig.close()
    }

    @Test func localTerminalsUnchanged() async throws {
        let local = Rig()
        let store = TerminalPanelStore.forWindow(workspace: local.workspace)
        #expect(store.remoteTracker == nil)
        #expect(store.refusal == nil)
        #expect(store.manager != nil)
        // A local store with a scripted spawner ends its shells at stop, by signalling them, exactly as before.
        let scripted = ScriptedPtySpawner()
        let scriptedRig = Rig()
        let scriptedStore = TerminalPanelStore(workspace: scriptedRig.workspace, spawner: scripted, environment: ["SHELL": "/bin/sh"],
                                               graceBeforeKill: .milliseconds(100))
        scriptedRig.workspace.toggleTerminal()
        #expect(scripted.spawned.count == 1)
        #expect(scriptedStore.remoteTracker == nil)
        let pty = scripted.spawned[0]
        await scriptedRig.workspace.stopAll()
        #expect(pty.signals.contains(.hangup))
        #expect(pty.closed)
    }
}

/// Reads a handle the way a session does: on a queue, whenever it says it is readable.
private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private let queue = DispatchQueue(label: "collector")
    private let handle: any PtyHandle
    init(_ handle: any PtyHandle) {
        self.handle = handle
        handle.onReadable(queue: queue) { [weak self] in self?.drain() }
    }
    private func drain() {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 << 10, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let n = handle.read(into: buffer)
            if n <= 0 { break }
            lock.withLock { bytes.append(contentsOf: UnsafeRawBufferPointer(rebasing: buffer[..<n])) }
        }
    }
    var count: Int { lock.withLock { bytes.count } }
    /// Byte search (Swift's String search treats "\r\n" as one character, and is slow on megabytes).
    func contains(_ needle: String) -> Bool {
        let n = Array(needle.utf8)
        return lock.withLock { bytes.withUnsafeBytes { hay in n.withUnsafeBytes { memmem(hay.baseAddress, hay.count, $0.baseAddress, $0.count) != nil } } }
    }
    /// The longest unbroken run of `byte`.
    func longestRun(of byte: UInt8) -> Int {
        lock.withLock {
            var best = 0, run = 0
            for b in bytes { run = b == byte ? run + 1 : 0; best = max(best, run) }
            return best
        }
    }
    var prefix: [UInt8] { lock.withLock { Array(bytes.prefix(64)) } }
}

extension RemoteHost {
    /// The one pty of `root`, as the daemon lists it.
    fileprivate func ptyListPaneInfo(root: URL) async throws -> HostRPC.PtyInfo? { try await ptyList(root: root).first }
}
