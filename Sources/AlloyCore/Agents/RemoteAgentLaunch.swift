import Foundation

/// What a session that runs on a remote host asks that host to offer its agent: Alloy's MCP server, the edit hooks, and the
/// guidance text that goes with the MCP server. The host builds the launch files itself (with its own token), so nothing
/// secret is part of the request.
public struct AlloyToolsRequest: Codable, Sendable, Equatable {
    public var mcp: Bool
    public var hooks: Bool
    public var guidance: String?
    public init(mcp: Bool, hooks: Bool, guidance: String? = nil) { self.mcp = mcp; self.hooks = hooks; self.guidance = guidance }

    private enum CodingKeys: String, CodingKey { case mcp, hooks, guidance }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mcp = try c.decodeIfPresent(Bool.self, forKey: .mcp) ?? false
        hooks = try c.decodeIfPresent(Bool.self, forKey: .hooks) ?? false
        guidance = try c.decodeIfPresent(String.self, forKey: .guidance)
    }
}

/// The part of an `ACPLaunchConfiguration` that can travel to the host that runs the agent. Closures (file service, history,
/// leading context, file reads) are the host's own; the MCP descriptor is rebuilt there; the login PATH is the host's.
///
/// `env` holds the agent's plain variables only. A variable that is kept in the Keychain (named in `secretNames`, or named like a
/// credential) is never part of it: the host uses its own logins.
public struct RemoteACPLaunch: Codable, Sendable, Equatable {
    public var agentID: String
    public var executable: String
    public var arguments: [String]
    public var projectDirectory: String
    public var sessionID: UUID
    public var acpSessionID: String?
    public var resume: ACPResumeMode
    public var env: [String: String]
    public var systemPrompt: String?
    public var autoAllowAlloyTools: Bool
    public var autoAllowThemeTools: Bool
    public var promptWithoutTools: String?
    public var toolsUnavailableNotice: String?

    public init(agentID: String, executable: String, arguments: [String], projectDirectory: String, sessionID: UUID,
                acpSessionID: String? = nil, resume: ACPResumeMode = .new, env: [String: String] = [:],
                systemPrompt: String? = nil, autoAllowAlloyTools: Bool = false, autoAllowThemeTools: Bool = false,
                promptWithoutTools: String? = nil, toolsUnavailableNotice: String? = nil) {
        self.agentID = agentID; self.executable = executable; self.arguments = arguments
        self.projectDirectory = projectDirectory; self.sessionID = sessionID; self.acpSessionID = acpSessionID
        self.resume = resume; self.env = env; self.systemPrompt = systemPrompt
        self.autoAllowAlloyTools = autoAllowAlloyTools; self.autoAllowThemeTools = autoAllowThemeTools
        self.promptWithoutTools = promptWithoutTools; self.toolsUnavailableNotice = toolsUnavailableNotice
    }

    /// Takes the serialisable part of `c`. Of its `env` only the variables the agent definition declares as plain survive: a
    /// secret read from the Keychain is not in the definition's plain list, so it can never be carried by accident.
    public init(_ c: ACPLaunchConfiguration) {
        let plain = Set(c.agent.env.filter { !EnvVar.looksSecret($0.name) }.map(\.name)).subtracting(c.agent.secretNames)
        self.init(agentID: c.agent.id, executable: c.executable.path, arguments: c.arguments,
                  projectDirectory: c.projectDirectory.path, sessionID: c.sessionID, acpSessionID: c.acpSessionID,
                  resume: c.resume, env: c.env.filter { plain.contains($0.key) }, systemPrompt: c.systemPrompt,
                  autoAllowAlloyTools: c.autoAllowAlloyTools, autoAllowThemeTools: c.autoAllowThemeTools,
                  promptWithoutTools: c.promptWithoutTools, toolsUnavailableNotice: c.toolsUnavailableNotice)
    }

    private enum CodingKeys: String, CodingKey {
        case agentID, executable, arguments, projectDirectory, sessionID, acpSessionID, resume, env, systemPrompt
        case autoAllowAlloyTools, autoAllowThemeTools, promptWithoutTools, toolsUnavailableNotice
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(agentID: try c.decode(String.self, forKey: .agentID), executable: try c.decode(String.self, forKey: .executable),
                  arguments: try c.decodeIfPresent([String].self, forKey: .arguments) ?? [],
                  projectDirectory: try c.decode(String.self, forKey: .projectDirectory),
                  sessionID: try c.decode(UUID.self, forKey: .sessionID),
                  acpSessionID: try c.decodeIfPresent(String.self, forKey: .acpSessionID),
                  resume: try c.decodeIfPresent(ACPResumeMode.self, forKey: .resume) ?? .new,
                  env: try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:],
                  systemPrompt: try c.decodeIfPresent(String.self, forKey: .systemPrompt),
                  autoAllowAlloyTools: try c.decodeIfPresent(Bool.self, forKey: .autoAllowAlloyTools) ?? false,
                  autoAllowThemeTools: try c.decodeIfPresent(Bool.self, forKey: .autoAllowThemeTools) ?? false,
                  promptWithoutTools: try c.decodeIfPresent(String.self, forKey: .promptWithoutTools),
                  toolsUnavailableNotice: try c.decodeIfPresent(String.self, forKey: .toolsUnavailableNotice))
    }

    /// The configuration the host runs: the agent is named by its id, everything else comes from this request. The host adds
    /// its own history, file service, leading context and MCP server.
    public func configuration() -> ACPLaunchConfiguration {
        let definition = AgentDefinition(id: agentID, name: agentID, command: executable, args: arguments)
        var c = ACPLaunchConfiguration(agent: definition, executable: URL.hostPath(executable), arguments: arguments,
                                       projectDirectory: URL.hostPath(projectDirectory, isDirectory: true),
                                       sessionID: sessionID, acpSessionID: acpSessionID, resume: resume, env: env,
                                       systemPrompt: systemPrompt, autoAllowAlloyTools: autoAllowAlloyTools)
        c.autoAllowThemeTools = autoAllowThemeTools
        c.promptWithoutTools = promptWithoutTools
        c.toolsUnavailableNotice = toolsUnavailableNotice
        return c
    }
}
