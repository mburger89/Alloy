import Foundation

/// Which agent writes the ledger already has, so none is recorded twice. A write has two ways to reach a Mac: forwarded while
/// attached (`handleForwardedACPWrite` applies and records it) and, when the server could not get an answer and wrote it
/// itself, as a while-away entry (`importWhileAway`). Both name a write by `WhileAwayEntry.key`.
struct WhileAwayKeys {
    static let limit = 4096
    /// Writes applied through a forwarded request; an import of the same write consumes the key.
    private(set) var forwarded: [String] = []
    /// Writes taken in from a while-away log; an import of a log again (a second pass before the clear, or a clear that did not reach
    /// the server) skips them.
    private(set) var imported: [String] = []
    /// The keys of every page imported since the host's log was last cleared. A pass takes all the pages and clears them together, perhaps
    /// only on a later pass (one that can write the ledger), and their keys go then (`cleared`): they existed to skip the same log arriving
    /// again before that clear, and a later write of the same text is a write of its own. Bounded as `imported` is: a key leaves with
    /// the imported key it names (past `limit` the oldest go; the ledger's own check still keeps a repeat from being recorded twice).
    private(set) var uncleared: Set<String> = []

    mutating func noteForwarded(_ key: String) { _ = Self.add(key, to: &forwarded) }
    mutating func noteImported(_ key: String) {
        // A key imported twice leaves `uncleared` only with its last copy, or `cleared` would leave the newer copy in `imported` for good.
        for dropped in Self.add(key, to: &imported) where !imported.contains(dropped) { uncleared.remove(dropped) }
    }
    mutating func noteBatch(_ keys: [String]) { uncleared.formUnion(keys) }
    /// The host cleared what was imported: its keys are dropped.
    mutating func cleared() {
        imported.removeAll { uncleared.contains($0) }
        uncleared = []
    }
    /// The ledger was replaced by the store's (a takeover ended): what memory imported may not be in it, so the log is judged against
    /// that ledger again (`importWhileAway` skips what it holds).
    mutating func forgetImported() {
        imported = []
        uncleared = []
    }
    func wasImported(_ key: String) -> Bool { imported.contains(key) }

    /// True when a forwarded write of this key is waiting to be matched; it is matched (once).
    mutating func consumeForwarded(_ key: String) -> Bool {
        guard let index = forwarded.firstIndex(of: key) else { return false }
        forwarded.remove(at: index)
        return true
    }

    /// Appends `key`; returns the oldest keys dropped to stay within `limit`.
    private static func add(_ key: String, to keys: inout [String]) -> [String] {
        keys.append(key)
        guard keys.count > limit else { return [] }
        let dropped = Array(keys.prefix(keys.count - limit))
        keys.removeFirst(dropped.count)
        return dropped
    }
}

extension Workspace {
    // MARK: Forwarded requests (the server's agent asks while this Mac is attached)

    /// The files handler for `session`: the same `ACPSessionFiles` a local agent gets, so buffers, overlap, claims, protected-path
    /// approval and the ledger behave as they do locally.
    private func forwardedFiles(for session: UUID) async -> (ACPSessionFiles, ACPPathPolicy) {
        let policy: ACPPathPolicy
        if let cached = acpForwardedPolicy { policy = cached } else {
            policy = host.id == .local ? ACPPathPolicy(root: projectRoot) : await ACPPathPolicy.make(root: projectRoot, fs: host.fs)
            acpForwardedPolicy = policy
        }
        return (ACPSessionFiles(workspace: self, session: session, policy: policy, fs: host.fs), policy)
    }

    /// `acp.fs.read` from the server: the text of `path` as the agent should see it (an open buffer's unsaved text included).
    public func handleForwardedACPRead(session: UUID, path: String, line: Int?, limit: Int?) async throws -> String {
        let (files, _) = await forwardedFiles(for: session)
        return try await files.readTextFile(path: path, line: line, limit: limit)
    }

    /// `acp.fs.write` from the server: applies the write like a local agent's (approval for a protected path, overlap advice,
    /// ledger, open buffer) and remembers it, so a while-away entry of the same write (the server wrote it again because the
    /// answer to this request was lost) is not recorded a second time.
    public func handleForwardedACPWrite(session: UUID, path: String, content: String) async throws {
        let (files, policy) = await forwardedFiles(for: session)
        // Resolved before the write, as the files handler does: the key names the file as the project knows it.
        let resolved = host.id == .local ? policy.resolve(path) : await policy.resolve(path, fs: host.fs)
        try await files.writeTextFile(path: path, content: content)
        if case .success(let url) = resolved, let rel = policy.relative(url) {
            let entry = WhileAwayEntry(sessionID: session, path: rel, date: now(), beforeSHA256: nil, afterSHA256: WhileAwayEntry.hash(content))
            whileAwayKeys.noteForwarded(entry.key)
        }
    }

    // MARK: While-away log

    /// The host's while-away log was cleared of the batch last imported (`agent.whileAwayClear` succeeded): the keys that told a repeat of
    /// that batch from a new write are dropped (the clear is what ends a key's life; one that did not reach the host leaves them).
    public func whileAwayCleared() { whileAwayKeys.cleared() }

    /// Takes in what agents wrote on the server while this Mac was away: each entry becomes an edit of its session in the ledger
    /// and an open buffer of the file hears of it (a clean one follows the disk; one with unsaved typing is merged and the overlap
    /// is reported, the Mac's text kept; never a silent overwrite). An entry already known, by `(session, path, afterSHA256)`,
    /// is skipped: one this Mac applied itself through a forwarded request, or one imported before. An entry whose texts the
    /// server dropped (a log past its size cap) is read from the disk, when the disk still holds what the entry says.
    ///
    /// The import is asynchronous: each entry is applied by a tracked task that reads the disk first. A caller that clears the
    /// server's log afterwards (`agent.whileAwayClear`) must `settle()` first, or a clear could outrun entries not yet applied.
    /// An entry whose file's ledger text changed while its task read the disk (a write forwarded meanwhile got there first) is
    /// skipped, so the import never moves the ledger back to older text.
    public func importWhileAway(_ entries: [WhileAwayEntry]) {
        guard !isShuttingDown else { return }
        let seen = whileAwayKeys
        whileAwayKeys.noteBatch(entries.map(\.key))
        // The entries of one file are taken in together, in the order they were made, so each session keeps its own edit.
        var order: [String] = []
        var groups: [String: [WhileAwayEntry]] = [:]
        for entry in entries {
            let key = entry.key
            if seen.wasImported(key) { continue }
            // Only a write the server made after a failed forward can be one this Mac already applied; a genuine detached write of
            // the same text is not.
            if entry.afterForward == true, whileAwayKeys.consumeForwarded(key) { whileAwayKeys.noteImported(key); continue }
            whileAwayKeys.noteImported(key)
            if groups[entry.path] == nil { order.append(entry.path) }
            groups[entry.path, default: []].append(entry)
        }
        for path in order {
            guard let group = groups[path] else { continue }
            let url = projectRoot.appendingHostPath(path).standardized(for: host)
            track { [weak self] in await self?.applyAwayChecked(group, url: url) }
        }
    }

    /// Records the entry as its session's edit (with its tool use, for a Claude session's), unless the ledger already holds it: that tool
    /// use's edit of the file (a replayed tool result got there first), or the session's edit of the file made at the entry's moment (an
    /// earlier import of the same log, whose clear never happened: a crash, or a window that went read-only first). The same edit is never
    /// recorded twice, an ACP agent's (which has no tool use) included.
    private func applyAway(_ entry: WhileAwayEntry, after: String, url: URL) {
        guard !isShuttingDown else { return }
        if let tool = entry.toolUseID, ledger.edits(ofToolUse: tool).contains(where: { $0.path == entry.path }) { return }
        if ledger.files[entry.path]?.edits.contains(where: { $0.author == .session(entry.sessionID) && $0.date == entry.date }) == true { return }
        recordAgentWrite(by: session(entry.sessionID), author: .session(entry.sessionID), rel: entry.path, url: url, content: after,
                         before: entry.before, isCreate: entry.beforeSHA256 == nil, date: entry.date, toolUseID: entry.toolUseID)
    }

    /// Records the entries of one file (in the order they were made) only when the disk still holds what the last of them wrote (by
    /// hash), each with its own text (or, for the last, the disk's when the server dropped it). Two sessions that wrote the file while
    /// away therefore each get their own edit, though the disk holds only the last writer's text. If the disk holds something else, each
    /// entry is judged alone as before: the ledger is never moved back to a state the file no longer has. An open buffer still follows
    /// the disk.
    private func applyAwayChecked(_ group: [WhileAwayEntry], url: URL) async {
        guard let last = group.last else { return }
        // The ledger's text before the read: if it differs afterwards, something else recorded this file meanwhile.
        let ledgerText = ledger.files[last.path]?.text.text
        let data = try? await host.fs.read(url, limit: Self.acpReadLimit)
        guard ledger.files[last.path]?.text.text == ledgerText else { return }
        let disk = data.flatMap { String(data: $0, encoding: .utf8) }
        let diskHash = disk.map(WhileAwayEntry.hash)
        var recorded = false
        for (index, entry) in group.enumerated() {
            let isLast = index == group.count - 1
            if diskHash == last.afterSHA256, !isLast, let after = entry.after {
                applyAway(entry, after: after, url: url)  // an earlier writer's edit on the way to the text the disk holds
                recorded = true
            } else if let disk, diskHash == entry.afterSHA256 {
                applyAway(entry, after: entry.after ?? disk, url: url)
                recorded = true
            }
        }
        if !recorded, documents[last.path] != nil { syncOpenBuffer(last.path, by: session(last.sessionID)) }
    }
}
