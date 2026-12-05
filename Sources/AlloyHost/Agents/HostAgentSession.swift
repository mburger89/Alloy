import AlloyCore
import AlloyRemote
import Foundation

/// One agent session (Claude CLI or ACP agent) that runs in the daemon. It owns the transport and publishes each
/// `ProcessEvent`, as `WireCoding` JSON, into its `HostStream` (a ring capped at `ReplayRing.agentCap`), so it keeps running
/// and keeps its events while no client is attached.
///
/// Pending prompts: a permission request (`controlRequest` of kind `canUseTool`) is kept here, outside the ring, until it is
/// answered (an outbound `allow`, `deny` or `controlError` for its id), cancelled (`controlCancel`) or the agent exits. A ring
/// that overflowed while the Mac was away therefore never loses a prompt the agent still waits on. The list holds only what the
/// agent really asked and has not had answered, capped at `maxPendingPrompts`. A request is added before its event is published
/// and removed before its cancel is published, so a client that attaches between the two never misses a live prompt and never
/// sees a cancelled one.
///
/// Other `controlRequest`s (ACP's `acp_auth_terminal` and `acp_reinitialize`) are one-shot notices for the window, never
/// answered with allow or deny; they are published like any event and not kept.
final class HostAgentSession: @unchecked Sendable {
    /// The most permission prompts one session holds at once. A prompt past it is answered `deny` at once (with
    /// `tooManyPromptsMessage`), logged, and not shown: an agent that asks for hundreds at a time is not waiting on a person.
    static let maxPendingPrompts = 256
    static let tooManyPromptsMessage = "Too many permission requests are waiting; answer the earlier ones first."
    /// What a prompt that would pass the byte cap (`maxPendingBytes`) is denied with: either the waiting prompts leave no room, or this one
    /// alone is too large to hold.
    static let tooLargePromptsMessage = "This permission request is too large to hold, or the requests already waiting leave no room for it; answer the earlier ones first or ask for less."
    /// The most bytes of prompt events one session holds at once (they all travel in one `agent.attach` reply, which must stay far under
    /// the 64 MiB frame limit; a large Write prompt carries its content). A prompt that would pass it is denied like one past the count.
    static let maxPendingBytes = 16 << 20

    /// TEST ONLY: runs just before the transport starts, inside `start()`, to hold the start. It must NOT call `stop()`: `stop`
    /// waits for the start, which would wait for the hook. A test that stops a starting session does so from another task.
    var beforeTransportStart: (@Sendable () async -> Void)?

    let sessionID: UUID
    let stream: HostStream
    private let transport: any SessionTransport
    private let onEnd: @Sendable () -> Void

    private struct Prompt { var id: String; var event: Data }

    private let lock = NSLock()
    private var prompts: [Prompt] = []
    /// Approvals this daemon asked for itself (a protected write while no Mac was attached), by request id. They are prompts like
    /// the agent's own (in `prompts`, so they survive a detach and count toward the cap), but their answer ends here, never at the agent.
    private var fsApprovals: [String: CheckedContinuation<Bool, Never>] = [:]
    private var finished = false
    private var stopRequested = false
    private var task: Task<Void, Never>?
    /// The start in flight (or done): `stop` waits for it, so a stop that arrives while the transport is starting returns only once
    /// what started has been ended, and the daemon's exit cannot overtake a launch.
    private var startTask: Task<Void, Error>?

    /// `onEnd` runs once when the session is over (the launch files are removed there).
    init(sessionID: UUID, stream: HostStream, transport: any SessionTransport, onEnd: @escaping @Sendable () -> Void) {
        self.sessionID = sessionID
        self.stream = stream
        self.transport = transport
        self.onEnd = onEnd
    }

    var isRunning: Bool { lock.withLock { !finished } }
    var pending: [Data] { lock.withLock { prompts.map(\.event) } }

    /// Starts the transport and the task that publishes its events. Throws what `transport.start()` throws; the session is then
    /// not started (the caller ends the stream).
    func start() async throws { try await beginStart().value }

    /// Begins the start and returns at once with the task that carries it; `stop` waits for that task from the moment this returns,
    /// so a caller that registers the session after this call never lets a stop slip in between.
    func beginStart() -> Task<Void, Error> {
        lock.withLock {
            if let startTask { return startTask }
            let run = Task { [self] in try await performStart() }
            startTask = run
            return run
        }
    }

    private func performStart() async throws {
        await beforeTransportStart?()
        let events = try await transport.start()
        let pump = Task { [self] in
            for await event in events { handle(event) }
            // The transport's stream ended without an exit event (it was told to stop): the session is over all the same.
            finish(status: -1, detail: "agent ended")
        }
        let stopped = lock.withLock { () -> Bool in task = pump; return stopRequested }
        // `stop` came while the transport was starting, when there was nothing for it to stop: stop what has started now.
        if stopped { await transport.stopAndWait(timeout: .seconds(2)) }
    }

    func send(_ message: OutboundMessage) async throws {
        switch message {
        case .allow(let id, _, _), .deny(let id, _):
            // One answer per prompt: it leaves the list before it is forwarded, so a second answer (a retry after a reconnect, a
            // second Mac) finds nothing and is dropped instead of reaching the agent twice.
            guard take(id) else { return }
            if let waiting = lock.withLock({ fsApprovals.removeValue(forKey: id) }) {
                waiting.resume(returning: { if case .allow = message { true } else { false } }())
                return
            }
        case .controlError(let id, _): resolve(id)
        case .user, .control: break
        }
        try await transport.send(message)
    }

    /// Asks the Mac to approve `request` (a synthesized `canUseTool` prompt, published and kept like the agent's own) and waits for its
    /// `allow` or `deny` through `send`. False when denied, when the session is over (or ends meanwhile) and when the session
    /// already holds `maxPendingPrompts` prompts or `maxPendingBytes` of them (then nothing is shown).
    func askApproval(_ request: ControlRequest) async -> Bool { await askApprovalOutcome(request).allowed }

    /// `askApproval`, and the words for why nothing was shown when the prompt was refused for room (nil otherwise).
    func askApprovalOutcome(_ request: ControlRequest) async -> (allowed: Bool, refusal: String?) {
        guard case .canUseTool = request.kind, let data = try? WireCoding.encode(ProcessEvent.message(.controlRequest(request))) else { return (false, nil) }
        let refused = Locked<Refusal?>(nil)
        let allowed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            enum Admission { case admitted, finished, refused(Refusal) }
            let (older, admission) = lock.withLock { () -> (CheckedContinuation<Bool, Never>?, Admission) in
                // Asked again under one id: the newest wins, and the older asker is refused (it never waits on a prompt that is gone).
                let older = removePromptLocked(request.requestID)
                if finished { return (older, .finished) }
                if let refusal = refusalLocked(data) { return (older, .refused(refusal)) }
                prompts.append(Prompt(id: request.requestID, event: data))
                fsApprovals[request.requestID] = continuation
                return (older, .admitted)
            }
            older?.resume(returning: false)
            switch admission {
            case .admitted:
                stream.publishMessage(data)
            case .finished:
                continuation.resume(returning: false)
            case .refused(let refusal):
                Daemon.logger.notice("agent session \(self.sessionID.uuidString, privacy: .public): a protected write approval was denied: \(refusal.logText, privacy: .public)")
                refused.withLock { $0 = refusal }
                continuation.resume(returning: false)
            }
        }
        return (allowed, refused.withLock { $0 }?.message)
    }

    /// Stops the agent (SIGINT, SIGTERM, SIGKILL over `timeout`) and waits for its end to be published.
    func stop(timeout: Duration = .seconds(2)) async {
        let starting = lock.withLock { () -> Task<Void, Error>? in stopRequested = true; return startTask }
        // A start in flight has no process to stop yet: wait for it (it ends what it launched, once `stopRequested` is seen).
        _ = try? await starting?.value
        await transport.stopAndWait(timeout: timeout)
        let pump = lock.withLock { task }
        await pump?.value
    }

    // MARK: Events

    private func handle(_ event: ProcessEvent) {
        switch event {
        case .message(.controlRequest(let request)):
            guard let data = try? WireCoding.encode(event) else { return }
            if case .canUseTool = request.kind {
                let (older, refusal) = lock.withLock { () -> (CheckedContinuation<Bool, Never>?, Refusal?) in
                    let older = removePromptLocked(request.requestID)  // asked again: the newest wins, once
                    if let refusal = refusalLocked(data) { return (older, refusal) }
                    prompts.append(Prompt(id: request.requestID, event: data))
                    return (older, nil)
                }
                older?.resume(returning: false)
                if let refusal {
                    Daemon.logger.notice("agent session \(self.sessionID.uuidString, privacy: .public): a permission request was denied: \(refusal.logText, privacy: .public)")
                    let transport = transport, id = request.requestID
                    Task { try? await transport.send(.deny(requestID: id, message: refusal.message)) }
                    return
                }
            }
            stream.publishMessage(data)
        case .message(.controlCancel(let id)):
            resolve(id)
            publish(event)
        case .message:
            publish(event)
        case .exited(let status, let tail):
            publish(event)
            finish(status: status, detail: tail)
        }
    }

    /// Why a prompt is refused room (the count cap or the byte cap), with the words the agent (or the failed write) is told.
    enum Refusal {
        case tooMany, tooLarge
        var message: String { self == .tooMany ? HostAgentSession.tooManyPromptsMessage : HostAgentSession.tooLargePromptsMessage }
        var logText: String {
            self == .tooMany ? "past the limit of \(HostAgentSession.maxPendingPrompts) waiting prompts"
                : "the waiting prompts would pass \(HostAgentSession.maxPendingBytes) bytes"
        }
    }

    /// With the lock held: nil when one more prompt of `event`'s size fits under both caps (count and bytes), else the cap it passes.
    private func refusalLocked(_ event: Data) -> Refusal? {
        if prompts.count >= Self.maxPendingPrompts { return .tooMany }
        if prompts.reduce(event.count, { $0 + $1.event.count }) > Self.maxPendingBytes { return .tooLarge }
        return nil
    }

    /// With the lock held: removes the prompt `id` and returns the waiter of a daemon approval under that id, to be refused (resumed
    /// `false`) once the lock is released.
    private func removePromptLocked(_ id: String) -> CheckedContinuation<Bool, Never>? {
        prompts.removeAll { $0.id == id }
        return fsApprovals.removeValue(forKey: id)
    }

    private func publish(_ event: ProcessEvent) {
        guard let data = try? WireCoding.encode(event) else { return }
        stream.publishMessage(data)
    }

    /// The agent cancelled prompt `id`: it leaves the list, and a daemon approval waiting on it is refused.
    private func resolve(_ id: String) {
        lock.withLock { removePromptLocked(id) }?.resume(returning: false)
    }

    /// Removes the prompt `id`; false when it is not pending.
    private func take(_ id: String) -> Bool {
        lock.withLock {
            guard let index = prompts.firstIndex(where: { $0.id == id }) else { return false }
            prompts.remove(at: index)
            return true
        }
    }

    /// The agent is gone: nothing waits on a prompt any more, the stream ends (exactly once), the launch files go.
    private func finish(status: Int32, detail: String) {
        let (first, waiting) = lock.withLock { () -> (Bool, [CheckedContinuation<Bool, Never>]) in
            defer { finished = true; prompts = []; fsApprovals = [:] }
            return (!finished, Array(fsApprovals.values))
        }
        for continuation in waiting { continuation.resume(returning: false) }
        guard first else { return }
        stream.end(status: status, detail: detail)
        onEnd()
    }
}
