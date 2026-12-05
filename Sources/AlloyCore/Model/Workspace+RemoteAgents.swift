import Foundation

/// Agent sessions of a project on another host. They run there and outlive this window: a launch asks the host to start the
/// session, closing the window or quitting detaches from it (`DetachingTransport`), and opening the window again attaches to
/// whatever still runs (`attachRemoteSession`). Stopping a session ends it.
extension Workspace {
    /// Ends this Mac's hold on `transport` during a launch or attach that did not finish. For a session on another host (R22) only the
    /// user's Stop ends it there; a quit, or anything else, only lets go of it and it runs on. A local one is stopped as ever.
    func release(_ transport: any SessionTransport, sessionID: UUID) async {
        guard host.id != .local else { await transport.stopAndWait(timeout: .seconds(3)); return }
        if userStoppedSessions.contains(sessionID) {
            await transport.terminate()
        } else if let detachable = transport as? any DetachingTransport {
            await detachable.detach()
        }
    }

    /// Ends the transport of a session that is about to be started again (a setting changed, a restart): on another host it is
    /// stopped there so the new start does not find it running; a local one is stopped as ever. Not a user's Stop, not a quit.
    func endForReplacement(_ transport: any SessionTransport) async {
        if host.id != .local { await transport.terminate() } else { await transport.stopAndWait(timeout: .seconds(3)) }
    }

    /// Forwards the events of `stream` to `s`. A project on another host goes through `handleRemote`; a local one is untouched.
    func consume(_ stream: AsyncStream<ProcessEvent>, of s: Session) -> Task<Void, Never> {
        let remote = host.id != .local
        return Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { return }
                if remote { await self.handleRemote(event, session: s) } else { self.handle(event, session: s) }
            }
        }
    }

    /// One event of a session on another host. A gap marker reloads the transcript; until the transcript's own events are behind
    /// us the filter drops the ones it already shows.
    private func handleRemote(_ event: ProcessEvent, session s: Session) async {
        if case .message(.ignored(let type)) = event, type == RemoteReplay.gapMarker {
            await reloadAfterGap(s)
            return
        }
        guard var filter = remoteReplayFilters[s.id] else { handle(event, session: s); return }
        let shown = filter.filter(event)
        remoteReplayFilters[s.id] = filter.isActive ? filter : nil
        for event in shown { handle(event, session: s) }
    }

    /// The host's replay ring no longer reached back to what this Mac had seen: the session's transcript, which the host's agent
    /// keeps whole, is read again in place of what the chat holds, and the stream goes on live (the transport skips the ring's
    /// replay and re-sends the prompts still waiting).
    private func reloadAfterGap(_ s: Session) async { await reloadChat(s) }

    /// Rebuilds the chat of `s` from its transcript, to be followed by the host's live stream: what the chat held is replaced, and the
    /// ids the transcript has are remembered so the stream does not show them again.
    func reloadChat(_ s: Session) async {
        s.transcript = Transcript(projectRoot: projectRoot)
        remoteReplayFilters[s.id] = nil
        historyLoads[s.id] = nil
        historyPending.insert(s.id)
        await loadHistory(s.id, forStream: true)
    }

    /// "Reopen here": the prompts another Mac answered while it had the project are gone from the host's pending list, so the cards this
    /// window still shows for them are withdrawn. `pending` returns the request ids the host still waits on for a session (nil when it
    /// could not be asked: that session's cards stay).
    public func reconcileRemotePrompts(pending: (UUID) async -> Set<String>?) async {
        guard host.id != .local else { return }
        for id in Array(live.keys) {
            guard let s = session(id), let keep = await pending(id) else { continue }
            // This Mac's own approval cards (`acp-fs-<n>`, a forwarded protected write waiting here) are never in the host's list: they stay.
            let cancelled = s.transcript.cancelPendingPrompts(except: keep, isKept: { $0.hasPrefix("acp-fs-") && !$0.hasPrefix("acp-fs-h") })
            for requestID in cancelled { promptInputs.removeValue(forKey: requestID) }
            if s.status == .awaitingPermission, !s.hasPendingPermission { s.status = .working }
        }
    }

    /// `agent.leadingContext` from the host: the overlap notes the agent's next prompt starts with (once per turn, as a local one's).
    public func remoteLeadingContext(session: UUID) -> String? { takeACPOverlapContext(for: session) }

    /// Whether the project's store has loaded (a remote one can fail to load while the link is down).
    public var remoteStoreLoaded: Bool { loaded }

    /// The restored session `id`, for a window that attaches it.
    public func restoredSession(_ id: UUID) -> Session? { session(id) }

    /// Freezes the tool scopes `remoteToolCall` answers `s` from (see `remoteLaunchScopes`). A launch records its own; a session
    /// found running on the host after a restart has none recorded, so it takes what the settings give now.
    func freezeRemoteScopes(for s: Session) {
        let scopes = toolScopes(for: s)
        if scopes.isEmpty { remoteLaunchScopes.removeValue(forKey: s.id) } else { remoteLaunchScopes[s.id] = scopes }
    }

    /// The scopes a session found running after a restart launched with, from its record; a record without them (from before they were
    /// kept) takes what the settings give now.
    func restoreRemoteScopes(for s: Session) {
        guard let names = records.first(where: { $0.id == s.id })?.launchScopes else { freezeRemoteScopes(for: s); return }
        let scopes = Set(names.compactMap(MCPToolScope.init(recordName:)))
        if scopes.isEmpty { remoteLaunchScopes.removeValue(forKey: s.id) } else { remoteLaunchScopes[s.id] = scopes }
    }

    /// Attaches a restored session whose agent still runs on the host: the transport attaches to its stream (live from now, the
    /// prompts it still waits on first), and only then is the chat read, in place of any read made before (the restore's own, a
    /// selection's): the transcript then holds everything that happened before the attach, and what it and the stream both show
    /// is shown once (`RemoteReplayFilter`). Nothing is launched; `.initialize` is not sent again. A session that is not running
    /// there stays dormant.
    ///
    /// A quit meanwhile only lets go of the session (it runs on); the user's Stop meanwhile ends it (`release`).
    public func attachRemoteSession(_ id: Session.ID, transport: any SessionTransport) async {
        guard host.id != .local, !isShuttingDown, let s = session(id), s.status == .dormant, live[id] == nil else { return }
        userStoppedSessions.remove(id)
        s.status = .starting
        defer {
            stoppedDuringLaunch.remove(id)
            userStoppedSessions.remove(id)
        }
        let stream: AsyncStream<ProcessEvent>
        do { stream = try await transport.start() } catch {
            // The host may have started the session before the failure: a Stop the user pressed meanwhile is sent all the same.
            if userStoppedSessions.contains(id) { await transport.terminate() }
            if s.status == .starting { s.status = .dormant }
            noteQueuedMessagesNotSent(of: s)
            return
        }
        if isShuttingDown || s.status != .starting {
            await release(transport, sessionID: id)
            return
        }
        restoreRemoteScopes(for: s)
        // A read of the chat that began before the attach may still be running (a selection's); it is waited for, then replaced.
        await historyLoads[id]?.value
        if s.hasConversation {
            await reloadChat(s)
            reshowQueuedMessages(of: s)  // a message sent while the attach ran: the rebuilt chat lacks its bubble
        }
        if isShuttingDown || s.status != .starting {
            await release(transport, sessionID: id)
            return
        }
        s.status = .idle
        live[id] = (transport, consume(stream, of: s))
        await deliverQueuedAfterAttach(s, transport: transport)
    }
}
