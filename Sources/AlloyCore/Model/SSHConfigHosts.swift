import Foundation

/// The host aliases an ssh config names.
public enum SSHConfigHosts {
    /// The aliases on the `Host` lines of `text`, in file order, once each. Patterns (`*`, `?`) and negations (`!`) are
    /// skipped, and so are names ssh could not be given safely. `Include` is not followed.
    public static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        var hosts: [String] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = rawLine.drop { $0 == " " || $0 == "\t" }
            if let hash = line.firstIndex(of: "#") { line = line[..<hash] }
            // `Host a b` or `Host=a b`.
            guard line.lowercased().hasPrefix("host"), let afterKeyword = line.index(line.startIndex, offsetBy: 4, limitedBy: line.endIndex) else { continue }
            let rest = line[afterKeyword...]
            guard let first = rest.first, first == " " || first == "\t" || first == "=" else { continue }
            let names = tokens(rest.drop { $0 == " " || $0 == "\t" || $0 == "=" })
            // A quoted pattern with a blank (`"my box"`) is one token that `isValidAlias` refuses: skipped, never split.
            for name in names where !name.contains(where: { "*?!".contains($0) }) && RemoteTarget.isValidAlias(name) {
                if seen.insert(name).inserted { hosts.append(name) }
            }
        }
        return hosts
    }

    /// Splits on blanks; a double-quoted token (`"my box"`) is one token, without its quotes. An unterminated quote
    /// makes the rest one token.
    private static func tokens(_ text: Substring) -> [String] {
        var result: [String] = [], current = "", quoted = false, started = false
        for c in text {
            if c == "\"" { quoted.toggle(); started = true }
            else if !quoted && (c == " " || c == "\t") {
                if started { result.append(current); current = ""; started = false }
            } else { current.append(c); started = true }
        }
        if started { result.append(current) }
        return result
    }

    // `~/.ssh/config` of the current user (the default seam; tests pass their own file).
    // host-local: the laptop's own ssh config, read by the Connect window on this Mac
    public static var defaultFile: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config") }

    /// The aliases in `file`; none when it can't be read.
    public static func load(from file: URL) -> [String] {
        // host-local: reads the laptop's ssh config (or a test file), never a project path
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return parse(text)
    }
}
