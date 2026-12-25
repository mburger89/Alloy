import Foundation

// Plain value types of the shared knowledge pool, kept outside the SQLite-only `KnowledgePool` so the workspace and
// the scope compile on platforms without SQLite3.

/// A project Alloy has opened on this Mac.
public struct KnownProject: Sendable, Equatable {
    /// A real path.
    public var root: String
    /// The root's last path component.
    public var name: String
    public init(root: String, name: String) { self.root = root; self.name = name }
}

/// One session's reads of one file, to be written as a group; empty `entries` deletes the group.
public struct ReadGroupWrite: Sendable {
    public var session: UUID
    public var path: String
    public var entries: [ReadEntry]
    public init(session: UUID, path: String, entries: [ReadEntry]) {
        self.session = session; self.path = path; self.entries = entries
    }
}
