import Foundation

/// The release this `alloy-host` (and the app that bundles it) belongs to. Content hashes (`HostPaths.version`) have no order,
/// so the app asks a running daemon to upgrade only when this is semver-greater than the daemon's `HelloResult.release`.
/// `scripts/release-macos.sh` refuses to build a release whose version differs from this.
public enum HostBuild {
    public static let release = "0.2.0"

    /// `a` is semver-greater than `b` (dotted integers; anything unparseable is never newer).
    public static func isNewer(_ a: String, than b: String) -> Bool {
        guard let x = parts(a), let y = parts(b) else { return false }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    private static func parts(_ version: String) -> [Int]? {
        let pieces = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !pieces.isEmpty, !pieces.contains(where: { $0 == nil }) else { return nil }
        return pieces.compactMap { $0 }
    }
}
