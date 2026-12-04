import AlloyCore
import AlloyPlugins
import Foundation

/// A plugin whose agents are on: its manifest and the definitions applied for it, by agent id.
struct PluginAgentEntry: Sendable {
    var manifest: PluginManifest
    var definitions: [String: AgentDefinition]
}

/// The plugins whose agents are on, by plugin id. The workspace reads secrets for an agent off the main actor, so the
/// snapshot sits behind a lock; `recompute()` refreshes it.
final class PluginAgentManifests: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: PluginAgentEntry] = [:]

    func set(_ next: [String: PluginAgentEntry]) {
        lock.lock()
        defer { lock.unlock() }
        entries = next
    }

    subscript(id: String) -> PluginAgentEntry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[id]
    }
}

/// Agents a plugin contributes: they become workspace agents while the plugin is effectively enabled.
extension PluginCoordinator {
    /// The agent as the user approves and sees it. `quoted` is the form hashed with the other commands (every word through
    /// `ShellQuote.word`); the plain form is what the enable prompt shows. When the agent receives variables, they follow
    /// `with`: the manifest's own `NAME=value` pairs, then the names of the settings handed over as variables.
    static func agentLine(_ a: PluginAgentSpec, _ m: PluginManifest, quoted: Bool) -> String {
        let word: (String) -> String = quoted ? { ShellQuote.word($0) } : { Self.displayWord($0) }
        var line = ([a.command] + a.args).map(word).joined(separator: " ")
        let given = a.env.keys.sorted().map { word("\($0)=\(a.env[$0] ?? "")") }
        let settings = Set(m.contributes.settings.compactMap(\.env)).sorted().map { word($0) + " (setting)" }
        if !given.isEmpty || !settings.isEmpty { line += " with " + (given + settings).joined(separator: ", ") }
        return line
    }

    /// A word as the enable prompt shows it: plain unless it is empty or has a character the shell would act on.
    static func displayWord(_ s: String) -> String {
        let plain = s.range(of: #"^[A-Za-z0-9_@%+=:,./-]+$"#, options: .regularExpression) != nil
        return plain ? s : ShellQuote.word(s)
    }

    /// The command to launch: a path inside the plugin folder becomes absolute; a bare name is the folder's file of that
    /// name when there is one, else left for the PATH lookup.
    static func resolvedAgentCommand(_ a: PluginAgentSpec, folder: URL) -> String {
        if a.command.contains("/") { return folder.appending(path: a.command).path }
        let inFolder = folder.appending(path: a.command).path
        return FileManager.default.fileExists(atPath: inFolder) ? inFolder : a.command
    }

    static func agentDefinitions(_ m: PluginManifest, folder: URL, values: [String: JSONValue]) -> [AgentDefinition] {
        var settingEnv: [String: String] = [:]
        for spec in m.contributes.settings {
            guard let name = spec.env, !isSecret(spec), let value = values[spec.key] ?? spec.defaultValue,
                  let text = envText(value) else { continue }
            settingEnv[name] = text
        }
        return m.contributes.agents.map { a in
            let env = a.env.merging(settingEnv) { _, setting in setting }
            return AgentDefinition(id: "\(m.id)/\(a.id)", name: a.name, command: resolvedAgentCommand(a, folder: folder), args: a.args,
                                   env: env.keys.sorted().map { EnvVar(name: $0, value: env[$0] ?? "") }, installHint: a.installHint,
                                   isPreset: false, pluginID: m.id, pluginName: m.name)
        }
    }

    /// A setting value as an environment variable: booleans as `true`/`false`, numbers as their JSON text, strings as they are.
    private static func envText(_ value: JSONValue) -> String? {
        switch value {
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .number: return (try? JSONEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) }
        case .null, .array, .object: return nil
        }
    }

    /// Row notes for agents whose command lives in the plugin folder but is missing or cannot run.
    static func agentCommandNotes(_ m: PluginManifest, folder: URL) -> [String] {
        m.contributes.agents.compactMap { a in
            guard a.command.contains("/") else { return nil }
            let path = folder.appending(path: a.command).path
            if !FileManager.default.fileExists(atPath: path) { return "\(a.command) does not exist" }
            return FileManager.default.isExecutableFile(atPath: path) ? nil : "\(a.command) is not executable"
        }
    }

    /// Hands the workspace the agents of the effective plugins, only when they changed.
    func applyAgents(_ defs: [AgentDefinition], manifests: [String: PluginManifest]) {
        var entries: [String: PluginAgentEntry] = [:]
        for (pid, manifest) in manifests {
            let own = defs.filter { $0.pluginID == pid }
            entries[pid] = PluginAgentEntry(manifest: manifest, definitions: Dictionary(own.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
        }
        agentManifests.set(entries)
        // The first application always counts, so the workspace learns the (possibly empty) list is final.
        guard defs != appliedAgents || !agentsApplied else { return }
        agentsApplied = true
        appliedAgents = defs
        workspace?.setPluginAgents(defs)
    }
}
