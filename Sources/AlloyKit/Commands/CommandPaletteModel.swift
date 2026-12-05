import AlloyCore
import Foundation
import MetalUI
import Observation

/// One line of the palette.
struct PaletteRow: Equatable {
    let id: String
    /// "View: Split Right".
    let displayTitle: String
    /// UTF-8 byte ranges of `displayTitle` the query matched.
    let matched: [Range<Int>]
    /// The command's effective chord as the platform spells it (⇧⌘P, Ctrl+Shift+P); nil for a command with none.
    let shortcutText: String?
    let isEnabled: Bool
    let isRecent: Bool
}

/// A command as it was when the palette opened: the registry is read once per show, never per keystroke.
private struct PaletteEntry {
    let id: String
    let displayTitle: String
    let category: String
    let title: String
    let shortcutText: String?
    let isEnabled: Bool
    let isRecent: Bool
}

/// The state of the command palette (⇧⌘P): whether it shows, the query, the ranked rows and the selected row. Owned by
/// the `CommandCenter`. Only `isShowing` is read by the screen; the rows and query are read by the palette view alone.
@MainActor @Observable
final class CommandPaletteModel {
    nonisolated static let rowLimit = 50
    nonisolated static let recentLimit = 5

    private(set) var isShowing = false
    private(set) var query = ""
    private(set) var rows: [PaletteRow] = []
    /// The highlighted row; -1 when none is (an empty query with no recents preselects nothing).
    var selected = 0
    /// With an empty query, the first `recentCount` rows are the recently used ones, under one heading.
    private(set) var recentCount = 0

    @ObservationIgnored private var entries: [PaletteEntry] = []
    @ObservationIgnored private var titles: [String] = []
    /// Where each entry's title begins in its display title, after the "Category: " prefix.
    @ObservationIgnored private var titleStarts: [Int] = []
    /// The recents as they were at show, newest first: every empty-query rank uses this order.
    @ObservationIgnored private var storedRecents: [String] = []
    @ObservationIgnored private weak var registry: CommandRegistry?
    /// The command a row picked, waiting for the panel to leave the screen.
    @ObservationIgnored private var pendingID: String?

    /// The one call that turns a chord into text for the shortcut column: MetalUI's own display text for the chord's
    /// `KeyboardShortcut`. Run once per command when the palette opens, never per frame or keystroke.
    nonisolated static func shortcutText(for chord: KeyChord, platform: KeyboardShortcut.Platform = .current) -> String? {
        chord.shortcut(for: platform).displayText(for: platform)
    }

    func toggle(registry: CommandRegistry, workspace: Workspace) {
        if isShowing { hide() } else { show(registry: registry, workspace: workspace) }
    }

    /// Opens the palette on a snapshot of the registry (enabled flags evaluated now).
    func show(registry: CommandRegistry, workspace: Workspace) {
        self.registry = registry
        let recents = workspace.recentCommands
        let recentSet = Set(recents)
        storedRecents = recents
        let showsDisabled = workspace.settings.paletteShowsDisabled
        entries = registry.commands.compactMap { command in
            let enabled = command.isEnabled()
            if !enabled && !showsDisabled { return nil }
            let d = command.descriptor
            return PaletteEntry(id: d.id, displayTitle: d.displayTitle, category: d.category.name, title: d.title,
                                shortcutText: registry.keymap.chord(for: d.id).flatMap { Self.shortcutText(for: $0) },
                                isEnabled: enabled, isRecent: recentSet.contains(d.id))
        }
        titles = entries.map(\.displayTitle)
        titleStarts = entries.map { $0.displayTitle.utf8.count - $0.title.utf8.count }
        query = ""
        // A row picked before a removal that never fired `.onDisappear` must not run on a later close.
        pendingID = nil
        isShowing = true
        rank()
    }

    func hide() {
        guard isShowing else { return }
        isShowing = false
        query = ""
        rows = []
        entries = []
        titles = []
        titleStarts = []
        storedRecents = []
        recentCount = 0
        selected = 0
    }

    func setQuery(_ new: String) {
        guard isShowing, new != query else { return }
        query = new
        rank()
    }

    /// Moves over every row, disabled ones included; stops at both ends.
    func move(_ step: Int) {
        guard !rows.isEmpty else { return }
        selected = min(max(selected + step, 0), rows.count - 1)
    }

    /// Return: runs the selected row.
    func submit() {
        guard rows.indices.contains(selected) else { hide(); return }
        run(row: selected)
    }

    /// Closes the palette, then runs the row's command through the registry, which looks the id up again and re-checks
    /// that it is still there and enabled (a stale row just closes the palette).
    func run(row index: Int) {
        guard rows.indices.contains(index) else { hide(); return }
        // An unavailable command does nothing and the palette stays open (the flag is the one the user saw at open).
        guard rows[index].isEnabled else { selected = index; return }
        pendingID = rows[index].id
        hide()
    }

    /// Runs the command a row picked, once the panel has left the frame (its `.onDisappear`). By then the frame that
    /// dropped the palette's field has restored focus (`.restoresFocusOnDismiss()`), so the command meets the focus a
    /// keyboard shortcut would and any focus it claims is applied after, not before, that restore.
    func runPending() {
        guard let id = pendingID else { return }
        pendingID = nil
        // Enabled as of opening, not now: on the frame that removed the panel the code view's focus change has not
        // reached `focusedCodePane` yet, so a command that needs the editor's focus (Find) would read disabled.
        registry?.run(id: id, checkingEnabled: false)
    }

    private func rank() {
        if query.isEmpty {
            rankEmpty(recents: storedRecents)
            selected = recentCount > 0 ? 0 : -1
            return
        }
        recentCount = 0
        selected = 0
        let entries = entries, starts = titleStarts
        // Unavailable commands rank below every available one; a match in the title beats one that needs the category.
        let hits = FuzzyMatch.topIndices(query: query, in: titles, limit: Self.rowLimit, bonus: {
            (entries[$0].isRecent ? FuzzyMatch.recentBonus : 0) - (entries[$0].isEnabled ? 0 : Self.unavailablePenalty)
        }, titleStart: { starts[$0] })
        rows = hits.map { row(entries[$0.index], matched: $0.matched) }
    }

    /// Larger than any match score plus the title bonus.
    nonisolated static let unavailablePenalty = 100_000

    /// Up to five recents (newest first, unknown ids skipped), then everything else by category and title.
    private func rankEmpty(recents: [String]) {
        var byID: [String: PaletteEntry] = [:]
        for e in entries { byID[e.id] = e }
        var lead: [PaletteEntry] = []
        var seen = Set<String>()
        for id in recents where lead.count < Self.recentLimit {
            if let e = byID[id], seen.insert(id).inserted { lead.append(e) }
        }
        let rest = entries.filter { !seen.contains($0.id) }.sorted {
            if $0.isEnabled != $1.isEnabled { return $0.isEnabled }
            if $0.category != $1.category { return $0.category < $1.category }
            return $0.title < $1.title
        }
        recentCount = lead.count
        rows = Array((lead + rest).prefix(Self.rowLimit)).map { row($0, matched: []) }
    }

    private func row(_ e: PaletteEntry, matched: [Range<Int>]) -> PaletteRow {
        PaletteRow(id: e.id, displayTitle: e.displayTitle, matched: matched, shortcutText: e.shortcutText,
                   isEnabled: e.isEnabled, isRecent: e.isRecent)
    }
}
