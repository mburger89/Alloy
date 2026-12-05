import Foundation

/// Why `project/write` from a plugin is refused. The raw value is the `reason` in the error's data.
public enum PluginWriteRefusal: String, Sendable, Error {
    /// The file is open with unsaved edits.
    case dirty
    /// A Claude Code session has a pending change to the file.
    case claudeEditing
    /// The path is absolute, climbs out with `..`, or a symlink resolves outside the project.
    case outsideProject
    /// The path is, or resolves into, a `.claude` or `.git` folder (git hooks would make a write into code execution).
    case protectedPath
    /// The project is on another machine that cannot be written now: offline, or open on another Mac.
    case readOnly
}

extension Workspace {
    /// The project-relative form of a plugin-supplied path, or nil when it is absolute, empty or climbs out with `..`.
    public static func pluginRelativePath(_ path: String) -> String? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") else { return nil }
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { return nil }
            parts.append(part)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    /// Resolves a plugin's path to the file it names and checks it stays inside the project (symlinks resolved). Returns the
    /// project-relative path and URL, or the refusal. `.claude` and `.git` anywhere in the path, or in what it resolves to,
    /// are `protectedPath` (the caller decides whether reads care).
    func pluginResolve(_ path: String) -> Result<(relative: String, url: URL, protected: Bool), PluginWriteRefusal> {
        assert(host.id == .local, "pluginResolve is the local twin; a remote project resolves through pluginResolveOnHost")
        guard let relative = Self.pluginRelativePath(path) else { return .failure(.outsideProject) }
        // host-local: sync local twin of pluginResolveOnHost, which asks the host for a remote project
        let root = projectRoot.resolvingSymlinksInPath()
        // host-local: sync local twin of pluginResolveOnHost, which asks the host for a remote project
        let url = projectRoot.appendingPathComponent(relative)
        // Resolve the deepest ancestor that exists, then append the rest, so a not-yet-created file still checks out.
        var existing = url
        var tail: [String] = []
        // host-local: sync local twin of pluginResolveOnHost, which asks the host for a remote project
        while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            tail.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        // host-local: sync local twin of pluginResolveOnHost, which asks the host for a remote project
        var resolved = existing.resolvingSymlinksInPath()
        for part in tail { resolved.appendPathComponent(part) }
        return checkResolved(relative: relative, url: url, root: root, resolved: resolved)
    }

    /// `pluginResolve` for any host: a remote project's links are resolved by the host, not on this Mac's disk. A local host
    /// answers exactly as `pluginResolve` does.
    public func pluginResolveOnHost(_ path: String) async -> Result<(relative: String, url: URL, protected: Bool), PluginWriteRefusal> {
        guard host.id != .local else { return pluginResolve(path) }
        guard let relative = Self.pluginRelativePath(path) else { return .failure(.outsideProject) }
        let fs = host.fs
        let root = await fs.realpath(projectRoot)
        let url = projectRoot.appendingHostPath(relative)
        var existing = url
        var tail: [String] = []
        while await fs.kind(existing) == .missing, existing.pathComponents.count > 1 {
            tail.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var resolved = await fs.realpath(existing)
        for part in tail { resolved.appendPathComponent(part) }
        return checkResolved(relative: relative, url: url, root: root, resolved: resolved)
    }

    private func checkResolved(relative: String, url: URL, root: URL, resolved: URL)
        -> Result<(relative: String, url: URL, protected: Bool), PluginWriteRefusal> {
        let rootParts = root.pathComponents, resolvedParts = resolved.pathComponents
        guard resolvedParts.count >= rootParts.count, Array(resolvedParts.prefix(rootParts.count)) == rootParts else {
            return .failure(.outsideProject)
        }
        let inside = resolvedParts.dropFirst(rootParts.count)
        // Folder names compare case-insensitively (APFS and HFS+ volumes usually are), and a project that itself lives inside
        // a `.claude` or `.git` folder is as protected as one beside them.
        let names: Set<String> = [".claude", ".git"]
        func isProtectedName(_ part: some StringProtocol) -> Bool { names.contains(part.lowercased()) }
        let isProtected = relative.split(separator: "/").contains(where: isProtectedName) || inside.contains(where: isProtectedName)
            || rootParts.contains(where: isProtectedName) || projectRoot.pathComponents.contains(where: isProtectedName)
        return .success((relative, url, isProtected))
    }

    /// Why a plugin may not write `path` now, or nil when it may.
    func pluginWriteRefusal(for path: String) -> PluginWriteRefusal? {
        assert(host.id == .local, "pluginWriteRefusal is the local twin; a remote project uses pluginWriteRefusalOnHost")
        switch pluginResolve(path) {
        case .failure(let refusal): return refusal
        case .success(let target):
            if target.protected { return .protectedPath }
            if document(target.relative)?.isDirty == true { return .dirty }
            if overlapIndex.hasProposal(path: target.relative) { return .claudeEditing }
            return nil
        }
    }

    /// `pluginWriteRefusal(for:)` for any host.
    public func pluginWriteRefusalOnHost(for path: String) async -> PluginWriteRefusal? {
        if remoteReadOnlyReason != nil { return .readOnly }
        switch await pluginResolveOnHost(path) {
        case .failure(let refusal): return refusal
        case .success(let target):
            if target.protected { return .protectedPath }
            if document(target.relative)?.isDirty == true { return .dirty }
            if overlapIndex.hasProposal(path: target.relative) { return .claudeEditing }
            return nil
        }
    }
}
