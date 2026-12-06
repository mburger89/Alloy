import Foundation

/// What a new Alloy process started through LaunchServices must be told: an app launched that way gets the system's environment,
/// not this process's, so the data folder override has to be passed along or the window would read and write the real one.
public enum NewInstanceEnvironment {
    /// `ALLOY_DATA_DIR`, only when it is set and not empty.
    public static func forwarded(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        guard let dir = environment["ALLOY_DATA_DIR"], !dir.isEmpty else { return [:] }
        return ["ALLOY_DATA_DIR": dir]
    }
}
