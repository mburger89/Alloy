import CryptoKit
import Foundation

/// The name of a project's shared store directory on a host, `<hello.storeRoot>/<key>`. The daemon's store-ownership rule
/// (`Projects`) and the app's `RemoteHost.projectStore` both use this, so the two can never disagree.
public enum ProjectStoreKey {
    /// The key of `root`: the first 16 hex characters of the SHA-256 of its normalized path (`normalize`).
    public static func of(root: String) -> String { hash(normalize(root)) }

    /// The first 16 hex characters of the SHA-256 of `path`, as given.
    public static func hash(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// An absolute path with `.`, `..` and repeated slashes resolved, lexically (no symlink is followed); a relative path stays
    /// relative.
    public static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(part)
        }
        let joined = parts.joined(separator: "/")
        return path.hasPrefix("/") ? "/" + joined : joined
    }
}
