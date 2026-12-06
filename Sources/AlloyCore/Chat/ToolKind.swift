import Foundation

public enum ToolKind: String, Sendable, CaseIterable {
    case read, search, shell, edit, write, web, subagent, todo, question, plan, mcp, other

    /// The kind an ACP tool kind is shown as (`delete` and `move` read as edits).
    public init?(acpKind: String?) {
        switch acpKind {
        case "read": self = .read
        case "edit", "delete", "move": self = .edit
        case "search": self = .search
        case "execute": self = .shell
        case "fetch": self = .web
        case "think", "other": self = .other
        default: return nil
        }
    }

    public static func classify(_ toolName: String) -> ToolKind {
        if toolName.hasPrefix("mcp__") { return .mcp }
        switch toolName {
        case "Read", "NotebookRead": return .read
        case "Grep", "Glob", "LS": return .search
        case "Bash", "BashOutput", "KillShell": return .shell
        case "Edit", "MultiEdit", "NotebookEdit": return .edit
        case "Write": return .write
        case "WebFetch", "WebSearch": return .web
        case "Agent", "Task": return .subagent
        case "TodoWrite": return .todo
        case "AskUserQuestion": return .question
        case "ExitPlanMode": return .plan
        default: return .other
        }
    }
}

public enum ToolSummary {
    /// One-line description of a tool call. Paths inside `projectRoot` are made relative; others stay absolute.
    /// `shortenPaths: false` keeps an outside path whole (an approval card must show the real target).
    /// `result` is the CLI's `tool_use_result`; when given, Read, Grep and Glob add their line, match and file counts.
    public static func line(toolName: String, input: JSONValue, projectRoot: URL, result: JSONValue? = nil, shortenPaths: Bool = true) -> String {
        let shown: (String, URL) -> String = shortenPaths ? { displayPath($0, root: $1) } : { relativePath($0, root: $1) }
        func str(_ key: String) -> String? {
            guard let s = input[key]?.stringValue, !s.isEmpty else { return nil }
            return s
        }
        if toolName.hasPrefix("mcp__") {
            let parts = toolName.dropFirst("mcp__".count).components(separatedBy: "__")
            guard parts.count >= 2, !parts[0].isEmpty else { return toolName }
            return "\(parts[0]) \u{00B7} \(parts.dropFirst().joined(separator: "__"))"
        }
        switch toolName {
        case "Read":
            guard let path = str("file_path").map({ shown($0, projectRoot) }) else { return toolName }
            if let n = result?["file"]?["numLines"]?.intValue { return "\(path) \u{00B7} \(count(n, "line"))" }
            return path
        case "Edit", "Write":
            return str("file_path").map { shown($0, projectRoot) } ?? toolName
        case "Bash":
            return str("command").map { String($0.prefix(120)) } ?? toolName
        case "Grep":
            guard let pattern = str("pattern") else { return toolName }
            if let result {
                if let n = result["numMatches"]?.intValue { return "\"\(pattern)\" \u{00B7} \(count(n, "match", plural: "matches"))" }
                if result["mode"]?.stringValue == "content", let n = result["numLines"]?.intValue {
                    return "\"\(pattern)\" \u{00B7} \(count(n, "match", plural: "matches"))"
                }
                if let n = result["numFiles"]?.intValue { return "\"\(pattern)\" \u{00B7} \(count(n, "file"))" }
            }
            if let path = str("path") { return "\(pattern) in \(shown(path, projectRoot))" }
            return pattern
        case "Glob":
            guard let pattern = str("pattern") else { return toolName }
            if let n = result?["numFiles"]?.intValue { return "\(pattern) \u{00B7} \(count(n, "file"))" }
            return pattern
        case "WebFetch": return str("url") ?? toolName
        case "WebSearch": return str("query") ?? toolName
        case "Agent": return str("description") ?? toolName
        default: return toolName
        }
    }

    private static func count(_ n: Int, _ noun: String, plural: String? = nil) -> String {
        "\(n) \(n == 1 ? noun : (plural ?? noun + "s"))"
    }

    /// `relativePath`, and for an absolute path outside the project only its last two parts ("\u{2026}/dir/file"); the
    /// full path belongs in a tooltip. Paths of two parts or fewer stay as they are.
    public static func displayPath(_ path: String, root: URL) -> String {
        let rel = relativePath(path, root: root)
        guard rel.hasPrefix("/") else { return rel }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 2 else { return rel }
        return "\u{2026}/" + parts.suffix(2).joined(separator: "/")
    }

    public static func relativePath(_ path: String, root: URL) -> String {
        func norm(_ p: String) -> String {
            // host-local: no host in scope (transcript display of a tool's path); a remote path under /private would lose that prefix, a known display-only gap
            var s = URL(fileURLWithPath: p).standardizedFileURL.path
            if s.hasPrefix("/private/") { s = String(s.dropFirst("/private".count)) }
            return s
        }
        let r = norm(root.path)
        let p = norm(path)
        let prefix = r.hasSuffix("/") ? r : r + "/"
        if p.hasPrefix(prefix) { return String(p.dropFirst(prefix.count)) }
        return path
    }
}
