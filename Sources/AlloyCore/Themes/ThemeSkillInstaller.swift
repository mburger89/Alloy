import Foundation

public enum ThemeSkillStatus: Equatable, Sendable {
    case notInstalled
    case current
    /// Some file is missing or its bytes differ: an older version, or edits made by the user.
    case different
}

public enum ThemeSkillInstallError: Error, Equatable, Sendable, LocalizedError {
    /// A relative path that is empty, absolute or climbs out of the skill directory.
    case unsafePath(String)

    public var errorDescription: String? {
        switch self {
        case .unsafePath(let path): return "\"\(path)\" is not a path inside the skill folder."
        }
    }
}

/// Where the theme skill is installed: Claude Code's own folder, or the shared folder other agents read.
public enum ThemeSkillTarget: String, CaseIterable, Sendable {
    case claudeCode, sharedAgents
}

/// Installs the theme skill into `<home>/.claude/skills/alloy-theme` (`.claudeCode`) or
/// `<home>/.agents/skills/alloy-theme` (`.sharedAgents`). These are the only places Alloy writes outside its own
/// data, and only when the user asks (Settings). The home is injected; tests pass a temporary one.
///
/// The calls are synchronous file I/O and not main-actor bound: call them from a detached task.
public struct ThemeSkillInstaller: Sendable {
    public let directory: URL
    public let target: ThemeSkillTarget

    public init(home: URL, target: ThemeSkillTarget = .claudeCode, skillName: String = "alloy-theme") {
        self.target = target
        directory = home.appendingPathComponent(target == .claudeCode ? ".claude" : ".agents", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent(skillName, isDirectory: true)
    }

    public func status(files: [String: String]) -> ThemeSkillStatus {
        let manager = FileManager.default
        var found = 0
        var same = true
        for (path, text) in files {
            guard (try? Self.check(path)) != nil else { return .different }
            guard let existing = manager.contents(atPath: directory.appendingPathComponent(path).path) else {
                same = false
                continue
            }
            found += 1
            if existing != Data(text.utf8) { same = false }
        }
        if found == 0 { return .notInstalled }
        return same ? .current : .different
    }

    /// Installs, but never over files that appeared after the caller read `.notInstalled`: then nothing is written and
    /// `.different` comes back, so the caller can ask the user first. Returns the status after the call.
    public func install(files: [String: String], expecting: ThemeSkillStatus) throws -> ThemeSkillStatus {
        let now = status(files: files)
        if now == .current { return .current }
        if expecting == .notInstalled && now == .different { return .different }
        try install(files: files)
        return status(files: files)
    }

    /// Writes every file atomically inside the skill directory. Files the user added there stay.
    public func install(files: [String: String]) throws {
        for path in files.keys { try Self.check(path) }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        for (path, text) in files {
            let url = directory.appendingPathComponent(path)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url, options: .atomic)
        }
    }

    // MARK: Folder installs

    /// Compares every regular file under `sourceFolder` (bytes and the owner-execute bit) with the installed copy.
    public func status(sourceFolder: URL) -> ThemeSkillStatus {
        let manager = FileManager.default
        var found = 0
        var same = true
        for (path, url) in Self.regularFiles(under: sourceFolder) {
            let installed = directory.appendingPathComponent(path)
            guard let existing = manager.contents(atPath: installed.path) else {
                same = false
                continue
            }
            found += 1
            if existing != manager.contents(atPath: url.path) || Self.isOwnerExecutable(installed) != Self.isOwnerExecutable(url) {
                same = false
            }
        }
        if found == 0 { return .notInstalled }
        return same ? .current : .different
    }

    /// Folder variant of `install(files:expecting:)`: same refusal rule, returns the status after the call.
    public func install(sourceFolder: URL, expecting: ThemeSkillStatus) throws -> ThemeSkillStatus {
        let now = status(sourceFolder: sourceFolder)
        if now == .current { return .current }
        if expecting == .notInstalled && now == .different { return .different }
        try install(sourceFolder: sourceFolder)
        return status(sourceFolder: sourceFolder)
    }

    /// Copies every regular file (not `.DS_Store`, not symlinks) and applies the source's POSIX permissions.
    /// Files the user added to the installed folder stay.
    public func install(sourceFolder: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        for (path, url) in Self.regularFiles(under: sourceFolder) {
            try Self.check(path)
            let destination = directory.appendingPathComponent(path)
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let permissions = (try manager.attributesOfItem(atPath: url.path))[.posixPermissions]
            try (manager.contents(atPath: url.path) ?? Data()).write(to: destination, options: .atomic)
            if let permissions {
                try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: destination.path)
            }
        }
    }

    /// Relative path and URL of each regular file under `root`, without following symlinks or listing `.DS_Store`.
    private static func regularFiles(under root: URL) -> [(String, URL)] {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: keys) else { return [] }
        var result: [(String, URL)] = []
        for case let url as URL in enumerator where url.lastPathComponent != ".DS_Store" {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(base.path + "/") else { continue }
            result.append((String(full.dropFirst(base.path.count + 1)), url))
        }
        return result.sorted { $0.0 < $1.0 }
    }

    private static func isOwnerExecutable(_ url: URL) -> Bool {
        let mode = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int ?? 0
        return mode & 0o100 != 0
    }

    @discardableResult
    static func check(_ path: String) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        if path.isEmpty || path.hasPrefix("/") || parts.contains(where: { $0 == ".." || $0 == "." || $0.isEmpty }) {
            throw ThemeSkillInstallError.unsafePath(path)
        }
        return path
    }
}
