import Foundation

/// Keeps a live stream from a host's agent from showing again what the session's transcript, reloaded a moment ago, already
/// shows. The two overlap in a short window: the stream is attached, then the transcript is read, and what the agent did in
/// between is in both. (After a gap the transport also skips everything the host's ring replays, so only that same window
/// remains.)
///
/// Events are keyed by what names them: an assistant block by its message id and its identity (tool id, or kind and content), a user
/// message by its uuid. The transcript read may catch a message part-way (its text block written, its tool_use block not yet), and the
/// stream may have attached part-way through a message, so a block is dropped only when the transcript holds that same block of that
/// message; any other block of it is new. Streaming deltas carry no id, so they are held back until the event
/// after them says whether their block is one the transcript has: a block it has drops them, a block it lacks releases them. The
/// filter ends at the first event that is newer than the transcript (a block, message or user echo it does not have, a result,
/// the exit), or when too many deltas are held.
public struct RemoteReplayFilter: Sendable, Equatable {
    /// Held deltas past this many are released (the window is over: a transcript that old has nothing to say about them).
    public static let heldLimit = 4096

    /// What the transcript holds of each assistant message, by block identity (`key(of:)`): tool_use blocks by tool id, text and thinking
    /// blocks by kind and content. The stream may attach part-way through a message, so a block is judged by what it is, never by its place.
    private let assistantBlocks: [String: Set<String>]
    /// Messages the transcript has whole: any block of them is the transcript's.
    private let wholeMessages: Set<String>
    private let userIDs: Set<String>
    private var held: [ProcessEvent] = []
    /// False once an event newer than the transcript was seen; the filter then passes everything.
    public private(set) var isActive = true

    public init(assistantBlocks: [String: Set<String>], userIDs: Set<String>) {
        self.assistantBlocks = assistantBlocks
        wholeMessages = []
        self.userIDs = userIDs
    }

    /// Messages the transcript has whole (any number of blocks).
    public init(assistantIDs: Set<String>, userIDs: Set<String>) {
        assistantBlocks = [:]
        wholeMessages = assistantIDs
        self.userIDs = userIDs
    }

    /// The identity of a block within its message.
    public static func key(of block: ContentBlock) -> String {
        switch block {
        case .text(let text): "text:" + text
        case .thinking(let text): "thinking:" + text
        case .toolUse(let id, _, _, _): "tool:" + id
        }
    }

    /// The events to show for `event`, in order (none, the event, or the held deltas and the event).
    public mutating func filter(_ event: ProcessEvent) -> [ProcessEvent] {
        guard isActive else { return [event] }
        switch event {
        case .message(.delta):
            held.append(event)
            if held.count > Self.heldLimit { return release(with: nil) }
            return []
        case .message(.assistantBlock(let messageID, let block)):
            if wholeMessages.contains(messageID) || assistantBlocks[messageID]?.contains(Self.key(of: block)) == true {
                // The transcript has this block: its streamed deltas are the same text again.
                held.removeAll()
                return []
            }
            return release(with: event)
        case .message(.userEcho(_, _, let uuid, _)):
            if let uuid, userIDs.contains(uuid) { return [] }
            return release(with: event)
        case .message(.result), .exited:
            return release(with: event)
        default:
            return [event]
        }
    }

    private mutating func release(with event: ProcessEvent?) -> [ProcessEvent] {
        isActive = false
        defer { held.removeAll() }
        return held + (event.map { [$0] } ?? [])
    }
}
