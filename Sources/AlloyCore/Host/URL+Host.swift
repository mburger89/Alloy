import Foundation

extension URL {
    /// The path without `.` and `..` for a project path on `host`. `standardizedFileURL` consults this Mac's disk (it strips
    /// `/private` and expands `~` against the local home), so only a local host gets it; any other host's path is
    /// normalised lexically.
    public func standardized(for host: any ProjectHost) -> URL {
        // host-local: this Mac's own standardisation, for a local project only.
        host.id == .local ? standardizedFileURL : standardized
    }
}
