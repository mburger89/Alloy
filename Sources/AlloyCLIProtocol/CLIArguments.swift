import Foundation

public enum CLICommand: Equatable {
    case help, version, activate
    case open([CLIOpenItem], missing: [String])
}

public enum CLIArgumentError: Error, Equatable {
    case unknownFlag(String)
}

public enum CLIArguments {
    /// Parses the command line. `exists` is injected so the rules are testable without a disk.
    public static func parse(_ argv: [String], cwd: String, exists: (String) -> Bool) throws -> CLICommand {
        if argv.isEmpty { return .activate }
        var items: [CLIOpenItem] = []
        var missing: [String] = []
        var flagsEnded = false
        for arg in argv {
            if !flagsEnded {
                if arg == "--" { flagsEnded = true; continue }
                switch arg {
                case "-h", "--help": return .help
                case "-v", "--version": return .version
                default:
                    if arg.hasPrefix("-"), arg.count > 1 { throw CLIArgumentError.unknownFlag(arg) }
                }
            }
            if let item = resolve(arg, cwd: cwd, exists: exists) { items.append(item) } else { missing.append(arg) }
        }
        if items.isEmpty, missing.isEmpty { return .activate }
        return .open(items, missing: missing)
    }

    private static func absolute(_ path: String, cwd: String) -> String {
        let full = path.hasPrefix("/") ? path : cwd + "/" + path
        return URL(fileURLWithPath: full).standardizedFileURL.path
    }

    private static func resolve(_ arg: String, cwd: String, exists: (String) -> Bool) -> CLIOpenItem? {
        guard !arg.isEmpty else { return nil }
        let literal = absolute(arg, cwd: cwd)
        if exists(literal) { return CLIOpenItem(path: literal) }
        // Trailing :N or :N:M (digits only, both at least 1) on a path that does not exist as written.
        // If the path left after stripping :N:M is missing, retry stripping only :M (so `file:12:5` can be `file:12` line 5).
        let parts = arg.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        func number(_ s: String) -> Int? {
            guard !s.isEmpty, s.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(s), n >= 1 else { return nil }
            return n
        }
        for count in [2, 1] where parts.count > count {
            let tail = parts.suffix(count).compactMap(number)
            guard tail.count == count else { continue }
            let stripped = absolute(parts.dropLast(count).joined(separator: ":"), cwd: cwd)
            guard exists(stripped) else { continue }
            return CLIOpenItem(path: stripped, line: tail[0], column: tail.count > 1 ? tail[1] : nil)
        }
        return nil
    }
}
