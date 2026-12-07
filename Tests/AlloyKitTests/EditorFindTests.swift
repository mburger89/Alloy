import AlloyCore
@testable import AlloyHighlight
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The editor's find: the current match's fill, the Aa / word / regex options and Replace in the file.
@MainActor @Suite struct EditorFindTests {
    /// A view of `text` in a rig, its find open; closed by `body`'s end.
    private func withView(_ text: String, _ body: (Rig, OpenDocumentView, EditorDocument) async throws -> Void) async throws {
        let rig = Rig()
        try text.write(to: rig.root.appendingPathComponent("n.txt"), atomically: true, encoding: .utf8)
        await rig.workspace.open("n.txt")
        let doc = try #require(rig.workspace.document("n.txt"))
        let engine = HighlightEngine()
        let services = DocumentServices(document: doc, engine: engine)
        let view = OpenDocumentView(document: doc, pane: .chat, services: services, engine: engine)
        view.showFind()
        try await body(rig, view, doc)
        view.close()
        services.close()
    }

    /// Runs until a search finished after `applied` earlier ones.
    private func settled(_ view: OpenDocumentView, after applied: Int) async {
        for _ in 0..<2_000_000 where view.appliedSearchVersions.count <= applied { await Task.yield() }
    }

    private func search(_ view: OpenDocumentView, _ query: String) async {
        let applied = view.appliedSearchVersions.count
        view.setQuery(query)
        await settled(view, after: applied)
    }

    private func setOptions(_ view: OpenDocumentView, _ options: EditorFindOptions) async {
        let applied = view.appliedSearchVersions.count
        view.findOptions = options
        if !view.findQuery.isEmpty { await settled(view, after: applied) }
    }

    // MARK: #4 the current match

    @Test func currentMatchShowsItsFillWhileTheFindFieldHasFocus() async throws {
        try await withView("ab ab ab\n") { _, view, _ in
            await search(view, "ab")
            #expect(view.decorations.theme.inactiveSelection == CodeTheme.alloy.inactiveSelection)
            view.step(1)
            #expect(view.decorations.theme.currentFindMatchBorder != nil)
            // The match is the selection, and the selection of an unfocused view is opaque grey that would cover the
            // current-match fill: while a match is current the unfocused selection draws as the current-match fill.
            #expect(view.decorations.currentMatch == 0)
            #expect(view.decorations.theme.inactiveSelection == view.decorations.theme.currentFindMatch)
            #expect(view.decorations.theme.inactiveSelection != view.decorations.theme.findMatch)
            view.closeFind()
            #expect(view.decorations.theme.inactiveSelection == CodeTheme.alloy.inactiveSelection)
        }
    }

    // MARK: options

    @Test func findIsCaseInsensitiveByDefaultAndAaMakesItExact() async throws {
        try await withView("Foo foo FOO\n") { _, view, _ in
            await search(view, "foo")
            #expect(view.findCount == 3)
            var o = view.findOptions
            o.caseSensitive = true
            await setOptions(view, o)
            #expect(view.findCount == 1)
            #expect(view.decorations.findMatches == [4..<7])
        }
    }

    @Test func plainFindFoldsUnicodeCaseUnlessAaIsOn() async throws {
        try await withView("É\nSTRASSE\n") { _, view, _ in
            await search(view, "é")
            #expect(view.findCount == 1)
            await search(view, "Straße")
            #expect(view.findCount == 1)
            var o = view.findOptions
            o.caseSensitive = true
            await setOptions(view, o)
            await search(view, "é")
            #expect(view.findCount == 0)
        }
    }

    @Test func wholeWordSkipsInnerMatches() async throws {
        try await withView("cat concat cat_x cat\n") { _, view, _ in
            await search(view, "cat")
            #expect(view.findCount == 4)
            await setOptions(view, EditorFindOptions(wholeWord: true))
            #expect(view.decorations.findMatches == [0..<3, 17..<20])
        }
    }

    @Test func regexFindsPatternsAndAnInvalidOneIsReported() async throws {
        try await withView("a1 b22 c333\n") { _, view, _ in
            await setOptions(view, EditorFindOptions(regex: true))
            await search(view, "[a-z]\\d+")
            #expect(view.findCount == 3)
            #expect(!view.findInvalid)
            await search(view, "[a-")
            #expect(view.findInvalid)
            #expect(view.findCount == 0)
            #expect(view.decorations.findMatches.isEmpty)
            #expect(FindBar.countText(count: 0, index: nil, truncated: false, query: "[a-", invalid: true) == "Invalid pattern")
            await search(view, "b\\d")
            #expect(!view.findInvalid)
        }
    }

    @Test func regexWholeWordAndCase() async throws {
        try await withView("Cat cat catalog\n") { _, view, _ in
            await setOptions(view, EditorFindOptions(wholeWord: true, regex: true))
            await search(view, "c[a]t")
            #expect(view.decorations.findMatches == [0..<3, 4..<7])
            await setOptions(view, EditorFindOptions(caseSensitive: true, wholeWord: true, regex: true))
            #expect(view.decorations.findMatches == [4..<7])
        }
    }

    @Test func optionsAreKeptPerWindowForTheSession() async throws {
        let rig = Rig()
        let other = Rig()
        #expect(rig.workspace.editorFindOptions == EditorFindOptions())
        rig.workspace.editorFindOptions.regex = true
        #expect(other.workspace.editorFindOptions == EditorFindOptions())
        #expect(rig.workspace.editorFindOptions.regex)
    }

    // MARK: replace

    @Test func replaceSwapsTheCurrentMatchAsOneUndoStep() async throws {
        try await withView("ab ab ab\n") { _, view, doc in
            await search(view, "ab")
            view.step(1)
            view.replaceCurrent(with: "xyz")
            #expect(doc.buffer.snapshot().text == "xyz ab ab\n")
            #expect(doc.buffer.undo())
            #expect(doc.buffer.snapshot().text == "ab ab ab\n")
        }
    }

    @Test func replaceWithNoCurrentMatchTakesTheNextAfterTheCaret() async throws {
        try await withView("ab ab ab\n") { _, view, doc in
            await search(view, "ab")
            doc.buffer.select(3..<3)
            view.replaceCurrent(with: "Z")
            #expect(doc.buffer.snapshot().text == "ab Z ab\n")
        }
    }

    @Test func replaceAllIsOneUndoStep() async throws {
        try await withView("ab ab ab\n") { _, view, doc in
            await search(view, "ab")
            view.replaceAll(with: "q")
            #expect(doc.buffer.snapshot().text == "q q q\n")
            #expect(doc.buffer.undo())
            #expect(doc.buffer.snapshot().text == "ab ab ab\n")
        }
    }

    @Test func replaceHonoursOptionsAndRegexGroups() async throws {
        try await withView("Foo foo foobar\n") { _, view, doc in
            await setOptions(view, EditorFindOptions(caseSensitive: true, wholeWord: true))
            await search(view, "foo")
            view.replaceAll(with: "X")
            #expect(doc.buffer.snapshot().text == "Foo X foobar\n")
            #expect(doc.buffer.undo())
            await setOptions(view, EditorFindOptions(regex: true))
            await search(view, "(\\w)oo")
            view.replaceAll(with: "$1_$1")
            #expect(doc.buffer.snapshot().text == "F_F f_f f_fbar\n")
        }
    }

    @Test func replaceInAReadOnlyDocumentDoesNothing() async throws {
        try await withView("ab\n") { _, view, doc in
            await search(view, "ab")
            doc.buffer.isReadOnly = true
            view.replaceAll(with: "z")
            #expect(doc.buffer.snapshot().text == "ab\n")
        }
    }

    @Test func regexReplaceAllOnALargeFileCostsOnePass() async throws {
        let text = (0..<30000).map { "let value\($0) = \($0)   " }.joined(separator: "\n") + "\n"
        try await withView(text) { _, view, doc in
            await setOptions(view, EditorFindOptions(regex: true))
            await search(view, "\\s+$")
            #expect(view.findCount == OpenDocumentView.findLimit)  // the display cap; Replace All is not capped
            let clock = ContinuousClock()
            let took = clock.measure { view.replaceAll(with: "") }
            #expect(!doc.buffer.snapshot().text.contains("   \n"))
            #expect(doc.buffer.snapshot().text.hasPrefix("let value0 = 0\nlet value1 = 1\n"))
            // One compile and one text build for all the matches; per match it took seconds on this file.
            #expect(took < .seconds(2))
        }
    }

    @Test func replacementsFillGroupsFromTheSamePass() throws {
        let snapshot = CodeBuffer("a1 b2 c3\n").snapshot()
        let options = EditorFindOptions(regex: true)
        let all = EditorFind.replacements(snapshot, query: "([a-z])(\\d)", options: options, template: "$2$1", selected: nil)
        #expect(all.map { $0.text } == ["1a", "2b", "3c"])
        let one = EditorFind.replacements(snapshot, query: "([a-z])(\\d)", options: options, template: "$2$1", selected: 3..<3)
        #expect(one.map { $0.text } == ["2b"])
        #expect(EditorFind.replacements(snapshot, query: "(", options: options, template: "x", selected: nil).isEmpty)
    }

    @Test func afterReplaceTheNextMatchIsSelectedAndCurrent() async throws {
        try await withView("ab ab ab\n") { _, view, doc in
            await search(view, "ab")
            view.step(1)
            let applied = view.appliedSearchVersions.count
            view.replaceCurrent(with: "xyz")
            await settled(view, after: applied)
            #expect(doc.buffer.snapshot().text == "xyz ab ab\n")
            #expect(view.decorations.currentMatch == 0)
            #expect(view.decorations.findMatches == [4..<6, 7..<9])
            #expect(view.selection().primarySelection.range == 4..<6)
        }
    }

    @Test func movingTheSelectionOffTheCurrentMatchClearsIt() async throws {
        try await withView("ab ab ab\n") { _, view, _ in
            await search(view, "ab")
            view.step(1)
            #expect(view.decorations.currentMatch == 0)
            view.selectionMoved()
            #expect(view.decorations.currentMatch == 0)
            view.selection().select(2..<2, reveal: false)
            view.selectionMoved()
            #expect(view.decorations.currentMatch == nil)
            #expect(view.decorations.theme.inactiveSelection == CodeTheme.alloy.inactiveSelection)
        }
    }

    @Test func reSearchKeepsTheCurrentMatchWhileTheSelectionIsStillOnIt() async throws {
        try await withView("ab ab ab\n") { _, view, _ in
            await search(view, "ab")
            view.step(1)
            view.step(1)
            #expect(view.decorations.currentMatch == 1)
            let applied = view.appliedSearchVersions.count
            view.showFind(replace: true)
            await settled(view, after: applied)
            #expect(view.decorations.currentMatch == 1)
            #expect(FindBar.countText(count: view.findCount, index: view.decorations.currentMatch, truncated: view.findTruncated,
                                      query: view.findQuery) == "2 of 3")
            #expect(view.decorations.theme.inactiveSelection == view.decorations.theme.currentFindMatch)
        }
    }

    @Test func reSearchLeavesNoCurrentMatchOnceTheCaretMovedOff() async throws {
        try await withView("ab ab ab\n") { _, view, _ in
            await search(view, "ab")
            view.step(1)
            view.selection().select(2..<2, reveal: false)
            let applied = view.appliedSearchVersions.count
            view.showFind(replace: true)
            await settled(view, after: applied)
            #expect(view.decorations.currentMatch == nil)
            #expect(view.decorations.theme.inactiveSelection == CodeTheme.alloy.inactiveSelection)
        }
    }

    @Test func replaceRowNeedsAnEditableFileAndFindCollapsesIt() async throws {
        try await withView("ab\n") { _, view, _ in
            view.showFind(replace: true)
            #expect(view.replaceVisible && view.focusReplace)
            view.showFind()
            #expect(!view.replaceVisible && !view.focusReplace)
        }
        let doc = EditorDocument(path: "r.txt", buffer: CodeBuffer("ab\n"), language: nil, state: .readOnly(reason: "test"),
                                 diskStamp: FileStamp(modified: nil, size: 3))
        let engine = HighlightEngine()
        let services = DocumentServices(document: doc, engine: engine)
        let view = OpenDocumentView(document: doc, pane: .chat, services: services, engine: engine)
        view.showFind(replace: true)
        #expect(view.findVisible && !view.replaceVisible)
        view.close()
        services.close()
    }

    // MARK: the bar

    private func opened(_ rig: Rig) async throws -> TestWindow {
        rig.workspace.openFilePath = "login.swift"
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "code-view")) != nil }
        return window
    }

    @Test func barTogglesSetTheWindowsOptionsAndReplaceChordShowsTheReplaceRow() async throws {
        let (rig, _) = try await editedRig()
        let window = try await opened(rig)
        try window.click(window.element(identifier: "code-view"))
        window.tick()
        window.typeKey("f", modifierFlags: [.option, .command])
        try await window.runUntil { (try? window.element(identifier: "replace-field")) != nil }
        #expect((try? window.element(identifier: "replace-all")) != nil)
        // Opt-Cmd-F puts the focus in the replace field.
        window.typeText("Q")
        let doc = try #require(rig.workspace.document("login.swift"))
        let view = try #require(CodePanelStore.existingView(for: doc))
        #expect(view.replaceText == "Q")
        try window.click(window.element(identifier: "find-field"))
        window.typeText("LET")
        func count() -> String? { (try? window.element(identifier: "find-count")).flatMap { $0.value ?? $0.label } }
        try await window.runUntil { count() == "3 matches" }
        try window.click(window.element(identifier: "find-opt-case"))
        try await window.runUntil { count() == "No matches" }
        #expect(rig.workspace.editorFindOptions.caseSensitive)
        try window.click(window.element(identifier: "find-opt-regex"))
        #expect(rig.workspace.editorFindOptions.regex)
        window.typeText("(")
        try await window.runUntil { count() == "Invalid pattern" }
    }

    @Test func optionsChangedElsewhereSearchThisBarAgain() async throws {
        let (rig, _) = try await editedRig()
        let window = try await opened(rig)
        try window.click(window.element(identifier: "code-view"))
        window.tick()
        window.typeKey("f", modifierFlags: .command)
        func count() -> String? { (try? window.element(identifier: "find-count")).flatMap { $0.value ?? $0.label } }
        try await window.runUntil { (try? window.element(identifier: "find-field")) != nil }
        window.typeText("LET")
        try await window.runUntil { count() == "3 matches" }
        // Another pane's bar toggled Match Case: the window's options changed, not through this bar.
        rig.workspace.editorFindOptions.caseSensitive = true
        try await window.runUntil { count() == "No matches" }
    }

    @Test func findReplaceCommandIsDisabledOnAReadOnlyDocument() async throws {
        let rig = Rig()
        try Data([0x61, 0x62, 0xFF, 0x0A]).write(to: rig.root.appendingPathComponent("bad.txt"))
        rig.workspace.openFilePath = "bad.txt"
        let window = try alloyWindow(rig.workspace)
        try await window.runUntil { (try? window.element(identifier: "code-view")) != nil }
        try window.click(window.element(identifier: "code-view"))
        window.tick()
        let doc = try #require(rig.workspace.document("bad.txt"))
        #expect(doc.state != .editable)
        #expect(rig.workspace.intelHooks.isEnabled(.find))
        #expect(!rig.workspace.intelHooks.isEnabled(.findReplace))
    }
}
