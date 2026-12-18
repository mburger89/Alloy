import Foundation
import Observation

public enum SessionStatus: Equatable, Sendable {
    /// Restored from disk; no process runs until the first send or an explicit wake.
    case dormant
    case starting, idle, working, awaitingPermission
    case exited(status: Int32, message: String)
    case failedToLaunch(String)
}

/// What a session is for. A theme session gets the theme guidance and tools.
public enum SessionPurpose: String, Codable, Sendable { case coding, theme }

@MainActor @Observable
public final class Session: Identifiable {
    public let id: UUID
    public var name: String
    public let colorIndex: Int
    public internal(set) var status: SessionStatus = .starting {
        didSet { if status != .starting { removeSlowStartNotice() } }
    }
    /// The "still starting" notice on screen, so it goes the moment the start ends (it is never saved).
    var slowStartNoticeID: UUID?

    /// Adds the "still starting" notice; `removeSlowStartNotice` takes it away again.
    func showSlowStartNotice(_ text: String) {
        removeSlowStartNotice()
        slowStartNoticeID = transcript.appendNotice(kind: .commandOutput, text: text)
    }

    func removeSlowStartNotice() {
        guard let id = slowStartNoticeID else { return }
        slowStartNoticeID = nil
        transcript.removeNotice(id: id)
    }
    public internal(set) var transcript: Transcript {
        didSet {
            // Written only when it changes, so a view that reads it is told once, not on every block of a streaming reply.
            let empty = transcript.blocks.isEmpty
            if empty != isTranscriptEmpty { isTranscriptEmpty = empty }
            let pending = transcript.pendingCardCount > 0
            if pending != hasPendingCard { hasPendingCard = pending }
        }
    }
    /// Whether a permission prompt, question card or plan card waits for an answer. Stored and written only when it changes, so
    /// the "needs you" views that read it are told once, not on every block of a streaming reply.
    public private(set) var hasPendingCard = false
    /// Whether the transcript has no block yet. Observed on its own, so the empty chat's hints cost nothing once a message exists.
    public private(set) var isTranscriptEmpty = true
    /// Cost across all of this session's processes. `total_cost_usd` is the running total of the current
    /// process (the compact fixture rises from 0.0015 to 0.0025 on a zero-usage turn), so this is the total of
    /// the earlier processes plus the latest result's. The live smoke run will confirm it.
    public internal(set) var costUSD: Double = 0
    private var costBase: Double = 0
    /// Reads this session started that another read (its own earlier one, or another session's) already covered.
    public internal(set) var redundantReads = 0
    public internal(set) var inputTokens: Int = 0
    public internal(set) var outputTokens: Int = 0
    /// New tokens: uncached input + cache creation + output (cache reads are left out, they count the same context again
    /// every turn). Summed per `result`, and moved during a turn by the stream's usage events (the sidebar's "tok").
    public internal(set) var totalTokens: Int = 0
    /// `totalTokens` before the running turn, and that turn's new tokens so far by API message id.
    private var tokensBeforeTurn = 0
    private var liveTurn: [String: (input: Int, creation: Int, output: Int)] = [:]
    private var liveMessageID: String?
    public internal(set) var model: String?
    /// What runs this session (fixed for its lifetime).
    public let backend: SessionBackend
    /// The agent's display name for an ACP session; "Claude" otherwise.
    public internal(set) var agentName: String
    /// The ACP session id (agent side); nil for Claude and before the first handshake.
    public internal(set) var acpSessionID: String?
    /// Modes and models an ACP agent offers (empty for Claude and when the agent offers none).
    public internal(set) var modes: [AgentChoice] = []
    public internal(set) var modelOptions: [AgentChoice] = []
    /// Context use and cost the agent reports; nil when it reports none.
    public internal(set) var usage: SessionUsage?
    /// The CLI effort level (low, medium, high, xhigh, max); nil is the CLI default and passes no flag.
    public internal(set) var effort: String?
    public internal(set) var permissionMode: String?
    /// True once the CLI has a conversation for this id (first init or result), so `--resume` is valid.
    public internal(set) var hasConversation: Bool
    /// True once the CLI has taken a message or finished a turn. The CLI announces itself (`system/init`) before any
    /// message but writes no conversation until the first turn, so `--resume` of a session without one fails with
    /// "No conversation found": such a session starts fresh instead.
    public internal(set) var hasTurn: Bool
    /// The id of the CLI conversation (the transcript file's name). Starts as `id`; every `system/init` names it,
    /// which is how `/clear` moves a session to a new conversation. `--resume` uses this.
    public internal(set) var cliSessionID: String
    /// For a fork that has not yet had its first turn: the conversation it was forked from. `--resume` of this id
    /// with `--fork-session` is how the process starts; the fork's own id arrives with its first `system/init`,
    /// which clears this.
    public internal(set) var forkSource: String?
    /// With `forkSource`: the last message of the source when the fork was made (`--resume-session-at`), so every
    /// launch of the unsent fork starts from that point however far the source has moved on. Cleared with `forkSource`.
    public internal(set) var forkPoint: String?
    /// What the session is for; a theme session gets the theme guidance and tools at every launch.
    public internal(set) var purpose: SessionPurpose
    /// Slash commands the user may run, without the terminal-only ones.
    public internal(set) var slashCommands: [SlashCommandInfo] = []
    /// TUI-only commands (`/doctor`, ...) hidden from `slashCommands`.
    public internal(set) var terminalOnlyCommands: Set<String> = []
    /// Set by `/model` with no argument; the composer opens the model menu and resets it to false.
    /// Publicly settable because the composer (AlloyKit) resets it after opening the menu.
    public var requestModelPicker = false
    private var allCommands: [SlashCommandInfo] = []

    /// Messages Stop took back out of the queue, for the composer to put in its field. Publicly settable because the
    /// composer (AlloyKit) empties it once it has taken them.
    public var recalledMessages: [String] = []

    /// Ids of this session's user messages that still wait behind a running turn.
    public var queued: [UUID] {
        transcript.blocks.compactMap { if case .user(let id, _, _, .queued) = $0 { return id } else { return nil } }
    }

    init(id: UUID, name: String, colorIndex: Int, projectRoot: URL, hasConversation: Bool = false, hasTurn: Bool? = nil,
         cliSessionID: String? = nil, model: String? = nil, permissionMode: String? = nil, forkSource: String? = nil,
         forkPoint: String? = nil, purpose: SessionPurpose = .coding, effort: String? = nil,
         backend: SessionBackend = .claude, agentName: String? = nil, acpSessionID: String? = nil) {
        self.backend = backend
        self.agentName = agentName ?? "Claude"
        self.acpSessionID = acpSessionID
        self.effort = effort
        self.purpose = purpose
        self.forkSource = forkSource
        self.forkPoint = forkPoint
        self.hasConversation = hasConversation
        self.hasTurn = hasTurn ?? hasConversation
        self.cliSessionID = cliSessionID ?? id.uuidString.lowercased()
        self.model = model; self.permissionMode = permissionMode
        self.id = id; self.name = name; self.colorIndex = colorIndex
        self.transcript = Transcript(projectRoot: projectRoot)
    }

    /// A new process starts counting its own total from zero; what has accrued so far becomes the base.
    func beginProcess() { costBase = costUSD }

    /// Something here waits for the user: a prompt to answer, a launch that failed, or an agent that died. A user or quit stop
    /// (`.exited` with status 0) does not count.
    public var needsYou: Bool {
        switch status {
        case .awaitingPermission, .failedToLaunch: true
        case .exited(let code, _): code != 0 || hasPendingPermission
        default: hasPendingPermission
        }
    }

    /// True while a permission prompt, question card or plan card waits for an answer.
    var hasPendingPermission: Bool { hasPendingCard }

    /// Commands Alloy handles itself, offered in `/` autocomplete beside the CLI's.
    static func withLocalCommands(_ commands: [SlashCommandInfo], fork: Bool = true) -> [SlashCommandInfo] {
        // Nothing is offered until the CLI has given its list (an empty list means "not known yet").
        guard !commands.isEmpty else { return commands }
        var result = commands
        if fork, !commands.contains(where: { $0.name == "fork" }) {
            result.append(SlashCommandInfo(name: "fork", description: "Start a new session from this conversation", argumentHint: "[name]"))
        }
        if !commands.contains(where: { $0.name == "theme" }) {
            result.append(SlashCommandInfo(name: "theme", description: fork ? "Make a theme with Claude in a new session" : "Make a theme with this agent in a new session",
                                            argumentHint: "[description]"))
        }
        return result
    }

    /// A saved list for a session whose process has not started; the CLI's next list replaces it.
    func restoreCommands(_ commands: [SlashCommandInfo]) {
        allCommands = commands
        slashCommands = Self.withLocalCommands(commands, fork: !backend.isACP)
    }

    func setCommands(_ commands: [SlashCommandInfo]) {
        allCommands = commands
        let shown = commands.filter { !terminalOnlyCommands.contains($0.name) }
        slashCommands = Self.withLocalCommands(shown, fork: !backend.isACP)
    }

    /// Applies one process event to the transcript and status.
    func handle(_ event: ProcessEvent) {
        switch event {
        case .exited(let code, let tail):
            transcript.finalizeStreaming()
            transcript.interruptRunningTools()
            transcript.cancelPendingPermissions()
            let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines)
            let who = backend.isACP ? agentName : "Claude"
            let text = trimmed.isEmpty ? "\(who) exited (status \(code))" : "\(who) exited (status \(code)): \(trimmed)"
            transcript.appendNotice(kind: .exited, text: text)
            transcript.abandonQueued()
            status = .exited(status: code, message: trimmed.isEmpty ? "\(who) exited (status \(code))" : trimmed)
        case .message(let m):
            transcript.apply(m)
            switch m {
            case .systemInit(let i):
                if backend.isACP {
                    if !i.model.isEmpty { model = i.model }
                    if !i.permissionMode.isEmpty { permissionMode = i.permissionMode }
                    // An ACP handshake is not a turn: the session waits for its first prompt.
                    status = .idle
                    if !i.sessionID.isEmpty { acpSessionID = i.sessionID }
                } else {
                    model = i.model; permissionMode = i.permissionMode
                    status = .working
                    if !i.sessionID.isEmpty { hasConversation = true; cliSessionID = i.sessionID; forkSource = nil; forkPoint = nil }
                }
                terminalOnlyCommands = Set(i.terminalSlashCommands)
                setCommands(allCommands)
            case .commandsChanged(let commands):
                setCommands(commands)
            case .statusChanged(let mode):
                if let mode, mode != permissionMode {
                    permissionMode = mode
                    transcript.appendNotice(kind: .modeChanged,
                                            text: "Mode: \(PermissionMode(rawValue: mode)?.displayName ?? mode)")
                }
            case .userEcho(_, _, _, let isReplay):
                // An ACP prompt is on the wire once it is echoed.
                if backend.isACP, !isReplay, status == .idle { status = .working }
                if !backend.isACP, !isReplay { hasTurn = true }
            case .agentState(let state):
                switch state {
                case .modes(let current, let available):
                    modes = available
                    if let current { permissionMode = current }
                case .models(let current, let available):
                    modelOptions = available
                    if let current { model = current }
                case .usage(let u):
                    usage = u
                    // The agent's running total for this process; earlier processes of the session are the base.
                    if let cost = u.cost, u.currency == nil || u.currency == "USD" { costUSD = costBase + cost }
                }
            case .usageUpdate(let id, let input, let creation, let output):
                guard !backend.isACP else { break }
                if let id { liveMessageID = id }
                guard let key = liveMessageID else { break }
                var live = liveTurn[key] ?? (0, 0, 0)
                if let input { live.input = input }
                if let creation { live.creation = creation }
                if let output { live.output = output }
                liveTurn[key] = live
                totalTokens = tokensBeforeTurn + liveTurn.values.reduce(0) { $0 + $1.input + $1.creation + $1.output }
            case .assistantBlock:
                // Assigning an equal value still wakes observers; a streamed chunk must not rerun what only reads `status`.
                if status != .working { status = .working }
                // The CLI answers only a message it has taken, so its conversation exists.
                if !backend.isACP, !hasTurn { hasTurn = true }
            case .controlRequest(let r):
                if case .canUseTool = r.kind { status = .awaitingPermission }
            case .controlCancel:
                if status == .awaitingPermission, !hasPendingPermission { status = .working }
            case .result(let r):
                costUSD = costBase + r.costUSD; inputTokens += r.inputTokens; outputTokens += r.outputTokens
                // The result is the turn's total, so it replaces what the stream showed so far.
                tokensBeforeTurn += r.inputTokens + r.cacheCreationTokens + r.outputTokens
                totalTokens = tokensBeforeTurn
                liveTurn = [:]; liveMessageID = nil
                status = .idle; hasConversation = true; hasTurn = true
            default: break
            }
        }
    }
}
