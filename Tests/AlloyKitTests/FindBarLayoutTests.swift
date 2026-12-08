import AlloyCore
@testable import AlloyHighlight
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The find bar in a narrow pane (the 900 pt minimum window leaves an editor pane about 320 pt wide) keeps every label on one
/// line and gives up the query field's width, not the labels'.
@MainActor
@Suite struct FindBarLayoutTests {
    private enum CounterState: CaseIterable { case current, matches, none, invalid }

    private func withBar(width: Float, state: CounterState, _ body: (TestWindow, OpenDocumentView) async throws -> Void) async throws {
        let rig = Rig()
        try "item item item item item item item item item item item item item item item item\n"
            .write(to: rig.root.appendingPathComponent("n.txt"), atomically: true, encoding: .utf8)
        await rig.workspace.open("n.txt")
        let doc = try #require(rig.workspace.document("n.txt"))
        let engine = HighlightEngine()
        let services = DocumentServices(document: doc, engine: engine)
        let view = OpenDocumentView(document: doc, pane: .chat, services: services, engine: engine)
        view.showFind(replace: true)
        func search(_ query: String) async {
            let applied = view.appliedSearchVersions.count
            view.setQuery(query)
            for _ in 0..<2_000_000 where view.appliedSearchVersions.count <= applied && !(view.findInvalid) { await Task.yield() }
        }
        switch state {
        case .current: await search("item"); view.step(1)
        case .matches: await search("item")
        case .none: await search("zzz")
        case .invalid:
            view.findOptions = EditorFindOptions(regex: true)
            await search("(")
        }
        let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(120))) {
            VStack(alignment: .leading, spacing: 0) {
                FindBar(view: view, onClose: {})
            }
        }
        for _ in 0..<3 { window.tick() }
        try await body(window, view)
        view.close()
        services.close()
    }

    /// At 320 pt (the 900 pt minimum window's editor pane) every counter state keeps the find row and the replace row inside the bar.
    @Test func findAndReplaceRowsStayInsideTheBarForEveryCounterState() async throws {
        let width: Float = 320
        let expected: [CounterState: String] = [.current: "1 of 16", .matches: "16 matches", .none: "No matches", .invalid: "Invalid pattern"]
        for state in CounterState.allCases {
            try await withBar(width: width, state: state) { window, view in
                #expect(FindBar.countText(count: view.findCount, index: view.decorations.currentMatch, truncated: view.findTruncated,
                                          query: view.findQuery, invalid: view.findInvalid) == expected[state], "\(state) text")
                let ids = ["find-field", "find-opt-case", "find-opt-word", "find-opt-regex", "find-count", "find-prev", "find-next",
                           "replace-field", "replace-one", "replace-all"]
                for id in ids {
                    let frame = try window.element(identifier: id).frame
                    #expect(frame.minX.value >= 0 && frame.maxX.value <= width, "\(state) \(id) outside the bar: \(frame)")
                    if id != "find-field" && id != "replace-field" {
                        #expect(frame.size.height.value < 30, "\(state) \(id) wrapped: \(frame)")
                    }
                }
                let field = try window.element(identifier: "find-field").frame
                #expect(field.size.width.value >= 56, "\(state) query field shrank to \(field.size.width.value)")
                let replace = try window.element(identifier: "replace-field").frame
                #expect(replace.size.width.value >= 56, "\(state) replace field shrank to \(replace.size.width.value)")
            }
        }
    }

    /// Narrow: previous and next are icon-only 24 pt buttons that still say what they do, and the counter's words are not
    /// truncated (the counter is as wide as it is in a roomy bar). Wide: unchanged full-size buttons, same labels.
    @Test func narrowStepButtonsAreIconOnlyAndTheCounterIsNotTruncated() async throws {
        var wideCount: Float = 0
        var wideStep: Float = 0
        try await withBar(width: 1000, state: .matches) { window, _ in
            wideCount = try window.element(identifier: "find-count").frame.size.width.value
            wideStep = try window.element(identifier: "find-prev").frame.size.width.value
            #expect(try window.element(identifier: "find-prev").label == "Previous match")
            #expect(try window.element(identifier: "find-next").label == "Next match")
        }
        #expect(wideCount > 0)
        for state in [CounterState.matches, .none] {
            try await withBar(width: 320, state: state) { window, _ in
                for (id, label) in [("find-prev", "Previous match"), ("find-next", "Next match")] {
                    let element = try window.element(identifier: id)
                    #expect(element.label == label, "\(id) label")
                    #expect(element.frame.size.width.value <= FindBar.narrowStepWidth + 0.5, "\(id) is icon-only: \(element.frame)")
                    #expect(element.frame.size.width.value <= wideStep + 0.5, "\(id) is not wider than the wide button")
                }
                let count = try window.element(identifier: "find-count").frame.size.width.value
                if state == .matches { #expect(count >= wideCount - 0.5, "16 matches truncated: \(count) < \(wideCount)") }
                #expect(try window.element(identifier: "find-count").frame.maxX.value <= 320)
            }
        }
    }
}
