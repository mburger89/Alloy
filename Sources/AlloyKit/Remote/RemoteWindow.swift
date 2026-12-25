import AlloyCore
import AlloyRemote
import AlloyRPC
import Foundation
import Observation

/// One remote project window: its `RemoteConnection`, the `Workspace` over the connection's `RemoteHost`, and the bridge
/// between them. It passes the connection's state and the host's takeovers to `Workspace.setRemoteAvailability`, and it is
/// what the banner, the title badge and Stop Server read.
///
/// The availability rule. Online only when the connection is `.connected` and the host owns the root
/// (`RemoteHost.owns(root:)`: attached, not taken over, and its re-attach after the last reconnect did not fail), or after
/// "Reopen here" (an `attach` that succeeded). A reconnect re-attaches inside `RemoteHost.replace`, which records a refused
/// re-attach (and publishes it on `takenOver`) or a failed one (retried; `reattached` says when it worked) before it
/// returns, and the state turns `.connected` only after that: so the link coming back never makes the window online
/// before the re-attach result is known. Every other state is offline with its reason; a takeover is `.takenOver(by:)`.
///
/// A window that goes offline by itself on a live link. The workspace turns itself offline when one of its own host calls
/// fails with `HostUnavailable` (a save that ran out its time on a slow relay, a stalled daemon), which the connection's
/// state does not show: it stays `.connected`, so nothing above would bring the window back. So the window also follows
/// the workspace's availability: offline while connected and owning the root, it pings the host once
/// (`RemoteConnection.probeLink`, 3 s). An answer applies the state again (online); no answer closes the link, and the
/// normal reconnect runs. Retry now in that state does the same.
@MainActor @Observable
public final class RemoteWindow {
    /// What the banner shows: the line and up to two buttons.
    public struct Banner: Equatable, Sendable {
        public enum Action: Equatable, Sendable {
            case retryNow, retry, reconnect, reopenHere, retryStop, retrySessions, dismiss
            /// The offer to keep sessions running after logout (Linux servers): turn it on, decline it, or copy the sudo command.
            case keepRunning, notNow, copyCommand

            public var title: String {
                switch self {
                case .retryNow: "Retry now"
                case .retry, .retryStop, .retrySessions: "Retry"
                case .dismiss: "Dismiss"
                case .reconnect: "Reconnect"
                case .reopenHere: "Reopen here"
                case .keepRunning: "Keep running"
                case .notNow: "Not now"
                case .copyCommand: "Copy"
                }
            }
        }
        public var text: String
        public var action: Action?
        public var alternate: Action?

        public init(text: String, action: Action?, alternate: Action? = nil) {
            self.text = text; self.action = action; self.alternate = alternate
        }

        /// The first button's title.
        public var actionTitle: String? { action?.title }
    }

    /// What `open` ended with.
    public enum OpenOutcome: Sendable {
        case opened(Workspace)
        /// The connection or the first attach failed before the window had a project: show the Connect error.
        case failed(ConnectFailure)
        /// The window closed (or `close` ran) first.
        case cancelled
    }

    /// Connect attempts `open` makes before it shows the last error instead (an error that retrying cannot fix stops at once).
    public static let openAttempts = 3

    public let target: RemoteTarget
    public let connection: RemoteConnection
    public private(set) var workspace: Workspace?
    /// While `open` runs: what the chooser shows ("Connecting to <host>…", or the last error and "Retrying…").
    public private(set) var openProgress: String?
    /// Stop Server's confirmation is showing.
    public var confirmingStop = false
    /// How many sessions (shells and agents) run on the server, as of the last time Stop Server asked; nil until it knows.
    public private(set) var runningSessions: Int?
    /// Stop Server Sessions' confirmation is showing, for this many sessions.
    public private(set) var confirmingStopSessions: Int?
    /// Stop Server Sessions found nothing to stop: the "No sessions are running" alert is showing.
    public var noSessionsNotice = false
    /// The last Stop Server Sessions failed: what the banner says and what Retry does.
    public private(set) var sessionsFailure: SessionsFailure?
    public enum SessionsFailure: Equatable, Sendable { case count, stop }
    #if DEBUG
    /// TEST SEAMS (debug builds only): stand in for the daemon's `host.sessions` and `host.stopSessions`. Nothing in the app sets them.
    @ObservationIgnored var sessionCountOverride: (@MainActor (RemoteHost) async throws -> Int)?
    @ObservationIgnored var stopSessionsOverride: (@MainActor (RemoteHost) async throws -> Int)?
    #endif
    /// The last Stop Server could not reach the host: the server was not stopped.
    public private(set) var stopFailed = false
    /// "Reopen here" failed; the reason.
    public private(set) var reopenError: String?
    /// Reconnect after Stop Server: a fresh server is starting, so the window says "Connecting", not "Reconnecting".
    public private(set) var startingFresh = false

    @ObservationIgnored private var streamTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var reopening = false
    /// The ping of an offline window on a live link, while it runs (see the type comment).
    @ObservationIgnored private var probe: Task<Void, Never>?
    /// Pings of an offline window on a live link that have ended (tests).
    @ObservationIgnored private(set) var probesFinished = 0
    /// Every availability this window passed to the workspace, in order (tests).
    @ObservationIgnored private(set) var sent: [RemoteAvailability] = []

    public init(target: RemoteTarget, connection: RemoteConnection) {
        self.target = target
        self.connection = connection
    }

    public var alias: String { target.alias }
    /// The project folder's name.
    public var folderName: String {
        let name = (target.path as NSString).lastPathComponent
        return name.isEmpty ? target.path : name
    }
    /// The OS window title: `<alias>: <folder>`.
    public var windowTitle: String { "\(alias): \(folderName)" }

    // MARK: Opening

    /// Connects, builds the workspace over the connection's host with `makeWorkspace`, attaches its root (taking it over:
    /// the user opened it) and starts following the connection. Up to `openAttempts` connect attempts are made (the
    /// connection's backoff between them; `openProgress` shows the last error meanwhile); after that, or at once for an
    /// error retrying cannot fix, it ends `.failed` and the connection stops. The caller restores the workspace. Nothing
    /// here throws: a failure before the workspace exists is `.failed`.
    public func open(makeWorkspace: (RemoteHost) -> Workspace) async -> OpenOutcome {
        let outcome = await opening(makeWorkspace: makeWorkspace)
        openProgress = nil
        switch outcome {
        case .opened: Self.log.notice("remote window opened")
        case .failed(let failure): Self.log.error("remote window could not open: \(failure.logName, privacy: .public)")
        case .cancelled: Self.log.notice("remote window closed while opening")
        }
        return outcome
    }

    private func opening(makeWorkspace: (RemoteHost) -> Workspace) async -> OpenOutcome {
        openProgress = "Connecting to \(alias)\u{2026}"
        await connection.start()
        var made: Workspace?
        while true {
            if closed { return .cancelled }
            switch connection.state {
            case .connected:
                guard let host = connection.host else { await connection.stop(); return .failed(.other("the connection has no host.")) }
                let workspace = made ?? makeWorkspace(host)
                made = workspace
                // Subscribed before the attach, so a takeover right after it is not missed.
                let takeovers = host.takenOver, reattached = host.reattached
                do {
                    _ = try await host.attach(root: workspace.projectRoot)
                } catch {
                    if closed { return .cancelled }
                    // The link went down meanwhile: try again once it is back.
                    if error is HostUnavailable, connection.state != .connected { continue }
                    await connection.stop()
                    return .failed(.other("couldn't open \(target.path): \(error.localizedDescription)"))
                }
                if closed { return .cancelled }
                adopt(workspace, takeovers: takeovers, reattached: reattached)
                return .opened(workspace)
            case .failed(let error):
                await connection.stop()
                return .failed(ConnectFailure(error))
            case .stopped, .stopping:
                return .cancelled
            case .connecting, .reconnecting:
                if let error = connection.lastError {
                    if connection.failedAttempts >= Self.openAttempts {
                        await connection.stop()
                        return .failed(ConnectFailure(error))
                    }
                    var sentence = ConnectFailure(error).message(alias: alias)
                    if !(sentence.last.map { ".!?".contains($0) } ?? false) { sentence += "." }
                    openProgress = "Can't connect: \(sentence) Retrying\u{2026}"
                }
                await connectionChange()
            }
        }
    }

    /// Follows the connection, the host's takeovers and its late re-attaches from now on.
    private func adopt(_ workspace: Workspace, takeovers: AsyncStream<String>, reattached: AsyncStream<String>) {
        self.workspace = workspace
        installAgents(on: workspace)
        streamTasks = [
            Task { [weak self] in for await by in takeovers { self?.tookOver(by: by) } },
            // A failed re-attach that now worked: the root is owned again, so the window may be online.
            Task { [weak self] in for await _ in reattached { self?.apply() } },
        ]
        follow()
        followAvailability()
        apply()
    }

    /// Re-reads the state after each change, for as long as the window is open.
    private func follow() {
        guard !closed else { return }
        withObservationTracking { _ = connection.state } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                self.apply()
                self.follow()
            }
        }
    }

    /// Watches the workspace's own availability changes, for as long as the window is open (see the type comment).
    private func followAvailability() {
        guard !closed, let workspace else { return }
        withObservationTracking { _ = workspace.remoteAvailability } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                self.probeIfOfflineOnALiveLink()
                self.followAvailability()
            }
        }
    }

    /// Offline while the connection is connected and owns the root: nothing the connection says will change that, so ask the
    /// host whether the link works.
    private func probeIfOfflineOnALiveLink() {
        guard let workspace, !closed, case .offline = workspace.remoteAvailability, connection.state == .connected,
              connection.host?.owns(root: workspace.projectRoot) == true else { return }
        probeLiveLink()
    }

    /// One ping on the live link (one at a time): answered, the state is applied again, which brings an owned root back
    /// online; unanswered, the connection has closed the link and its reconnect drives the window from here.
    private func probeLiveLink() {
        guard probe == nil, !closed else { return }
        Self.log.notice("remote window offline on a live link: pinging the host")
        probe = Task { [weak self] in
            guard let connection = self?.connection else { return }
            let alive = await connection.probeLink()
            guard let self else { return }
            probe = nil
            probesFinished += 1
            if alive {
                Self.log.notice("host answered: the window is online again")
                apply()
            } else {
                Self.log.notice("host did not answer: reconnecting")
            }
        }
    }

    /// Waits for the next change of the connection's state or of its failed attempts.
    private func connectionChange() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            withObservationTracking {
                _ = connection.state
                _ = connection.failedAttempts
            } onChange: {
                Task { @MainActor in continuation.resume() }
            }
        }
    }

    // MARK: Agents

    /// What the daemon can do, as the workspace's gates (terminals, agents, and why agents are off).
    private func applyFeatures(_ host: RemoteHost, to workspace: Workspace) {
        // Written only when changed: these are observed, and `apply` runs on every connection change.
        let agents = host.supportsAgents, terminals = host.features.contains("pty"), needLogin = !host.hostAgentsAvailable
        if workspace.remoteAgentsAvailable != agents { workspace.remoteAgentsAvailable = agents }
        if workspace.remoteTerminalsAvailable != terminals { workspace.remoteTerminalsAvailable = terminals }
        if workspace.remoteAgentsNeedLogin != needLogin { workspace.remoteAgentsNeedLogin = needLogin }
    }

    /// What the daemon could do when this window wired its agent handlers and terminals. Wiring happens once, at open: a daemon that
    /// gains "pty" or "agents" on a later link (it was updated, or logged in) needs a new window, and the banner says so (the
    /// simpler of rewiring a live window and asking for a reopen).
    @ObservationIgnored private var openedFeatures: (terminals: Bool, agents: Bool)?
    private var featureNoticeDismissed = false

    private var featureNotice: String? {
        guard !featureNoticeDismissed, let host = connection.host, let opened = openedFeatures else { return nil }
        let terminals = host.features.contains("pty") && !opened.terminals, agents = host.supportsAgents && !opened.agents
        switch (terminals, agents) {
        case (false, false): return nil
        case (true, false): return "The server now supports terminals. Reopen this window to use them."
        case (false, true): return "The server now supports agents. Reopen this window to use them."
        case (true, true): return "The server now supports terminals and agents. Reopen this window to use them."
        }
    }

    /// A request of the daemon for files cannot be served while this window is read-only because the link is coming back (a reconnect
    /// re-attaches the root before the window is online again): it is answered `clientUnavailable`, a link failure, so the daemon
    /// writes the file itself and logs it, and the while-away import records it. Any other error would be taken as this Mac's own
    /// decision, and the agent's request would fail. A window another Mac has taken over keeps its own refusal.
    @MainActor static func requireServing(_ workspace: Workspace) throws {
        guard workspace.remoteReadOnlyReason != nil else { return }
        if case .takenOver = workspace.remoteAvailability { return }
        throw JSONRPCError(code: HostRPC.ErrorCode.clientUnavailable.rawValue, message: "This Mac is reconnecting")
    }

    /// What this window does for the agents of its project, which run in the host's daemon: it answers the daemon's requests (file
    /// reads and writes, the tools, the hooks, the notes for the next prompt) for the sessions it owns, and once the sessions are
    /// restored it takes in what agents wrote while it was away and attaches the ones still running. A reconnect takes in what
    /// was written while the link was down, before the watches resume.
    private func installAgents(on workspace: Workspace) {
        guard let host = connection.host else { return }
        applyFeatures(host, to: workspace)
        openedFeatures = (host.features.contains("pty"), host.supportsAgents)
        host.handle(.acpFsRead) { [weak workspace] (p: HostRPC.AcpFsReadParams) -> HostRPC.AcpFsReadResult in
            guard let workspace else { throw HostUnavailable() }
            try await Self.requireServing(workspace)
            return HostRPC.AcpFsReadResult(content: try await workspace.handleForwardedACPRead(session: p.sessionID, path: p.path, line: p.line, limit: p.limit))
        }
        // Awaited in the request's own task: a request the daemon cancels (or a link that ends) cancels the approval card too.
        host.handle(.acpFsWrite) { [weak workspace] (p: HostRPC.AcpFsWriteParams) -> HostRPC.Empty in
            guard let workspace else { throw HostUnavailable() }
            try await Self.requireServing(workspace)
            try await workspace.handleForwardedACPWrite(session: p.sessionID, path: p.path, content: p.content)
            return HostRPC.Empty()
        }
        host.handle(.agentLeadingContext) { [weak workspace] (p: HostRPC.AgentLeadingContextParams) -> HostRPC.AgentLeadingContextResult in
            guard let workspace else { throw HostUnavailable() }
            return HostRPC.AgentLeadingContextResult(text: await workspace.remoteLeadingContext(session: p.sessionID))
        }
        host.handle(.mcpCall) { [weak workspace] (p: HostRPC.McpCallParams) -> HostRPC.McpCallResult in
            guard let workspace else { throw HostUnavailable() }
            return HostRPC.McpCallResult(reply: await workspace.remoteToolCall(session: p.sessionID, message: p.message))
        }
        host.handle(.hookCall) { [weak workspace] (p: HostRPC.HookCallParams) -> HostRPC.HookCallResult in
            guard let workspace else { throw HostUnavailable() }
            guard let event = HookEvent(rawValue: p.event) else { return HostRPC.HookCallResult(reply: .object([:])) }
            return HostRPC.HookCallResult(reply: await workspace.remoteHook(session: p.sessionID, event: event, body: p.body))
        }
        // After a reconnect: shells this window closed while the link was down are killed now, then what agents wrote meanwhile is taken in.
        let agents = host.supportsAgents
        host.onReattached { [weak self] _ in
            guard let self else { return }
            await self.retryPendingKills()
            if agents {
                await self.importWhileAway(deadline: self.reconnectImportDeadline)
                await self.retryAttachIfNeeded()
            }
        }
        guard agents else { return }
        workspace.remoteAfterRestore = { [weak self] in await self?.attachAgents() }
        // An import that could not clear the host's log for want of a written ledger tries again when the ledger can be written.
        workspace.remoteLedgerWritable = { [weak self] in
            guard let self, !self.closed, !self.reopening, self.pager?.awaitingLedger == true else { return }
            Task { await self.clearWhileAwayTaken() }
        }
        // The store loaded after the link was back (a reconnect's `.online` re-sync): the sessions it shows can attach now, and an import
        // that could not write the ledger before can clear. Not during "Reopen here": its re-sync loads the store while the while-away
        // import is held, and the reopen itself clears and attaches after that import (import, then watches, then attach).
        workspace.remoteAfterStoreLoad = { [weak self] in
            guard let self, !self.reopening else { return }
            Task { await self.retryAttachIfNeeded() }
            Task { await self.clearWhileAwayTaken() }
        }
    }

    /// After "Reopen here": cards for prompts the other Mac answered meanwhile are withdrawn (the host's pending list is the truth).
    private func reconcilePrompts(host: RemoteHost) async {
        await workspace?.reconcileRemotePrompts { id in
            guard let attached = try? await host.agentAttach(sessionID: id) else { return nil }
            return Set(attached.pending.compactMap { data -> String? in
                if case .message(.controlRequest(let request))? = try? WireCoding.decodeEvent(data) { request.requestID } else { nil }
            })
        }
    }

    /// Kills the shells whose close never reached the server (`Workspace.terminalPendingKills`).
    func retryPendingKills() async {
        await (workspace?.terminalHooksOwner as? TerminalPanelStore)?.retryPendingKills()
    }

    /// The while-away import (see `WhileAwayPager`): the window-open run and a reconnect's never overlap.
    private func importWhileAway(deadline: Duration? = nil, onlyIfOwed: Bool = false) async {
        guard let workspace, let host = connection.host, !closed else { return }
        let root = workspace.projectRoot
        if pager == nil {
            pager = WhileAwayPager(.init(
                // An older daemon serves only the first page (it ignores the cursor): each of its passes is that page, cleared before the next.
                // Asked at each fetch: a reconnect can land on an older daemon while the window stays open, and a cursor sent to it would
                // be ignored (the same page again and again, then a clear of entries that were never fetched).
                fetch: { after in after > 0 && !host.supportsWhileAwayCursor ? [] : try await host.agentWhileAway(root: root, after: after > 0 ? after : nil) },
                apply: { workspace.importWhileAway($0) },
                settle: { await workspace.settle() },
                clear: { [weak self] through in
                    #if DEBUG
                    if let self, self.failNextWhileAwayClears > 0 { self.failNextWhileAwayClears -= 1; throw HostUnavailable() }
                    self?.whileAwayClears.append(through)
                    self?.beforeWhileAwayClear?(through)
                    #endif
                    try await host.agentWhileAwayClear(root: root, through: through)
                    workspace.whileAwayCleared()
                },
                isShuttingDown: { [weak self, weak workspace] in self?.closed != false || workspace?.isShuttingDown != false },
                gate: { [weak self] in await self?.importGate?() },
                persist: { await workspace.persistLedgerBeforeClear() }))
        }
        await pager?.run(deadline: deadline, onlyIfOwed: onlyIfOwed)
    }

    /// An import that ran while the window was read-only (a reconnect's, before `.online`; "Reopen here"'s, held) took every page in but
    /// could not write the ledger, so it cleared nothing (or it was cut off). Once the `.online` re-sync has loaded and written the store,
    /// the log is taken again (nothing is recorded twice), the ledger is written and the log cleared. If the window went read-only again
    /// meanwhile, the entries stay on the host for the next import.
    private func clearWhileAwayTaken() async {
        // Not while the ledger file is blocked: the pass could never write it, and would take the whole log again for nothing.
        guard let workspace, pager?.owesClear == true, !workspace.whileAwayClearIsBlocked else { return }
        await workspace.settle()
        await importWhileAway(deadline: openImportDeadline, onlyIfOwed: true)
    }

    /// A reconnect's import may not hold the reconnect for long: what it has not taken in by then stays on the host for the next attach.
    var reconnectImportDeadline: Duration = .seconds(30)

    #if DEBUG
    /// TEST ONLY: how many of the next `agent.list` calls of the running-session attach fail as an unreachable host would.
    @ObservationIgnored var failNextAgentLists = 0
    /// TEST ONLY: how many of the next `agent.whileAwayClear` calls fail as an unreachable host would (the clear never reaches the host).
    @ObservationIgnored var failNextWhileAwayClears = 0
    /// TEST ONLY: the `through` of each `agent.whileAwayClear` the window sent, oldest first.
    @ObservationIgnored var whileAwayClears: [Int] = []
    /// TEST ONLY: runs just before each `agent.whileAwayClear` is sent, with its `through`.
    @ObservationIgnored var beforeWhileAwayClear: (@MainActor (Int) -> Void)?
    /// TEST ONLY: how many times the running sessions were asked for and attached (`attachRunningSessions`).
    @ObservationIgnored var attachRuns = 0
    #endif

    /// The window-open attach of running sessions could not ask the host (`agent.list` failed): the next reattach asks again.
    @ObservationIgnored private var attachNeedsRetry = false

    private func retryAttachIfNeeded() async { if attachNeedsRetry { await attachRunningSessions() } }

    /// How long the window-open while-away import may take; what it has not taken in by then stays on the host for the next attach.
    var openImportDeadline: Duration = .seconds(30)

    /// The sessions of this project that run on the host and that the window shows as dormant are attached, one after another.
    private func attachRunningSessions() async {
        guard let workspace, let host = connection.host, !closed else { return }
        #if DEBUG
        attachRuns += 1
        #endif
        let root = workspace.projectRoot
        #if DEBUG
        let faulted = failNextAgentLists > 0
        if faulted { failNextAgentLists -= 1 }
        #else
        let faulted = false
        #endif
        guard !faulted, let listed = try? await host.agentList(root: root) else {
            attachNeedsRetry = true  // asked again when the link is back (`onReattached`)
            return
        }
        attachNeedsRetry = false
        for info in listed where info.running {
            // A session the store (not loaded yet: its load failed with the link) has not shown: asked again when the link is back.
            if workspace.restoredSession(info.sessionID) == nil, !workspace.remoteStoreLoaded { attachNeedsRetry = true }
            guard !closed, workspace.restoredSession(info.sessionID)?.status == .dormant else { continue }
            await workspace.attachRemoteSession(info.sessionID, transport: RemoteSessionTransport.attaching(host: host, root: root, sessionID: info.sessionID))
        }
    }

    /// Window open, after the sessions are restored: first what agents wrote while away (so each write is the session's in the
    /// ledger before anything else notices the file changed), then the sessions still running.
    private func attachAgents() async {
        await importWhileAway(deadline: openImportDeadline)
        // The watches start here: behind the import (so none of those writes is first seen as an outside edit), ahead of the
        // sessions' attach, which can take a while.
        workspace?.remoteAfterImport?()
        await attachRunningSessions()
    }

    /// Tests: runs first in every while-away import, so a test can hold the import open while the agent goes on.
    @ObservationIgnored var importGate: (@MainActor () async -> Void)?
    @ObservationIgnored private var pager: WhileAwayPager?

    // MARK: Availability

    private func send(_ availability: RemoteAvailability) {
        guard let workspace else { return }
        sent.append(availability)
        workspace.setRemoteAvailability(availability)
    }

    /// The connection's state, as the workspace's availability.
    private func apply() {
        guard let workspace, !closed else { return }
        if let host = connection.host { applyFeatures(host, to: workspace) }
        switch connection.state {
        case .connected:
            // Never online on the link alone: only when the re-attach kept the root (a takeover is published to
            // `tookOver`, a failed re-attach comes back through `reattached`), and never over a takeover the workspace
            // learnt of itself.
            startingFresh = false
            if case .takenOver = workspace.remoteAvailability { return }
            // A re-attach that failed is being retried: still read-only, with the reconnecting reason.
            if connection.host?.owns(root: workspace.projectRoot) == true {
                send(.online)
                // A reconnect's import could not clear (it ran before `.online`): it does once the re-sync has written the store.
                Task { await clearWhileAwayTaken() }
            } else {
                send(.offline(reason: Workspace.reconnectingReason(to: alias)))
            }
        case .connecting:
            send(.offline(reason: "Connecting to \(alias)\u{2026}"))
        case .reconnecting:
            send(.offline(reason: startingFresh ? "Connecting to \(alias)\u{2026}" : Workspace.reconnectingReason(to: alias)))
        case .failed(let error):
            startingFresh = false
            send(.offline(reason: stopFailed ? stopFailedText : "Can't connect: \(ConnectFailure(error).message(alias: alias))"))
        case .stopping:
            send(.offline(reason: "Stopping the server on \(alias)\u{2026}"))
        case .stopped(serverStopped: true):
            send(.offline(reason: "The server on \(alias) is stopped"))
        case .stopped(serverStopped: false):
            break  // the window is closing
        }
    }

    private func tookOver(by mac: String) {
        guard let workspace, !closed else { return }
        // A takeover this Mac has since undone ("Reopen here") is old news.
        if connection.host?.owns(root: workspace.projectRoot) == true { return }
        send(.takenOver(by: mac.isEmpty ? "another Mac" : mac))
    }

    private var stopFailedText: String { "Couldn't reach \(alias); the server wasn't stopped" }

    // MARK: Banner

    /// What the banner shows now; nil while connected and online (and in a local window, which has no `RemoteWindow`).
    public var banner: Banner? {
        if stopFailed { return Banner(text: stopFailedText, action: .retryStop, alternate: .reconnect) }
        switch connection.state {
        case .stopping: return Banner(text: "Stopping the server on \(alias)\u{2026}", action: nil)
        case .stopped(serverStopped: true): return Banner(text: "The server on \(alias) is stopped", action: .reconnect)
        case .stopped(serverStopped: false): return nil
        case .failed(let error): return Banner(text: "Can't connect: \(ConnectFailure(error).message(alias: alias))", action: .retry)
        case .connecting, .reconnecting, .connected: break
        }
        if case .takenOver(let by) = workspace?.remoteAvailability {
            return Banner(text: reopenError.map { "\(Workspace.takenOverReason(by: by)). \($0)" } ?? Workspace.takenOverReason(by: by),
                          action: .reopenHere)
        }
        switch connection.state {
        case .connecting: return Banner(text: "Connecting to \(alias)\u{2026}", action: nil)
        case .reconnecting where startingFresh: return Banner(text: "Connecting to \(alias)\u{2026}", action: nil)
        case .reconnecting: return Banner(text: Workspace.reconnectingReason(to: alias), action: .retryNow)
        case .connected:
            // Linked again but the root's re-attach failed and is retrying: read-only, so say so and offer Retry now.
            if case .offline = workspace?.remoteAvailability {
                return Banner(text: Workspace.reconnectingReason(to: alias), action: .retryNow)
            }
            if sessionsFailure != nil { return Banner(text: sessionsFailureText, action: .retrySessions, alternate: .dismiss) }
            if let notice = featureNotice { return Banner(text: notice, action: .dismiss) }
            return lingerBanner
        default: return nil
        }
    }

    /// A banner button.
    public func perform(_ action: Banner.Action) {
        switch action {
        case .retryNow where connection.state == .connected:
            if let workspace, connection.host?.owns(root: workspace.projectRoot) == true {
                // Owned and connected but offline: the workspace went offline by itself. Ask the host (see the type comment).
                probeLiveLink()
            } else {
                // Connected, but a re-attach is waiting out its delay: run it now.
                connection.host?.retryNow()
            }
        case .retryNow, .retry, .reconnect:
            if action == .reconnect, case .stopped(serverStopped: true) = connection.state { startingFresh = true }
            stopFailed = false
            connection.retryNow()
        case .reopenHere:
            Task { await reopenHere() }
        case .retryStop:
            Task { await stopServer() }
        case .retrySessions:
            // A failed count asks again; a failed stop (already confirmed) stops again.
            if sessionsFailure == .stop { Task { await stopSessions() } } else { Task { await requestStopSessions() } }
        case .dismiss:
            sessionsFailure = nil
            featureNoticeDismissed = true
        case .keepRunning:
            Task { await keepRunning() }
        case .notNow:
            declineLinger()
        case .copyCommand:
            break  // the banner view puts `lingerCommand` on the clipboard
        }
    }

    // MARK: Keeping sessions running after logout

    /// Where the offer stands. `failed`: the daemon could not turn linger on (polkit said no, an older daemon, no answer), so the
    /// banner gives the command to run on the server by hand.
    public enum LingerPhase: Equatable, Sendable { case offered, enabling, failed }
    public private(set) var lingerPhase = LingerPhase.offered
    /// "Keep running" worked in this window: the offer is gone (the next hello says `linger` is on).
    public private(set) var lingerEnabled = false

    #if DEBUG
    /// TEST SEAMS (debug builds only): stand in for the daemon's hello facts (OS, supervisor, linger) and for `host.enableLinger`.
    /// Nothing in the app sets them.
    @ObservationIgnored var serverFactsOverride: (os: String, supervisor: String?, linger: Bool?)?
    @ObservationIgnored var enableLingerOverride: (@MainActor (RemoteHost) async throws -> Void)?
    #endif

    private var serverFacts: (os: String, supervisor: String?, linger: Bool?)? {
        #if DEBUG
        if let serverFactsOverride { return serverFactsOverride }
        #endif
        guard let host = connection.host else { return nil }
        return (host.serverOS, host.serverSupervisor, host.serverLinger)
    }

    /// Whether the user chose "Not now" for this server (remembered in the settings, per host name).
    public var lingerDeclined: Bool { workspace?.settings.lingerDeclinedHosts.contains(alias) ?? false }

    /// The command to run on the server by hand: `sudo loginctl enable-linger <user>`. The user is the one the host name names
    /// (`user@host`), else `$USER`, which the server's own shell fills in.
    public var lingerCommand: String { Self.lingerCommand(alias: alias) }

    static func lingerCommand(alias: String) -> String {
        var user = "$USER"
        if let at = alias.firstIndex(of: "@"), at != alias.startIndex {
            let name = String(alias[..<at])
            let plain = name.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D }
            user = plain ? name : "'" + name.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return "sudo loginctl enable-linger \(user)"
    }

    /// The banner for a Linux server whose sessions would stop at logout; nil for anything else. Never turns anything on by
    /// itself: only "Keep running" does.
    private var lingerBanner: Banner? {
        guard let facts = serverFacts, facts.os == "Linux" else { return nil }
        if facts.supervisor == "none" {
            return Banner(text: "Sessions on \(alias) stop when you log out (no systemd user session)", action: nil)
        }
        guard facts.supervisor == "systemd", facts.linger == false, !lingerEnabled, !lingerDeclined else { return nil }
        switch lingerPhase {
        case .offered:
            return Banner(text: "Sessions on \(alias) stop when you log out. Keep them running?", action: .keepRunning, alternate: .notNow)
        case .enabling:
            return Banner(text: "Turning on keep-running for \(alias)\u{2026}", action: nil)
        case .failed:
            return Banner(text: "Run this on \(alias): \(lingerCommand)", action: .copyCommand, alternate: .notNow)
        }
    }

    /// "Keep running": asks the daemon, over this link, to run `loginctl enable-linger`.
    public func keepRunning() async {
        guard lingerPhase != .enabling, !closed, let host = connection.host else { return }
        lingerPhase = .enabling
        do {
            #if DEBUG
            if let enableLingerOverride { try await enableLingerOverride(host) } else { try await host.enableLinger() }
            #else
            try await host.enableLinger()
            #endif
            lingerEnabled = true
            lingerPhase = .offered
            Self.log.notice("linger turned on")
        } catch {
            lingerPhase = .failed
            Self.log.error("linger could not be turned on")
        }
    }

    /// "Not now": the offer is gone for this server, now and in later windows.
    public func declineLinger() {
        guard let workspace, !lingerDeclined else { return }
        var s = workspace.settings
        s.lingerDeclinedHosts.append(alias)
        do { try workspace.updateSettings(s) } catch { Self.log.error("could not save the choice not to keep sessions running") }
    }

    /// "Reopen here": takes the project back from the other Mac. Online once the attach succeeded. With the link down it
    /// tries to reconnect first.
    public func reopenHere() async {
        guard let workspace, let host = connection.host, !reopening, !closed else { return }
        guard connection.state == .connected else { connection.retryNow(); return }
        reopening = true
        defer { reopening = false }
        do {
            _ = try await host.attach(root: workspace.projectRoot)
            reopenError = nil
            // The outside re-sync waits for the while-away import (below), so the agents' writes are the sessions' edits.
            let agents = host.supportsAgents
            if agents { workspace.holdOutsideForImport() }
            send(.online)
            await retryPendingKills()
            await reconcilePrompts(host: host)
            if agents { await takeInAgentsAfterReopen(workspace) }
        } catch {
            reopenError = "Couldn't reopen it here: \(error.localizedDescription)"
        }
    }

    /// "Reopen here" takes in what the other Mac's time left, as a window open does: the store it wrote loads (its sessions then show
    /// dormant), what agents wrote meanwhile is imported, and the sessions running on the host are attached. A session this window already
    /// shows as running is left alone (only dormant ones attach).
    private func takeInAgentsAfterReopen(_ workspace: Workspace) async {
        await workspace.settle()
        await importWhileAway(deadline: openImportDeadline)
        workspace.releaseOutsideAfterImport()
        // The held import could not write the ledger (the window was read-only), so it cleared nothing: it does once the re-sync has.
        await clearWhileAwayTaken()
        await attachRunningSessions()
    }

    // MARK: Stop Server

    /// Whether File > Stop Server can run: the project is open and the server is not stopping or stopped.
    public var canStopServer: Bool {
        guard workspace != nil, !closed else { return false }
        switch connection.state {
        case .connected, .reconnecting, .failed, .connecting: return true
        case .stopping, .stopped: return false
        }
    }

    /// File > Stop Server: asks first. On a live link the server counts its sessions first (briefly), so the confirmation can say how
    /// many it ends; without one it asks at once, without the count.
    public func requestStopServer() {
        runningSessions = nil
        guard connection.state == .connected, let host = connection.host else { confirmingStop = true; return }
        Task { [weak self] in
            let n = try? await host.sessionCount(timeout: Self.countTimeout)
            guard let self, !self.closed else { return }
            self.runningSessions = n
            self.confirmingStop = true
        }
    }

    /// How long a confirmation waits for the server's session count.
    static let countTimeout = Duration.seconds(3)

    /// Whether File > Stop Server Sessions can run: the server is connected.
    public var canStopSessions: Bool {
        guard workspace != nil, !closed else { return false }
        return connection.state == .connected && connection.host != nil
    }

    /// File > Stop Server Sessions…: counts the sessions, then asks. With none running it says so; if the server can't be asked, the
    /// banner says that, with Retry.
    public func requestStopSessions() async {
        guard canStopSessions, let host = connection.host else { return }
        sessionsFailure = nil
        let n: Int
        do {
            n = try await countSessions(host)
        } catch {
            Self.log.error("session count failed")
            sessionsFailure = .count
            return
        }
        if n > 0 { confirmingStopSessions = n } else { noSessionsNotice = true }
    }

    private func countSessions(_ host: RemoteHost) async throws -> Int {
        #if DEBUG
        if let sessionCountOverride { return try await sessionCountOverride(host) }
        #endif
        return try await host.sessionCount(timeout: Self.countTimeout)
    }

    public func cancelStopSessions() { confirmingStopSessions = nil }

    public func dismissNoSessions() { noSessionsNotice = false }

    /// The confirmation's Stop Sessions: ends every shell and agent on the server; the server and the windows stay. A failure shows in
    /// the banner, whose Retry stops again (it was confirmed already).
    public func confirmStopSessions() {
        confirmingStopSessions = nil
        Task { await stopSessions() }
    }

    func stopSessions() async {
        guard let host = connection.host else { sessionsFailure = .stop; return }
        sessionsFailure = nil
        do {
            var n: Int?
            #if DEBUG
            if let stopSessionsOverride { n = try await stopSessionsOverride(host) }
            #endif
            if n == nil { n = try await host.stopSessions() }
            Self.log.notice("stopped \(n ?? 0, privacy: .public) sessions")
        } catch {
            Self.log.error("stop sessions failed")
            sessionsFailure = .stop
        }
    }

    private var sessionsFailureText: String {
        switch sessionsFailure {
        case .count: "Couldn't reach \(alias); couldn't check which sessions are running"
        default: "Couldn't reach \(alias); the sessions weren't stopped"
        }
    }

    public func cancelStopServer() { confirmingStop = false; runningSessions = nil }

    /// Stop Server's confirmation text: the count line first when sessions are running.
    public var stopServerMessage: String {
        let base = "Every Alloy window on \(alias) goes offline. The server starts again the next time you connect."
        guard let n = runningSessions, n > 0 else { return base }
        let verb = n == 1 ? "is" : "are"
        return "\(RemoteGating.sessions(n)) \(verb) running on \(alias). Their processes end and unsaved terminal work is lost. \(base)"
    }

    /// The confirmation's Stop.
    public func confirmStopServer() {
        confirmingStop = false
        Task { await stopServer() }
    }

    /// Stops the daemon. A host that can't be reached leaves the banner's "the server wasn't stopped" with Retry and
    /// Reconnect.
    public func stopServer() async {
        stopFailed = false
        Self.log.notice("stop server requested")
        do {
            try await connection.stopServer()
            Self.log.notice("server stopped")
        } catch {
            stopFailed = true
            Self.log.error("stop server failed: \((error as? SSHError)?.logName ?? "other", privacy: .public)")
        }
        apply()
    }

    // MARK: Closing

    /// The window is closing (or `open` was cancelled): ends the following and the connection (the daemon keeps running).
    public func close() async {
        closed = true
        for task in streamTasks { task.cancel() }
        streamTasks = []
        probe?.cancel()
        probe = nil
        await connection.stop()
    }

    private static let log = AlloyLog.logger(.remote)
}

extension ConnectFailure {
    /// The case name only (no host text), for the public log.
    var logName: String {
        switch self {
        case .auth: "auth"
        case .hostKey: "hostKey"
        case .unreachable: "unreachable"
        case .notInstalled: "notInstalled"
        case .unsupported: "unsupported"
        case .noServerProgram: "noServerProgram"
        case .versionMismatch: "versionMismatch"
        case .other: "other"
        }
    }
}
