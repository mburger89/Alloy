@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// CSV and TSV open as a table in a Code group; everything else keeps its presentation.
@MainActor
@Suite struct CSVDefaultPresentationTests {
    private func rig(_ files: [String: String]) async -> (Env, PaneID) {
        let e = Env()
        e.ws.setMode(.code)
        for (name, text) in files { e.write(name, text) }
        return (e, .group(e.ws.codeLayout.focusedGroupID))
    }

    @Test func csvOpensAsTableInACodeGroup() async {
        let (e, pane) = await rig(["a.csv": "x,y\n1,2\n", "b.tsv": "x\ty\n1\t2\n"]); defer { e.cleanup() }
        await e.ws.open("a.csv", in: pane)
        await e.ws.open("b.tsv", in: pane)
        #expect(e.ws.presentation(of: "a.csv", in: pane) == .table)
        #expect(e.ws.presentation(of: "b.tsv", in: pane) == .table)
        #expect(e.ws.presentation(of: "UP.CSV", in: pane) == .table)
    }

    @Test func chatKeepsInlineForCsv() async {
        let (e, _) = await rig(["a.csv": "x,y\n"]); defer { e.cleanup() }
        #expect(e.ws.presentation(of: "a.csv", in: .chat) == .inline)
    }

    @Test func explicitPlainWinsAndSticksPerPaneAndPath() async {
        let (e, pane) = await rig(["a.csv": "x,y\n", "b.csv": "x,y\n"]); defer { e.cleanup() }
        await e.ws.open("a.csv", in: pane)
        await e.ws.open("b.csv", in: pane)
        e.ws.setPresentation(.plain, of: "a.csv", in: pane)
        #expect(e.ws.presentation(of: "a.csv", in: pane) == .plain)
        #expect(e.ws.presentation(of: "b.csv", in: pane) == .table)
        await e.ws.open("a.csv", in: pane)
        #expect(e.ws.presentation(of: "a.csv", in: pane) == .plain)
    }

    @Test func nonCsvStaysPlain() async {
        let (e, pane) = await rig(["a.swift": "let x = 1\n", "notes.txt": "hi\n"]); defer { e.cleanup() }
        await e.ws.open("a.swift", in: pane)
        #expect(e.ws.presentation(of: "a.swift", in: pane) == .plain)
        #expect(e.ws.presentation(of: "notes.txt", in: pane) == .plain)
    }

    @Test func diffModeOpenStillWins() async {
        let (e, pane) = await rig(["a.csv": "x,y\n1,2\n"]); defer { e.cleanup() }
        await e.ws.open("a.csv", mode: .inline, in: pane)
        #expect(e.ws.presentation(of: "a.csv", in: pane) == .inline)
    }
}

/// A pane too narrow for two columns shows Side by side as Inline, and gets the choice back when it widens.
@MainActor
@Suite struct NarrowPresentationTests {
    @Test func narrowPaneFallsBackToInlineAndRemembersTheChoice() {
        let e = Env(); defer { e.cleanup() }
        e.ws.setPresentation(.sideBySide, of: "a.swift", in: .chat)
        #expect(e.ws.presentation(of: "a.swift", in: .chat) == .sideBySide)
        e.ws.setPaneNarrow(true, pane: .chat)
        #expect(e.ws.presentation(of: "a.swift", in: .chat) == .inline)
        e.ws.setPaneNarrow(false, pane: .chat)
        #expect(e.ws.presentation(of: "a.swift", in: .chat) == .sideBySide)
    }

    @Test func narrowDoesNotTouchOtherPanesOrPresentations() {
        let e = Env(); defer { e.cleanup() }
        let group = PaneID.group(e.ws.codeLayout.focusedGroupID)
        e.ws.setPresentation(.sideBySide, of: "a.swift", in: group)
        e.ws.setPresentation(.plain, of: "b.swift", in: .chat)
        e.ws.setPaneNarrow(true, pane: .chat)
        #expect(e.ws.presentation(of: "a.swift", in: group) == .sideBySide)
        #expect(e.ws.presentation(of: "b.swift", in: .chat) == .plain)
    }

    @Test func fileWithoutEditsHasNoChanges() {
        let e = Env(); defer { e.cleanup() }
        #expect(!e.ws.hasChanges("a.swift"))
    }

    /// Typing and then undoing leaves live edit records but no net change against the baseline: no diff picker.
    @Test func editUndoneBackToTheBaselineHasNoChanges() {
        let e = Env(); defer { e.cleanup() }
        e.ws.ledger.files["a.swift"] = FileLedger(path: "a.swift", baseline: "let a = 1\n")
        e.ws.ledger.files["a.swift"]?.applyFullText(author: .user, newText: "let a = 2\n", toolUseID: nil, date: Date())
        #expect(e.ws.hasChanges("a.swift"))
        e.ws.ledger.files["a.swift"]?.applyFullText(author: .user, newText: "let a = 1\n", toolUseID: nil, date: Date())
        #expect(!e.ws.hasChanges("a.swift"))
    }

    /// An edit that keeps the length (a replaced character) is a net change; one undone to the baseline is not.
    @Test func sameLengthEditCountsAsAChange() {
        var ledger = FileLedger(path: "a.swift", baseline: "let a = 1\n")
        ledger.applyFullText(author: .user, newText: "let a = 2\n", toolUseID: nil, date: Date())
        #expect(ledger.differsFromOldView)
        ledger.applyFullText(author: .user, newText: "let a = 1\n", toolUseID: nil, date: Date())
        #expect(!ledger.differsFromOldView)
        ledger.applyFullText(author: .user, newText: "let a = 11\n", toolUseID: nil, date: Date())
        #expect(ledger.differsFromOldView)
    }
}

/// A quick-open focus request that no view took does not linger to steal the keyboard from a later open.
@MainActor
@Suite struct PendingEditorFocusTests {
    @Test func laterOpenWithoutFocusClearsAStaleRequest() async {
        let e = Env(); defer { e.cleanup() }
        e.write("a.swift", "a\n"); e.write("b.swift", "b\n")
        e.ws.requestOpen("a.swift", focus: true)
        await e.ws.settle()
        #expect(e.ws.pendingEditorFocus == e.ws.defaultPane)
        e.ws.requestOpen("b.swift")
        #expect(e.ws.pendingEditorFocus == nil)
        await e.ws.settle()
        #expect(e.ws.pendingEditorFocus == nil)
    }
}
