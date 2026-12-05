import Foundation

/// A project folder on a server: the ssh host alias and the absolute path on that host.
public struct RemoteTarget: Hashable, Codable, Sendable {
    public var alias: String
    public var path: String

    public init(alias: String, path: String) { self.alias = alias; self.path = path }

    /// The launch-argument scheme.
    public static let scheme = "alloy-remote://"

    /// Whether `alias` is safe to hand to `ssh` as a host: exactly `SSHTarget`'s whitelist, `[A-Za-z0-9._@:\[\]-]`,
    /// nonempty and never starting with "-" (it would read as an option).
    public static func isValidAlias(_ alias: String) -> Bool {
        guard !alias.isEmpty, !alias.hasPrefix("-") else { return false }
        return alias.utf8.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true  // 0-9 A-Z a-z
            case UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "@"), UInt8(ascii: ":"),
                 UInt8(ascii: "["), UInt8(ascii: "]"), UInt8(ascii: "-"): true
            default: false
            }
        }
    }

    /// A shell script (for a `.command` file) that runs `ssh -- <alias>`, with the alias single-quoted so nothing in it is
    /// interpreted by the shell. Nil for an invalid alias.
    public static func sshCommandScript(alias: String) -> String? {
        guard isValidAlias(alias) else { return nil }
        return "#!/bin/sh\nexec ssh -- \(shellQuoted(alias))\n"
    }

    /// `text` as one POSIX shell word: single-quoted, each `'` written `'\''`. The alias whitelist already keeps quotes
    /// out of `sshCommandScript`; this stays as defence in depth for any later caller.
    public static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static let pathAllowed = unreserved.union(CharacterSet(charactersIn: "/"))

    /// `alloy-remote://<alias, percent-encoded><path, percent-encoded>`. The alias is encoded fully, so the first "/" starts
    /// the path.
    public var argument: String {
        Self.scheme + (alias.addingPercentEncoding(withAllowedCharacters: Self.unreserved) ?? "")
            + (path.addingPercentEncoding(withAllowedCharacters: Self.pathAllowed) ?? "")
    }

    /// Parses ``argument``. Nil unless the text has the scheme, a valid alias and an absolute path.
    public init?(argument: String) {
        guard argument.hasPrefix(Self.scheme) else { return nil }
        let rest = argument.dropFirst(Self.scheme.count)
        guard let slash = rest.firstIndex(of: "/"),
              let alias = String(rest[..<slash]).removingPercentEncoding,
              let path = String(rest[slash...]).removingPercentEncoding,
              Self.isValidAlias(alias), !path.unicodeScalars.contains("\0") else { return nil }
        self.init(alias: alias, path: path)
    }
}

/// One entry of the recent-projects list: a local folder or a folder on a server.
public struct RecentProject: Codable, Hashable, Sendable {
    public var local: String?
    public var remote: RemoteTarget?
    public var opened: Date

    public init(local: String? = nil, remote: RemoteTarget? = nil, opened: Date = Date()) {
        self.local = local; self.remote = remote; self.opened = opened
    }
}

extension AlloySettings {
    public static let maxRecentProjects = 12

    /// Puts `project` first, dropping an earlier entry for the same folder, and keeps the newest 12.
    public mutating func recordRecent(_ project: RecentProject) {
        recentProjects.removeAll { $0.local == project.local && $0.remote == project.remote }
        recentProjects.insert(project, at: 0)
        if recentProjects.count > Self.maxRecentProjects { recentProjects.removeLast(recentProjects.count - Self.maxRecentProjects) }
    }
}
