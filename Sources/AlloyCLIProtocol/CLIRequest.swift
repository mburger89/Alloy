import Foundation

/// One file or folder to open. The path is absolute and standardized; line and column are 1-based.
public struct CLIOpenItem: Codable, Equatable, Sendable {
    public var path: String
    public var line: Int?
    public var column: Int?

    public init(path: String, line: Int? = nil, column: Int? = nil) {
        self.path = path
        self.line = line
        self.column = column
    }
}

public struct CLIOpenRequest: Codable, Equatable, Sendable {
    public var id: UUID
    public var items: [CLIOpenItem]

    public init(id: UUID = UUID(), items: [CLIOpenItem]) {
        self.id = id
        self.items = items
    }
}

public enum CLIOpenOutcome: Codable, Equatable, Sendable {
    case opened
    case refused(String)
}
