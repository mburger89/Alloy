import AlloyCore
import AlloyTerminal
import Foundation
import MetalUI
import MetalUITerminal
import MetalUITerminalUI

/// One terminal pane: MetalUI's `TerminalView` over the pane's snapshot source, or, for an exited pane or one without a
/// session, the notice overlay (exit status, Close and Restart). A notice (spawn failure, cwd fallback) is one muted line
/// above either.
struct TerminalPaneView: Component, Equatable {
    let paneID: UUID
    let title: String
    var state: TerminalPaneState = .running
    var notice: String?
    var appearance: TerminalAppearance
    var store: TerminalPanelStore?
    /// True while any focusable descendant (the `TerminalView`) holds focus (MetalUI focus-within on a plain container).
    @FocusState private var paneFocused: Bool
    static let padX = Pixels(6)
    static let padY = Pixels(4)
    /// Tells this mount of the pane from the next one (a split remounts it).
    @State private var viewID = UUID()
    @Environment(\.clipboard) private var clipboard

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.paneID == b.paneID && a.title == b.title && a.state == b.state && a.notice == b.notice
            && a.appearance == b.appearance && a.store === b.store
    }

    /// The source of a running pane; nil when the pane has exited or has no session (lazy restore, spawn failure).
    @MainActor private var source: TerminalSnapshotSource? {
        guard case .running = state else { return nil }
        return store?.snapshotSource(of: paneID)
    }

    @MainActor private func terminal(_ source: TerminalSnapshotSource) -> some ElementGroup {
        let paneID = paneID, store = store
        return TerminalView(
            snapshotSource: source, theme: appearance.palette, keyCaptureExceptions: TerminalKeys.exceptions(),
            optionAsMeta: appearance.optionAsMeta, cursorBlink: appearance.cursorBlink, blinkStopsAfterIdle: true,
            boldIsBright: false, cursorStyle: appearance.cursorStyle, accessibilityLabel: title,
            onInput: { bytes in store?.sendInput(paneID, bytes) },
            onResize: { size in store?.resizePane(paneID, cols: size.cols, rows: size.rows) },
            onLink: { query in store?.linkQuery(paneID, query) },
            onPaste: { text, modes in store?.pasteFromClipboard(paneID, text, modes: modes) ?? false })
            .font(appearance.font)
            .id(Self.viewIdentity(source: source, palette: appearance.palette))
    }

    /// A restart builds a new session with a new source: a new identity, so the view is rebuilt, never rebound. The palette is part
    /// of it too: MetalUI's terminal view repaints its rows on a palette change but clears the surface only for a new target, so the
    /// strip right of the last column (and below the last row) kept the old theme's background (a dark strip after Dracula to Alloy
    /// Light). A new view starts on a freshly cleared target. Only a theme change pays for it.
    static func viewIdentity(source: TerminalSnapshotSource, palette: MetalUITerminalUI.TerminalPalette) -> String {
        "\(ObjectIdentifier(source).hashValue)-\(palette.background.hashValue)"
    }

    private func overlay() -> some ElementGroup {
        let paneID = paneID, store = store
        return VStack(spacing: 6) {
            if case .exited(let status) = state {
                Text(verbatim: "[process exited \(status)]").font(size: 12).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("terminal-exited-text-\(paneID.uuidString)")
            }
            HStack(spacing: 8) {
                Button("Close") { store?.closePane(paneID) }.accessibilityIdentifier("terminal-exited-close")
                if case .exited = state {
                    Button("Restart") { store?.restart(paneID) }.accessibilityIdentifier("terminal-exited-restart")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var content: some ElementGroup {
        let _ = BodyProbe.hit("TerminalPaneView")
        let paneID = paneID, store = store, clipboard = clipboard
        // The confirm is a child of the existing VStack, not a ZStack overlay: a wrapping ZStack adds one element request
        // to every key frame (findBarElements would rise 13 -> 14).
        VStack(spacing: 0) {
            if let notice {
                Text(verbatim: notice).font(size: 11).foregroundColor(.mutedInk).lineLimit(2)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("terminal-notice-\(paneID.uuidString)")
            }
            if let store, store.findPane == paneID { TerminalFindBar(paneID: paneID, store: store) }
            if let store, let p = store.pendingPaste, p.pane == paneID {
                TerminalPasteConfirm(paneID: paneID, store: store)
            }
            if let source {
                // Ghostty-like inner padding; the grid (and so the pty's cols and rows) is measured inside it.
                terminal(source)
            } else {
                overlay()
            }
        }
        // Ghostty-like inner padding; the grid (and so the pty's cols and rows) is measured inside it. The pane is filled
        // with the terminal background so the padding reads as part of the terminal.
        .padding(.horizontal, source == nil ? 0 : Self.padX).padding(.vertical, source == nil ? 0 : Self.padY)
        .background(source == nil ? Color.clear : appearance.palette.background)
        .focused($paneFocused)
        .onAppear {
            store?.clipboard = clipboard
            if store?.takeFocusOnAppear(paneID) == true { paneFocused = true }
        }
        .onChange(of: store?.terminalFocusToken ?? 0) { _, _ in
            // Only the layout's focused pane takes a focus request (with a split, every mounted pane sees the token).
            if store?.isFocusedPane(paneID) ?? true { paneFocused = true }
        }
        .onChange(of: paneFocused) { _, now in store?.paneDidChangeFocus(paneID, focused: now, view: viewID) }
        // A remount (a split) drops the focus without a blur report.
        .onDisappear { store?.paneViewDisappeared(paneID, view: viewID) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-pane-\(paneID.uuidString)")
    }
}
