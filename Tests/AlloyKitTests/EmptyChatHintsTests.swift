@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The shortcut list (and the intro line above it) that an empty chat shows in place of "Start a session with ⇧⌘N".
@MainActor
@Suite(.timeLimit(.minutes(2))) struct EmptyChatHintsTests {
    private func has(_ window: TestWindow, _ id: String) -> Bool { (try? window.element(identifier: id)) != nil }
    private func text(_ window: TestWindow, _ id: String) throws -> String {
        let e = try window.element(identifier: id)
        return ([e.label, e.value].compactMap { $0 } + descendants(of: e, in: window).compactMap { $0.value ?? $0.label }).joined(separator: " ")
    }

    @Test func withoutASessionTheIntroAndEveryHintShow() async throws {
        let rig = Rig()
        let window = try alloyWindow(rig.workspace)
        #expect(has(window, "empty-chat-hints"))
        let intro = try text(window, "empty-chat-intro")
        #expect(EmptyChatIntro.lines.contains(intro), "\(intro)")
        #expect(intro == EmptyChatIntro.line(for: rig.workspace.introSeed))
        let expected: [(id: String, title: String, keys: String)] = [
            ("session.new", "New Session", "⇧⌘N"), ("file.open", "Open Folder", "⌘O"), ("go.quickOpen", "Quick Open", "⌘P"),
            ("view.commandPalette", "Command Palette", "⇧⌘P"), ("view.codeMode", "Code Mode", "⌃⌘2"),
            ("file.connect", "Connect to Server", "⌃⌘K"), ("window.new", "New Window", "⌥⌘N"), ("app.settings", "Settings", "⌘,"),
        ]
        for row in expected {
            let t = try text(window, "hint-\(row.id)")
            #expect(t.contains(row.title) && t.contains(row.keys), "\(row.id): \(t)")
        }
        #expect(!has(window, "hint-view.chatMode"))
        #expect((try? window.element(label: "Start a session with ⇧⌘N")) == nil)
    }

    @Test func theIntroSitsAboveTheHintsAndTheyAreCentred() async throws {
        let rig = Rig()
        let window = try alloyWindow(rig.workspace)
        let intro = try window.element(identifier: "empty-chat-intro").frame
        let first = try window.element(identifier: "hint-session.new").frame
        let last = try window.element(identifier: "hint-app.settings").frame
        #expect(intro.maxY <= first.minY)
        #expect(first.maxY <= last.minY)
        let island = try window.element(identifier: "island-chat").frame
        let hints = try window.element(identifier: "empty-chat-hints").frame
        #expect(abs((hints.minX.value + hints.maxX.value) / 2 - (island.minX.value + island.maxX.value) / 2) < 40)
    }

    @Test func aSessionWithNoMessagesShowsThemAndTheComposerKeepsFocus() async throws {
        let rig = Rig()
        let session = await rig.workspace.newSession(name: "A")
        rig.workspace.composerFocusRequest = session.id
        let window = try alloyWindow(rig.workspace)
        for _ in 0..<3 { window.tick() }
        #expect(has(window, "empty-chat-hints"))
        #expect(try text(window, "empty-chat-intro") == EmptyChatIntro.line(for: session.id))
        #expect(try window.focusedElement?.identifier == "composer")
    }

    @Test func theHintsGoAfterTheFirstPromptAndNeverComeBack() async throws {
        let rig = Rig()
        let session = await rig.workspace.newSession(name: "A")
        let window = try alloyWindow(rig.workspace)
        #expect(has(window, "empty-chat-hints"))
        try window.typeText("hello", into: window.element(identifier: "composer"))
        window.typeKey(.return, modifierFlags: .primary)
        try await window.runUntil { !session.transcript.blocks.isEmpty && !has(window, "empty-chat-hints") }
        #expect(!has(window, "empty-chat-hints") && !has(window, "empty-chat-intro"))
        // Mounted nowhere, so streaming a reply never evaluates it.
        let before = BodyProbe.count("EmptyChatHints")
        await rig.transports[0].emit(.assistantBlock(messageID: "m1", block: .text("one")))
        await rig.transports[0].emit(.assistantBlock(messageID: "m2", block: .text("two")))
        for _ in 0..<10 { window.tick(); await Task.yield() }
        #expect(BodyProbe.count("EmptyChatHints") == before)
    }

    @Test func switchingBackToASessionWithMessagesShowsNoHints() async throws {
        let rig = Rig()
        let a = await rig.workspace.newSession(name: "A")
        await rig.transports[0].emit(.assistantBlock(messageID: "m1", block: .text("earlier")))
        let b = await rig.workspace.newSession(name: "B", purpose: .coding, select: true)
        let window = try alloyWindow(rig.workspace)
        #expect(has(window, "empty-chat-hints"))
        let introB = try text(window, "empty-chat-intro")
        rig.workspace.selectedSessionID = a.id
        try await window.runUntil { !has(window, "empty-chat-hints") }
        rig.workspace.selectedSessionID = b.id
        try await window.runUntil { has(window, "empty-chat-hints") }
        #expect(try text(window, "empty-chat-intro") == introB)
    }

    @Test func keysFollowTheRegistryWhenAShortcutChanges() async throws {
        let rig = Rig()
        let center = testCenter(for: rig.workspace)
        let window = try alloyWindow(rig.workspace)
        #expect(try text(window, "hint-session.new").contains("⇧⌘N"))
        center.registry.overrides = ["session.new": "primary+alt+j"]
        try await window.runUntil { ((try? text(window, "hint-session.new")) ?? "").contains("⌥⌘J") }
        #expect(!(try text(window, "hint-session.new")).contains("⇧⌘N"))
    }

    @Test func aRowRunsItsCommand() async throws {
        let rig = Rig()
        _ = await rig.workspace.newSession(name: "A")
        let window = try alloyWindow(rig.workspace)
        try window.click(window.element(identifier: "hint-session.new"))
        try await window.runUntil { rig.workspace.sessions.count == 2 }
        try window.click(window.element(identifier: "hint-view.codeMode"))
        try await window.runUntil { rig.workspace.mode == .code }
    }

    @Test func clickingARowKeepsTheComposerFocus() async throws {
        let rig = Rig()
        let session = await rig.workspace.newSession(name: "A")
        rig.workspace.composerFocusRequest = session.id
        let window = try alloyWindow(rig.workspace)
        for _ in 0..<3 { window.tick() }
        try window.click(window.element(identifier: "hint-go.quickOpen"))
        window.tick()
        // Quick open takes focus for itself, but the hint row never became the focused element.
        #expect(try window.focusedElement?.identifier?.hasPrefix("hint-") != true)
    }

    @Test func theModeRowIsTheOtherModesCommand() async throws {
        let rig = Rig()
        _ = await rig.workspace.newSession(name: "A")
        await rig.workspace.restoreUIState()
        rig.workspace.setMode(.code)
        let window = try alloyWindow(rig.workspace)
        for _ in 0..<3 { window.tick() }
        #expect(has(window, "hint-view.chatMode") && !has(window, "hint-view.codeMode"))
        #expect(try text(window, "hint-view.chatMode").contains("⌃⌘1"))
    }

    @Test func aRowWhoseCommandIsUnavailableIsHidden() async throws {
        // A remote window whose daemon runs no agents: New Session is disabled there, so its row is gone; the rest stay.
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(liveTerminal: true)
        #expect(rig.center.registry.command(id: "session.new")?.isEnabled() == false)
        let ids = rig.workspace.emptyChatHints?().map(\.id) ?? []
        #expect(!ids.contains("session.new"), "\(ids)")
        #expect(ids.contains("go.quickOpen") && ids.contains("app.settings"), "\(ids)")
        await rig.close()
    }

    @Test func theNarrowCodeChatColumnKeepsEveryRowInside() async throws {
        let rig = Rig()
        _ = await rig.workspace.newSession(name: "A")
        await rig.workspace.restoreUIState()
        rig.workspace.setMode(.code)
        let window = try alloyWindow(rig.workspace)
        for _ in 0..<3 { window.tick() }
        let column = try window.element(identifier: "island-code-chat").frame
        let hints = try window.element(identifier: "empty-chat-hints").frame
        #expect(hints.minX >= column.minX && hints.maxX <= column.maxX)
        for id in ["session.new", "app.settings", "file.connect"] {
            let row = try window.element(identifier: "hint-\(id)").frame
            #expect(row.minX >= column.minX && row.maxX <= column.maxX, Comment(rawValue: id))
        }
    }
}
