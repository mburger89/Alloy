import Foundation

/// Limits of the MCP/hook HTTP endpoint that the daemon's tool bridge also honours, kept apart from `LocalServer`
/// (which needs Network.framework and so exists only where that does).
public enum MCPLimits {
    /// The largest request or reply body an MCP call or hook may carry.
    public static let maxBodyBytes = 4 * 1024 * 1024
    /// How long a hook handler may take before the CLI is answered `{}` and proceeds.
    public static let hookDeadline: Duration = .seconds(1)
}
