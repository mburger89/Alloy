import Foundation

public struct LaunchConfiguration: Sendable, Equatable {
    public var executable: URL
    public var projectDirectory: URL
    public var sessionID: UUID
    public var resume: Bool
    /// With `resume`, the CLI conversation to resume (it differs from `sessionID` after `/clear`).
    public var resumeID: String?
    /// Path of the hook settings file passed to `--settings` (the token lives in the file, not the arguments).
    public var settingsArgument: String?
    /// Path of the MCP config file passed to `--mcp-config`.
    public var mcpConfigArgument: String?
    /// The login shell's PATH, merged in front of the child's own PATH (a GUI launch has a minimal one).
    public var loginPATH: String?
    /// Guidance appended to the CLI's system prompt (`--append-system-prompt`, with the snapshot turned off).
    public var appendSystemPrompt: String?
    /// Tools approved without asking (`--allowedTools`, comma-joined).
    public var allowedTools: [String]
    /// With `resume`, branch into a new conversation instead of continuing the source one.
    public var forkSession: Bool
    /// With `resume` and `forkSession`, the message uuid to fork at (`--resume-session-at`, an undocumented flag the
    /// CLI accepts; see protocol-notes-plan5.md). Without it a fork starts from the source's latest message.
    public var resumeSessionAt: String?
    /// The CLI effort level (`--effort`); nil passes no flag.
    public var effort: String?
    /// What the host must offer the CLI when this session runs on a remote host (nil when it runs on this Mac).
    public var alloyTools: AlloyToolsRequest?

    public init(executable: URL, projectDirectory: URL, sessionID: UUID, resume: Bool, resumeID: String? = nil,
                settingsArgument: String? = nil, mcpConfigArgument: String? = nil, loginPATH: String? = nil,
                appendSystemPrompt: String? = nil, allowedTools: [String] = [], forkSession: Bool = false) {
        self.appendSystemPrompt = appendSystemPrompt
        self.allowedTools = allowedTools
        self.forkSession = forkSession
        self.loginPATH = loginPATH
        self.executable = executable
        self.projectDirectory = projectDirectory
        self.sessionID = sessionID
        self.resume = resume
        self.resumeID = resumeID
        self.settingsArgument = settingsArgument
        self.mcpConfigArgument = mcpConfigArgument
    }

    public func arguments() -> [String] {
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio",
                    "--thinking-display", "summarized",
                    resume ? "--resume" : "--session-id",
                    resume ? (resumeID ?? sessionID.uuidString.lowercased()) : sessionID.uuidString.lowercased()]
        if resume && forkSession {
            args.append("--fork-session")
            if let resumeSessionAt { args += ["--resume-session-at", resumeSessionAt] }
        }
        if let settingsArgument { args += ["--settings", settingsArgument] }
        if let mcpConfigArgument { args += ["--mcp-config", mcpConfigArgument] }
        if let appendSystemPrompt { args += ["--append-system-prompt", appendSystemPrompt, "--system-prompt-snapshot", "off"] }
        if let effort { args += ["--effort", effort] }
        if !allowedTools.isEmpty { args += ["--allowedTools", allowedTools.joined(separator: ",")] }
        return args
    }
}

/// Wire form for the host daemon: URLs travel as plain paths (they are paths on the host that runs the agent). Explicit
/// keys keep the format stable; add new optional fields with `decodeIfPresent`.
extension LaunchConfiguration: Codable {
    private enum CodingKeys: String, CodingKey {
        case executable, projectDirectory, sessionID, resume, resumeID, settingsArgument, mcpConfigArgument, loginPATH
        case appendSystemPrompt, allowedTools, forkSession, resumeSessionAt, effort, alloyTools
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(executable: URL.hostPath(try c.decode(String.self, forKey: .executable)),
                  projectDirectory: URL.hostPath(try c.decode(String.self, forKey: .projectDirectory)),
                  sessionID: try c.decode(UUID.self, forKey: .sessionID), resume: try c.decode(Bool.self, forKey: .resume),
                  resumeID: try c.decodeIfPresent(String.self, forKey: .resumeID),
                  settingsArgument: try c.decodeIfPresent(String.self, forKey: .settingsArgument),
                  mcpConfigArgument: try c.decodeIfPresent(String.self, forKey: .mcpConfigArgument),
                  loginPATH: try c.decodeIfPresent(String.self, forKey: .loginPATH),
                  appendSystemPrompt: try c.decodeIfPresent(String.self, forKey: .appendSystemPrompt),
                  allowedTools: try c.decodeIfPresent([String].self, forKey: .allowedTools) ?? [],
                  forkSession: try c.decodeIfPresent(Bool.self, forKey: .forkSession) ?? false)
        resumeSessionAt = try c.decodeIfPresent(String.self, forKey: .resumeSessionAt)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        alloyTools = try c.decodeIfPresent(AlloyToolsRequest.self, forKey: .alloyTools)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(executable.path, forKey: .executable)
        try c.encode(projectDirectory.path, forKey: .projectDirectory)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(resume, forKey: .resume)
        try c.encodeIfPresent(resumeID, forKey: .resumeID)
        try c.encodeIfPresent(settingsArgument, forKey: .settingsArgument)
        try c.encodeIfPresent(mcpConfigArgument, forKey: .mcpConfigArgument)
        try c.encodeIfPresent(loginPATH, forKey: .loginPATH)
        try c.encodeIfPresent(appendSystemPrompt, forKey: .appendSystemPrompt)
        try c.encode(allowedTools, forKey: .allowedTools)
        try c.encode(forkSession, forKey: .forkSession)
        try c.encodeIfPresent(resumeSessionAt, forKey: .resumeSessionAt)
        try c.encodeIfPresent(effort, forKey: .effort)
        try c.encodeIfPresent(alloyTools, forKey: .alloyTools)
    }
}
