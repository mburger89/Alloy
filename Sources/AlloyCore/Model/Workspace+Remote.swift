import Foundation

/// Whether the machine a project lives on can be used now. A local project is `.local`, for good. A remote one starts
/// `.online` and follows its connection: U2 passes `RemoteConnection.state` and `RemoteHost.takenOver` through
/// `Workspace.setRemoteAvailability` (this type mirrors them, so AlloyCore does not import AlloyRemote).
public enum RemoteAvailability: Equatable, Sendable {
    case local, online
    /// The link is down; `reason` is what read-only editors and refused actions show ("Reconnecting to <host>…").
    case offline(reason: String)
    /// Another Mac has the project open; `by` is its name.
    case takenOver(by: String)
}

extension RemoteAvailability {
    /// The case name only (no reason or Mac name), for the public log.
    public var logName: String {
        switch self {
        case .local: "local"
        case .online: "online"
        case .offline: "offline"
        case .takenOver: "takenOver"
        }
    }
}

/// A write a remote workspace refused because its host cannot be used now (offline or taken over).
public struct RemoteReadOnly: Error, LocalizedError, Equatable, Sendable {
    public var reason: String
    public init(reason: String) { self.reason = reason }
    public var errorDescription: String? { reason }
}

/// What a remote workspace holds back while its host cannot be used. A local workspace never changes it.
struct RemoteSuspension {
    /// A document made read-only by going offline, with what it was before.
    struct Held {
        let doc: EditorDocument
        let state: DocState
        let bufferReadOnly: Bool
    }
    /// From going offline or taken over until the reconnect re-sync has finished. Work that would read a transport
    /// failure as "file gone" or "empty project" (outside-edit processing, store loading and writing, rescans and the
    /// restore's existence checks) waits while it is true.
    var suspended = false
    /// Bumped by every `setRemoteAvailability` call; see `noteHostFailure`.
    var epoch = 0
    var held: [String: Held] = [:]
    /// The newest reconnect re-sync; an older one stops at its next step.
    var resyncGeneration = 0
    /// "Reopen here" holds the re-sync's outside step (the stamp check and the flush of queued file changes) until the while-away import
    /// has run, so an agent's write the other Mac never saw is recorded as the session's, not as an outside edit.
    var holdOutside = false
    /// The generation of the re-sync that stopped at the hold; `releaseOutsideAfterImport` runs its rest, only while it is still the newest.
    var resyncParked: Int?
    /// The store load was skipped or abandoned for want of the host: the re-sync runs it.
    var storeLoad = false
    /// The restore's file checks were skipped: the saved tabs and open folders, checked by the re-sync.
    var restoreChecks: (files: Set<String>, folders: [String])?
    /// Tabs whose file could not be read, perhaps because the link was down: read again by the re-sync.
    var unreadable: Set<String> = []
}

/// Offline mode and takeover of a remote workspace.
///
/// Going offline or taken over makes every editable document read-only (remembering its state), pauses autosave and
/// suspends the work listed on `RemoteSuspension.suspended`. Saves, reverts, edits to closed files and git writes refuse
/// with the reason; unsaved buffers are kept in memory. Coming back online re-syncs (`resync`): each open file's stamp is
/// compared (a moved file goes through the outside-edit flow, so a conflict is merged and noticed, never overwritten), the
/// documents get their states back, autosave resumes and flushes (each save checks the stamp, so it merges too), and
/// the suspended work runs once.
///
/// The availability rule: U2's `setRemoteAvailability` calls set it, except that taken over stays until `.online`
/// ("Reopen here"), whatever the link does meanwhile. The workspace also changes it itself when one of its own host
/// calls fails and no `setRemoteAvailability` call came in since that call began: `HostAccessError.takenOver` makes it
/// `.takenOver`, and `HostUnavailable` makes an `.online` one `.offline`. A later U2 call always wins.
extension Workspace {
    /// The read-only reason while a remote project's link is down.
    public static func reconnectingReason(to alias: String) -> String { "Reconnecting to \(alias)\u{2026}" }
    /// The read-only reason while another Mac has the project.
    public nonisolated static func takenOverReason(by mac: String) -> String { "This project is open on \(mac)" }

    /// Why the window is read-only now; nil when it is not (local, or online).
    public var remoteReadOnlyReason: String? {
        switch remoteAvailability {
        case .local, .online: nil
        case .offline(let reason): reason
        case .takenOver(let by): Self.takenOverReason(by: by)
        }
    }

    /// For a remote project's `GitService`: refuses writes while read-only and hears of a write the host could not
    /// make. Nil for a local project, whose git writes never wait for it.
    public var gitWriteGate: GitWriteGate? {
        guard host.id != .local else { return nil }
        // A workspace that is gone refuses: nothing may write for a window that no longer exists.
        return GitWriteGate(begin: { @MainActor [weak self] in
                                guard let self else { return ("This project's window is closed", 0) }
                                return (self.remoteReadOnlyReason, self.remoteState.epoch)
                            },
                            hostFailed: { @MainActor [weak self] epoch, refusal in
                                self?.noteHostFailure(refusal ?? HostUnavailable(), epoch: epoch)
                            })
    }

    /// U2 calls this on every connection change. A local workspace ignores it (it stays `.local`), as does `.local`.
    ///
    /// Precondition for `.online`: the host can be written again by this Mac. U2 passes it only once the re-attach has
    /// succeeded (`RemoteConnection.state == .connected` and the root is not on `RemoteHost.takenOver`), or after "Reopen
    /// here" re-attached with `takeOver: true`. `.online` starts the reconnect re-sync, which writes (flushed saves,
    /// deferred store persists). An `.online` while already online runs any store persist a late host failure deferred.
    public func setRemoteAvailability(_ availability: RemoteAvailability) {
        guard host.id != .local, availability != .local else { return }
        remoteState.epoch += 1
        // Taken over stays read-only until the user re-opens the project here, which ends with `.online`.
        if case .takenOver = remoteAvailability, case .offline = availability { return }
        if availability == .online, remoteAvailability == .online, !remoteState.suspended, storePersistDeferred, loaded {
            runDeferredPersists()
        }
        changeRemoteAvailability(to: availability)
    }

    /// The epoch a host call starts in, for `noteHostFailure`.
    package var remoteEpoch: Int { remoteState.epoch }

    /// A host call that began in `epoch` failed with `error`: see the availability rule above.
    package func noteHostFailure(_ error: any Error, epoch: Int) {
        guard host.id != .local, epoch == remoteState.epoch else { return }
        if let access = error as? HostAccessError, case .takenOver(let by) = access {
            changeRemoteAvailability(to: .takenOver(by: by ?? "another Mac"))
        } else if error is HostUnavailable, remoteAvailability == .online, case .remote(let alias) = host.id {
            changeRemoteAvailability(to: .offline(reason: Self.reconnectingReason(to: alias)))
        }
    }

    /// True for the errors that say the host cannot be used now (the link, or another Mac's takeover), not that a file
    /// is missing or unwritable.
    nonisolated static func isHostFailure(_ error: any Error) -> Bool {
        if error is HostUnavailable { return true }
        if let access = error as? HostAccessError, case .takenOver = access { return true }
        return false
    }

    /// Runs a host call begun in `epoch`; a host failure it throws is noted (see `noteHostFailure`) and rethrown.
    package func hostCall<T>(epoch: Int, _ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch {
            noteHostFailure(error, epoch: epoch)
            throw error
        }
    }

    /// A remote window's saves before it closes: each dirty file (not an Untitled one) is saved once, as `saveAll` does,
    /// and the paths still unsaved come back, sorted: every dirty one while the window is read-only (nothing can reach the
    /// host), else those whose save threw or left them dirty. Empty when everything reached the host.
    public func saveForClosing() async -> [String] {
        var unsaved: [String] = []
        for path in documents.keys.sorted() where untitledNumbers[path] == nil && documents[path]?.isDirty == true {
            do { try await save(path) } catch { unsaved.append(path); continue }
            if documents[path]?.isDirty == true { unsaved.append(path) }
        }
        return unsaved
    }

    /// Throws `RemoteReadOnly` while the window is read-only.
    func refuseWhileRemoteReadOnly() throws {
        if let reason = remoteReadOnlyReason { throw RemoteReadOnly(reason: reason) }
    }

    /// A shared store write failed: a host failure keeps the persist for the reconnect; anything else is reported.
    func storeWriteFailed(_ error: any Error, epoch: Int, _ message: String) {
        guard Self.isHostFailure(error) else { report(message); return }
        storePersistDeferred = true
        noteHostFailure(error, epoch: epoch)
    }

    private func changeRemoteAvailability(to availability: RemoteAvailability) {
        guard availability != remoteAvailability else { return }
        let wasReadOnly = remoteReadOnlyReason != nil
        let wasTakenOver = if case .takenOver = remoteAvailability { true } else { false }
        let was = remoteAvailability.logName
        remoteAvailability = availability
        // Once per change (never per call: an unchanged availability returned above). The host and Mac names stay private.
        if case .remote(let alias) = host.id {
            switch availability {
            case .offline where was == "offline":
                // Still offline, for another reason (connecting, then reconnecting): detail only.
                AlloyLog.logger(.remote).debug("workspace offline (reason changed) on \(alias, privacy: .private)")
            case .takenOver(let by):
                AlloyLog.logger(.remote).notice(
                    "workspace \(was, privacy: .public) -> takenOver on \(alias, privacy: .private) by \(by, privacy: .private)")
            default:
                AlloyLog.logger(.remote).notice(
                    "workspace \(was, privacy: .public) -> \(availability.logName, privacy: .public) on \(alias, privacy: .private)")
            }
        }
        // The other Mac may have written the shared store meanwhile: the re-sync loads it again before anything persists.
        if wasTakenOver, remoteReadOnlyReason == nil { reloadStoreAfterTakeover() }
        if let reason = remoteReadOnlyReason { suspendForRemote(reason: reason) } else if wasReadOnly { beginResync() }
    }

    // MARK: Going read-only

    private func suspendForRemote(reason: String) {
        remoteState.suspended = true
        remoteState.resyncGeneration += 1
        autosave.paused = true
        for doc in documents.values { holdForRemote(doc, reason: reason) }
    }

    /// Makes an editable document read-only with `reason`, remembering its state (a held one takes the new reason). An
    /// Untitled buffer stays editable: it never touches the host until Save As, which refuses while read-only.
    func holdForRemote(_ doc: EditorDocument, reason: String) {
        guard !doc.isUntitled else { return }
        if let held = remoteState.held[doc.path], held.doc === doc { doc.state = .readOnly(reason: reason); return }
        guard doc.state == .editable else { return }
        remoteState.held[doc.path] = RemoteSuspension.Held(doc: doc, state: doc.state, bufferReadOnly: doc.buffer.isReadOnly)
        doc.state = .readOnly(reason: reason)
        doc.buffer.isReadOnly = true
    }

    // MARK: Coming back

    private func beginResync() {
        remoteState.resyncGeneration += 1
        let generation = remoteState.resyncGeneration
        track { [weak self] in await self?.resync(generation) }
    }

    /// The reconnect re-sync. Each step stops when the link drops again (a newer generation) or the window closes.
    private func resync(_ generation: Int) async {
        func current() -> Bool { remoteState.resyncGeneration == generation && !isShuttingDown }
        // The store first, so what the re-stamp records lands on the loaded ledger.
        if remoteState.storeLoad {
            remoteState.storeLoad = false
            await prepareStore()
            guard current() else { return }
        }
        // Corrupt store files a read-only window could not move aside.
        if loaded, !corruptStoreFiles.isEmpty {
            await moveCorruptStoreFilesAside()
            guard current() else { return }
        }
        // Held for the while-away import ("Reopen here"): the store is loaded; the rest runs when the import is done.
        if remoteState.holdOutside { remoteState.resyncParked = generation; return }
        await resyncOutside(generation)
    }

    /// Asks the next re-sync to stop after the store load and wait for `releaseOutsideAfterImport` (see `RemoteSuspension.holdOutside`).
    /// Call before the availability goes `.online`; always pair it with a release.
    public func holdOutsideForImport() { remoteState.holdOutside = true }

    /// Ends the hold: a re-sync that stopped at it goes on with the outside step now (in a task of its own, never inside the import).
    public func releaseOutsideAfterImport() {
        remoteState.holdOutside = false
        guard let generation = remoteState.resyncParked else { return }
        remoteState.resyncParked = nil
        // The link dropped or the project was taken over meanwhile (a newer generation): this re-sync is over, the window stays read-only
        // and the next `.online` runs a whole one. A newer re-sync that began after the hold ended runs itself.
        guard generation == remoteState.resyncGeneration, !isShuttingDown else { return }
        track { [weak self] in await self?.resyncOutside(generation) }
    }

    /// The re-sync after the store: the open files' stamps, the outside changes, autosave, the rescan and the restore's checks.
    private func resyncOutside(_ generation: Int) async {
        func current() -> Bool { remoteState.resyncGeneration == generation && !isShuttingDown }
        // Every open file's stamp: one that moved goes through the outside-edit flow below, unless it is a save of
        // this buffer that reached the disk while its reply was lost with the link.
        var moved: [String] = []
        for doc in documents.values.sorted(by: { $0.path < $1.path }) where !doc.isUntitled {
            let url = projectRoot.appendingHostPath(doc.path).standardized(for: host)
            let stamp = await host.fs.stamp(url)
            guard current() else { return }
            guard documents[doc.path] === doc, stamp != doc.diskStamp else { continue }
            if let stamp, doc.isDirty, await finishLandedSave(doc, url: url, stamp: stamp) {
                guard current() else { return }
                continue
            }
            guard current() else { return }
            moved.append(doc.path)
        }
        // Editors back as they were.
        for (path, held) in remoteState.held where documents[path] === held.doc {
            held.doc.state = held.state
            held.doc.buffer.isReadOnly = held.bufferReadOnly
        }
        remoteState.held = [:]
        remoteState.suspended = false
        // Outside changes: the moved files, then the events kept while suspended.
        let arrival = autosaveClock.now
        for path in moved {
            recentArrival[path] = arrival
            await processOutsideChange(path, arrival: arrival)
            guard current() else { return }
        }
        if !pendingOutside.isEmpty { await flushOutside() }
        guard current() else { return }
        // Autosave resumes; each save it flushes checks the stamp first and merges a moved file.
        autosave.paused = false
        if storePersistDeferred, loaded { runDeferredPersists() }
        // The root is rescanned (the tree now, or the index before the next search).
        if fileTreeActive { await refreshFileTreeNow() } else { fileIndexStale = true }
        guard current() else { return }
        if let checks = remoteState.restoreChecks {
            remoteState.restoreChecks = nil
            await runRestoreChecks(checks)
            guard current() else { return }
        }
        for path in remoteState.unreadable.sorted() {
            remoteState.unreadable.remove(path)
            await rereadUnreadableTab(path)
            guard current() else { return }
        }
    }

    /// A dirty document whose file moved: if the disk now holds exactly the buffer, a save wrote it before the link
    /// dropped (its reply was lost). It is recorded as that save, as `performSave` would have. True when it was.
    private func finishLandedSave(_ doc: EditorDocument, url: URL, stamp: FileStamp) async -> Bool {
        let snap = doc.buffer.snapshot()
        guard let data = try? await host.fs.read(url, limit: nil) else { return false }
        let same = await Task.detached { Data(snap.utf8(in: 0..<snap.utf8Count)) == data }.value
        guard same, documents[doc.path] === doc, saving[doc.path] == nil else { return false }
        let path = doc.path
        await appendToLedger(path, saved: doc.savedSnapshot, edits: [(.user, String(decoding: data, as: UTF8.self))],
                             group: pendingGroup.removeValue(forKey: path))
        doc.markSaved(snapshot: snap, stamp: stamp)
        autosave.cancel(path)
        saveEpoch[path, default: 0] += 1
        onSaved?(path)
        onDocumentEvent?(.saved(path: path, version: Int(doc.buffer.version)))
        search.noteChanged(path)
        return true
    }

    /// The restore's existence checks, skipped while offline: saved tabs whose file is gone close (only those still
    /// without a document), and open folders that are gone close.
    private func runRestoreChecks(_ checks: (files: Set<String>, folders: [String])) async {
        let found = await Self.existing(files: checks.files, folders: checks.folders, under: projectRoot, fs: host.fs)
        guard !remoteState.suspended else { remoteState.restoreChecks = checks; return }
        for path in checks.files.subtracting(found.files).sorted() where documents[path] == nil {
            for pane in panesHolding(path) { removeTab(path, from: pane) }
            if !holds(path) { tabMessages.removeValue(forKey: path); remoteState.unreadable.remove(path) }
        }
        let gone = Set(checks.folders).subtracting(found.folders)
        if !gone.isEmpty, !expandedFolders.isDisjoint(with: gone) { expandedFolders.subtract(gone) }
    }

    /// Reads a tab that could not show its file again, as a watcher event for it would.
    private func rereadUnreadableTab(_ path: String) async {
        guard holds(path), documents[path] == nil, tabMessages[path] != nil else { return }
        let url = projectRoot.appendingHostPath(path).standardized(for: host)
        let result = await host.fs.readForEditing(url, limit: Self.previewLimit)
        guard holds(path), documents[path] == nil, tabMessages[path] != nil else { return }
        if case .unreadable = result, remoteState.suspended { remoteState.unreadable.insert(path); return }
        tabMessages.removeValue(forKey: path)
        install(result, path: path, url: url)
        await reconcileOnOpen(path, result)
    }

    // MARK: Rescans

    /// The project rescan behind the tree and the search. A remote project's rescan waits while the host cannot be
    /// used, and keeps the current listing when the link dropped during it; false when nothing was replaced.
    func refreshFileIndex() async -> Bool {
        guard host.id != .local else { await fileIndex.refresh(); return true }
        guard !remoteState.suspended else { return false }
        return await fileIndex.refresh(validating: { @MainActor [weak self] in
            guard let self else { return false }
            return !self.remoteState.suspended
        })
    }

    /// The search's refresh of a stale index (see `fileIndexStale`); a refresh that did not run leaves it stale.
    func refreshFileIndexIfStale() async -> Bool {
        guard fileIndexStale else { return false }
        fileIndexStale = false
        if await refreshFileIndex() { return true }
        fileIndexStale = true
        return false
    }
}
