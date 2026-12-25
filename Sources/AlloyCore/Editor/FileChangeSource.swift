import Foundation

/// A stream of file changes under a project: each element is a batch of absolute paths.
public protocol FileChangeSource: Sendable {
    func changes() -> AsyncStream<[String]>
}

public enum FileWatchPaths {
    /// The path with every symlink resolved (`/var` becomes `/private/var` on macOS), which is how a file watcher reports it.
    public static func realPath(_ path: String) -> String {
        // host-local: resolves a path on the disk this process runs on; a remote project asks host.fs.realpath
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }

    // host-local: resolves a path on the disk this process runs on
    public static func realPath(_ url: URL) -> String { realPath(url.path) }
}

extension FileWatchPaths {
    /// How long a watcher coalesces events before it delivers a batch; the same on every platform.
    public static let latency: TimeInterval = 0.1

    static let ignoredNames: Set<String> = [".build", "node_modules", ".swiftpm"]

    static func isIgnoredName(_ name: String) -> Bool { ignoredNames.contains(name) }

    /// Whether `path` lies under a directory no watcher reports. Only the part below `root` counts, so a project that itself
    /// lives under `node_modules/` still reports. `.git/` is not ignored: the workspace hands it to its `gitChanged` hook.
    public static func isIgnored(_ path: String, root: String) -> Bool {
        let below = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
        return below.split(separator: "/", omittingEmptySubsequences: true).contains { ignoredNames.contains(String($0)) }
    }
}

/// Makes the platform's file watcher for this machine's disk.
public enum FileChangeSources {
    public static func make(root: URL) -> any FileChangeSource {
        #if canImport(CoreServices)
        return FSEventsSource(root: root)
        #else
        return InotifySource(root: root)
        #endif
    }
}
