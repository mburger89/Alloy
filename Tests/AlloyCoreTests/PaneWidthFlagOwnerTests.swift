@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// A pane's narrow and compact flags belong to the header instance that reported them, so a rebuilt header's late
/// `onDisappear` cannot clear what its replacement already reported.
@MainActor
@Suite struct PaneWidthFlagOwnerTests {
    @Test func oldHeaderDisappearingAfterTheNewOneReportedKeepsTheFlags() {
        let e = Env(); defer { e.cleanup() }
        let a = PaneFlagOwner(), b = PaneFlagOwner()
        e.ws.setPaneNarrow(true, pane: .chat, owner: a)
        e.ws.setPaneCompact(true, pane: .chat, owner: a)
        // The rebuilt header reports first, then the old one disappears.
        e.ws.setPaneNarrow(true, pane: .chat, owner: b)
        e.ws.setPaneCompact(true, pane: .chat, owner: b)
        e.ws.setPaneNarrow(false, pane: .chat, owner: a)
        e.ws.setPaneCompact(false, pane: .chat, owner: a)
        #expect(e.ws.narrowPanes.contains(.chat))
        #expect(e.ws.compactPanes.contains(.chat))
    }

    @Test func theLastReporterDisappearingClearsTheFlags() {
        let e = Env(); defer { e.cleanup() }
        let a = PaneFlagOwner(), b = PaneFlagOwner()
        e.ws.setPaneNarrow(true, pane: .chat, owner: a)
        e.ws.setPaneCompact(true, pane: .chat, owner: a)
        e.ws.setPaneNarrow(true, pane: .chat, owner: b)
        e.ws.setPaneCompact(true, pane: .chat, owner: b)
        e.ws.setPaneNarrow(false, pane: .chat, owner: a)
        e.ws.setPaneNarrow(false, pane: .chat, owner: b)
        e.ws.setPaneCompact(false, pane: .chat, owner: a)
        e.ws.setPaneCompact(false, pane: .chat, owner: b)
        #expect(!e.ws.narrowPanes.contains(.chat))
        #expect(!e.ws.compactPanes.contains(.chat))
    }

    @Test func theOwnerWidensItsOwnPaneWhileItIsTheLastReporter() {
        let e = Env(); defer { e.cleanup() }
        let a = PaneFlagOwner()
        e.ws.setPaneNarrow(true, pane: .chat, owner: a)
        e.ws.setPaneNarrow(false, pane: .chat, owner: a)
        #expect(!e.ws.narrowPanes.contains(.chat))
        e.ws.setPaneNarrow(true, pane: .chat, owner: a)
        #expect(e.ws.narrowPanes.contains(.chat))
    }
}
