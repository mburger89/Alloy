import Foundation

extension URL {
    /// A file URL for `path` on a project host. `URL(fileURLWithPath:)` stats this Mac's disk to choose a directory hint,
    /// which is wrong for a remote path (the same path may name something else here, or nothing) and costs a syscall.
    /// This never stats: the trailing-slash-free path is a file unless `isDirectory` says otherwise.
    public static func hostPath(_ path: String, isDirectory: Bool = false) -> URL {
        URL(filePath: path, directoryHint: isDirectory ? .isDirectory : .notDirectory)
    }

    /// `self` with `component` appended, without a stat (`appendingPathComponent(_:)` stats to choose the hint).
    public func appendingHostPath(_ component: String, isDirectory: Bool = false) -> URL {
        appending(path: component, directoryHint: isDirectory ? .isDirectory : .notDirectory)
    }
}
