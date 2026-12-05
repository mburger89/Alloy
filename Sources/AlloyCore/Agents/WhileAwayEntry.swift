import CryptoKit
import Foundation

/// One file write an agent made on the server while no Mac was attached (its `HostACPFiles` served it from the server's disk).
/// The daemon keeps these in the project's `while-away.jsonl`; the Mac imports them when it attaches again
/// (`Workspace.importWhileAway`), so the change is in the ledger as that session's and an open buffer hears of it.
///
/// `path` is relative to the project root. `beforeSHA256` is nil when the file did not exist. `before` and `after` hold the texts
/// and are nil once the log is past its size cap (the hashes stay).
public struct WhileAwayEntry: Codable, Sendable, Equatable {
    public var sessionID: UUID
    public var path: String
    public var date: Date
    public var beforeSHA256: String?
    public var afterSHA256: String
    public var before: String?
    public var after: String?
    /// True when the server wrote this because a request to the Mac failed (the Mac may have applied it itself); only such an
    /// entry is matched against a write the Mac applied. Nil on entries from before the field.
    public var afterForward: Bool?
    /// The tool use that made the change, for a Claude session's edit (attributed from its hooks while no Mac was attached); nil for an
    /// ACP agent's write. The Mac skips an entry whose tool use and file its ledger already holds (a replayed tool result recorded it).
    /// Optional, and absent from entries written before the field.
    public var toolUseID: String?

    public init(sessionID: UUID, path: String, date: Date, beforeSHA256: String?, afterSHA256: String,
                before: String? = nil, after: String? = nil, afterForward: Bool? = nil, toolUseID: String? = nil) {
        self.sessionID = sessionID; self.path = path; self.date = date
        self.beforeSHA256 = beforeSHA256; self.afterSHA256 = afterSHA256
        self.before = before; self.after = after; self.afterForward = afterForward; self.toolUseID = toolUseID
    }

    /// The lowercase hex SHA-256 of `text`'s UTF-8.
    public static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The same entry without its texts (what a log past its cap keeps).
    public var withoutTexts: WhileAwayEntry {
        var copy = self
        copy.before = nil; copy.after = nil
        return copy
    }

    /// What two imports of one write share: the session, the file and the text it left.
    public var key: String { "\(sessionID.uuidString)\n\(path)\n\(afterSHA256)" }
}
