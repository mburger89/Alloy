import Foundation

/// `/proc/<pid>/smaps_rollup` of a process on Linux, as the tests read it. Sizes are in kB, as the kernel writes them.
public struct ProcRollup: Sendable {
    public var fields: [String: Int] = [:]

    public init(_ text: String) {
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2, parts[0].hasSuffix(":"), let value = Int(parts[1]) else { continue }
            fields[String(parts[0].dropLast())] = value
        }
    }

    /// The process's own data, the counterpart of the macOS physical footprint and what the 15 MB idle limit counts:
    /// Anonymous + Swap. The binary's clean code pages are not in it (user decision, 2026-12-22).
    public var anonymousKB: Int { (fields["Anonymous"] ?? 0) + (fields["Swap"] ?? 0) }
    public var privateKB: Int { (fields["Private_Clean"] ?? 0) + (fields["Private_Dirty"] ?? 0) }
    public var rssKB: Int { fields["Rss"] ?? 0 }
    /// What is resident and not anonymous: the pages of the binary.
    public var fileKB: Int { rssKB - (fields["Anonymous"] ?? 0) }

    /// Every figure, for a log line or a failure message.
    public var summary: String { "anonymous + swap \(anonymousKB) KB (rss \(rssKB) KB, file \(fileKB) KB, private \(privateKB) KB)" }

    /// Throws when the file cannot be read or has no `Rss` or `Anonymous` line, so a limit cannot pass on a figure of 0.
    public static func read(pid: Int32) throws -> ProcRollup {
        let rollup = ProcRollup(try String(contentsOfFile: "/proc/\(pid)/smaps_rollup", encoding: .utf8))
        guard rollup.fields["Rss"] != nil, rollup.fields["Anonymous"] != nil else { throw Unreadable(pid: pid) }
        return rollup
    }

    public struct Unreadable: Error { public let pid: Int32 }
}
