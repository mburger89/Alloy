import Foundation

/// The project's files as relative paths: `git ls-files` inside a repository, a directory walk otherwise. Filled by
/// ``refresh()``; ``paths()`` returns the cache, so filtering per keystroke never touches the disk.
public actor FileIndex {
    public static let maxPaths = 100_000
    static let skippedDirectories: Set<String> = [".git", ".build", "node_modules", ".swiftpm", "DerivedData",
                                                  "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache"]
    /// Compiled output that is never a file to open.
    static let skippedExtensions: Set<String> = ["pyc", "pyo", "pyd", "o", "obj", "class", "dylib", "so", "a", "dll", "exe"]

    /// True for a path inside a cache directory or with a compiled-output extension. Applies to a git listing too
    /// (compiled files can be tracked); files git ignores never reach the listing.
    nonisolated static func isNoise(_ path: String, tracked: Bool = false) -> Bool {
        let parts = path.split(separator: "/")
        // A git listing keeps `.swiftpm` (its shared schemes are committed); the walk skips it with the other build state.
        let skipped = tracked ? skippedDirectories.subtracting([".swiftpm"]) : skippedDirectories
        if parts.dropLast().contains(where: { skipped.contains(String($0)) }) { return true }
        guard let name = parts.last, let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return skippedExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    private let root: URL
    private let host: any ProjectHost
    private var cached: [String] = []
    private var truncated = false

    public init(root: URL, host: any ProjectHost) { self.root = root; self.host = host }

    /// Rescans the project. The scan runs on a detached task, so the git process and the walk never block this actor
    /// or the main actor.
    public func refresh() async {
        let root = root, host = host
        let result = await Task.detached(priority: .userInitiated) { await Self.scanAll(root, host: host) }.value
        cached = result.paths
        truncated = result.truncated
    }

    /// Rescans like `refresh()`, for a host on another machine: the new listing replaces the cache only when the host
    /// gave a real answer (see `scan`) and `stillValid` agrees once the scan is done (it says no when the link dropped
    /// meanwhile). Either way a failed scan never reads as an empty or partial project. Returns whether the cache was
    /// replaced.
    public func refresh(validating stillValid: @Sendable () async -> Bool) async -> Bool {
        let root = root, host = host
        let scanned = await Task.detached(priority: .userInitiated) { await Self.scan(root, host: host) }.value
        guard let result = scanned, await stillValid() else { return false }
        cached = result.paths
        truncated = result.truncated
        return true
    }

    public func paths() -> [String] { cached }

    /// True when the project has more than ``maxPaths`` files and the listing stops at the limit.
    public var isTruncated: Bool { truncated }

    /// The listing through `host`: `git ls-files` via `host.processes.git`, one batched existence check, and a batched
    /// walk when `root` is not in a git work tree. A remote host answers each batch in one round trip.
    nonisolated static func scanAll(_ root: URL, host: any ProjectHost) async -> (paths: [String], truncated: Bool) {
        await scan(root, host: host) ?? ([], true)
    }

    /// `scanAll`, or nil when a host on another machine gave an unknown answer: a git run that never reached it, the
    /// empty, truncated walk it returns when it cannot be reached, or an existence check that found none of a non-empty
    /// chunk (`existingFiles` answers `[]` on a failure) while the host then does not answer a probe of the root. Never nil
    /// for this Mac.
    nonisolated static func scan(_ root: URL, host: any ProjectHost) async -> (paths: [String], truncated: Bool)? {
        switch await gitListing(root, host: host) {
        case .files(let listed): return (Array(listed.prefix(maxPaths)), listed.count > maxPaths)
        case .unknown: return nil
        case .notARepository:
            let walked = await host.fs.walkFiles(under: root, skipping: skippedDirectories, maxPaths: maxPaths)
            if !host.fs.isLocal && walked.paths.isEmpty && walked.truncated { return nil }
            return (walked.paths.filter { !isNoise($0) }, walked.truncated)
        }
    }

    enum GitListing { case files([String]), notARepository, unknown }

    /// `.notARepository` when `root` is not in a git work tree or git is unusable on the host (the host's `git` then
    /// reports a failure status; the local one never runs the `/usr/bin/git` shim without a developer toolchain).
    nonisolated static func gitListing(_ root: URL, host: any ProjectHost) async -> GitListing {
        // The old scan had no timeout; a very large repository must not fall back to the walk (it would list ignored
        // files), so the bounds only catch a hung git. stderr is captured (capped) by the runner instead of discarded.
        let run = await host.processes.git(["ls-files", "--cached", "--others", "--exclude-standard", "-z"], in: root,
                                           stdin: nil, readOnly: true, terminateAfter: 600, killAfter: 610)
        // A run that never reached a remote host says nothing about the repository.
        if run.unreachable, !host.fs.isLocal { return .unknown }
        guard run.status == 0, !run.timedOut else { return .notARepository }
        var seen = Set<String>()
        var candidates: [String] = []
        for part in run.stdout.split(separator: 0) {
            let path = String(decoding: part, as: UTF8.self)
            // Tracked compiled output and caches are not files to open (a `.swiftpm` scheme is: see `isNoise`).
            if !path.isEmpty, !isNoise(path, tracked: true), seen.insert(path).inserted { candidates.append(path) }
        }
        // A tracked file removed from disk is still in the index; it is not a file the tree can open. Existence is
        // checked in chunks of one past the limit: usually one call, and a huge repository stops once it has enough.
        var result: [String] = []
        var start = 0
        while start < candidates.count, result.count <= maxPaths {
            let end = min(candidates.count, start + maxPaths + 1)
            let found = await host.fs.existingFiles(Array(candidates[start..<end]), under: root)
            // A remote host answers `[]` when the link dropped mid-scan. One cheap probe tells: a host that still
            // answers means the files really are gone; one that does not leaves the listing unknown, not empty.
            if found.isEmpty, !host.fs.isLocal, await host.fs.kind(root) != .directory { return .unknown }
            result += found
            start = end
        }
        return .files(result)
    }
}
