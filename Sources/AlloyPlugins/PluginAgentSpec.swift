import Foundation

/// An ACP agent a plugin contributes. The command is either a path inside the plugin folder or a bare name looked up on
/// PATH when the agent starts; neither is checked for existence when the manifest loads.
public struct PluginAgentSpec: Equatable, Sendable {
    public var id: String
    public var name: String
    public var command: String
    public var args: [String]
    public var env: [String: String]
    public var installHint: String?

    public init(id: String, name: String, command: String, args: [String] = [], env: [String: String] = [:],
                installHint: String? = nil) {
        self.id = id
        self.name = name
        self.command = command
        self.args = args
        self.env = env
        self.installHint = installHint
    }
}
