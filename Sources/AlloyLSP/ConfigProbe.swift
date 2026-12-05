import AlloyCore
import Foundation

/// Finds out whether a project has the config files a linter needs (`ServerConfig.requiresConfigFiles`), walking from
/// the file's folder up to the workspace root. The manager calls it off the main actor and caches the answers.
public struct ConfigProbe: Sendable {
    public var exists: @Sendable (URL) -> Bool
    /// Reads a file; only used for `file#key` entries, and only when no plain name matched in that folder.
    public var read: @Sendable (URL) -> Data?

    /// Set when the probe reads the project host's files; `hasConfigAsync` then uses it and the closures are unused.
    public let fs: (any HostFileSystem)?

    /// True when the probe reads this Mac's disk directly (the closure probe), false when it asks a host's file system.
    public var isLocal: Bool { fs?.isLocal ?? true }

    /// A probe over the project host's filesystem. Ask it with `hasConfigAsync`.
    public init(fs: any HostFileSystem) {
        self.fs = fs
        self.exists = { _ in false }
        self.read = { _ in nil }
    }

    public init(exists: @escaping @Sendable (URL) -> Bool,
                // host-local: local probe; a remote project uses init(fs:), which asks the host
                read: @escaping @Sendable (URL) -> Data? = { try? Data(contentsOf: $0) }) {
        self.exists = exists
        self.read = read
        self.fs = nil
    }

    // host-local: local probe; a remote project uses init(fs:), which asks the host
    public static let live = ConfigProbe(exists: { FileManager.default.fileExists(atPath: $0.path) })

    /// The extensions a trailing `*` stands for (`eslint.config.*`, `.eslintrc.*`).
    static let wildcardExtensions = ["js", "cjs", "mjs", "ts", "cts", "mts", "json", "yaml", "yml"]

    /// The names split into plain files and `file#key` pairs.
    private static func split(_ names: [String]) -> (plain: [String], keyed: [(file: String, key: String)]) {
        let keyed = names.compactMap { name -> (file: String, key: String)? in
            guard let hash = name.firstIndex(of: "#") else { return nil }
            return (String(name[..<hash]), String(name[name.index(after: hash)...]))
        }
        return (names.filter { !$0.contains("#") }, keyed)
    }

    /// The folders to look in, nearest first: the folder of `path`, then each parent up to `root` inclusive (only the
    /// folder itself when `path` is outside `root`).
    private static func folders(for path: String, root: URL, local: Bool) -> [URL] {
        // host-local: this Mac's standardisation, only for a local project (`hasConfig`); `hasConfigAsync` is lexical.
        func standard(_ u: URL) -> URL { local ? u.standardizedFileURL : u.standardized }
        let rootURL = standard(root)
        // host-local: this Mac's own URL construction (it stats), only for a local project; a remote one never stats.
        let file = local ? (path.hasPrefix("/") ? URL(fileURLWithPath: path) : rootURL.appendingPathComponent(path))
                         : (path.hasPrefix("/") ? URL.hostPath(path) : rootURL.appendingHostPath(path))
        var dir = standard(file).deletingLastPathComponent()
        let inside = dir.path == rootURL.path || dir.path.hasPrefix(rootURL.path + "/")
        var out = [dir]
        while inside, dir.path != rootURL.path {
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
            out.append(dir)
        }
        return out
    }

    /// Whether any of `names` exists in the folder of `path` or one above it, up to `root` inclusive. The nearest
    /// folder wins: each folder is checked fully before its parent, and a folder's `package.json` is read only when
    /// that folder has none of the plain config files. `path` is
    /// project relative (or absolute). A name ending in `*` matches any of the usual config extensions;
    /// `file#key` means `file` is a JSON object with a top-level `key`.
    public func hasConfig(for path: String, names: [String], root: URL) -> Bool {
        guard !names.isEmpty else { return true }
        let (plain, keyed) = Self.split(names)
        for dir in Self.folders(for: path, root: root, local: true) {
            for name in plain {
                // host-local: local twin: hasConfigAsync asks the host for a remote project
                for candidate in Self.expand(name) where exists(dir.appendingPathComponent(candidate)) { return true }
            }
            for (file, key) in keyed {
                // host-local: local twin: hasConfigAsync asks the host for a remote project
                let url = dir.appendingPathComponent(file)
                guard exists(url), let data = read(url), Self.hasKey(data, key) else { continue }
                return true
            }
        }
        return false
    }

    /// `hasConfig` through the host's filesystem (or the closures when there is none); the same walk and precedence.
    public func hasConfigAsync(for path: String, names: [String], root: URL) async -> Bool {
        guard let fs else { return hasConfig(for: path, names: names, root: root) }
        guard !names.isEmpty else { return true }
        let (plain, keyed) = Self.split(names)
        for dir in Self.folders(for: path, root: root, local: false) {
            for name in plain {
                for candidate in Self.expand(name) where await fs.kind(dir.appendingHostPath(candidate)) != .missing { return true }
            }
            for (file, key) in keyed {
                let url = dir.appendingHostPath(file)
                guard await fs.kind(url) != .missing, let data = try? await fs.read(url, limit: nil), Self.hasKey(data, key) else { continue }
                return true
            }
        }
        return false
    }

    private static func hasKey(_ data: Data, _ key: String) -> Bool {
        if case .object(let object)? = JSONValue.parse(data) { return object[key] != nil }
        return false
    }

    private static func expand(_ name: String) -> [String] {
        guard name.hasSuffix("*") else { return [name] }
        let stem = String(name.dropLast())
        return wildcardExtensions.map { stem + $0 }
    }
}
