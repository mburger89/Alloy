import AlloyCore
import Foundation

/// What `Alloy plugin check` found in a plugin folder.
public struct PluginCheckReport: Codable, Equatable, Sendable {
    public var ok: Bool
    public var id: String?
    public var version: String?
    public var errors: [String]
    public var warnings: [String]

    public init(ok: Bool, id: String? = nil, version: String? = nil, errors: [String] = [], warnings: [String] = []) {
        self.ok = ok
        self.id = id
        self.version = version
        self.errors = errors
        self.warnings = warnings
    }
}

/// `Alloy plugin check <folder>`: validates a plugin folder with the real manifest loader, then adds warnings for things
/// the loader accepts but that will not work or are not needed. It runs before the app starts and never opens a window.
public enum PluginCheck {
    public static let usage = "Usage: Alloy plugin check [--json] <plugin-folder>"

    public static func run(folder: URL, pathDirs: [String]) -> PluginCheckReport {
        // The same test Install runs first, so "ok" never describes a folder Install refuses.
        if let escaped = PluginInstaller.firstEscapingLink(in: folder) {
            return PluginCheckReport(ok: false, errors: [PluginManifestError.symlinkEscape(escaped).description])
        }
        let rawID = PluginInstaller.rawID(in: folder)
        switch PluginManifestLoader.load(folder: folder, pathDirs: pathDirs, folderName: rawID) {
        case .failure(let error):
            return PluginCheckReport(ok: false, errors: [error.description])
        case .success(let manifest):
            return PluginCheckReport(ok: true, id: manifest.id, version: manifest.version,
                                     warnings: warnings(for: manifest, in: folder, pathDirs: pathDirs))
        }
    }

    public static func render(_ r: PluginCheckReport, json: Bool) -> String {
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            guard let data = try? encoder.encode(r), let text = String(data: data, encoding: .utf8) else { return "{}" }
            return text
        }
        var lines = r.errors.map { "error: \($0)" }
        if !r.errors.isEmpty { lines.append("Fix it and run plugin check again.") }
        lines += r.warnings.map { "warning: \($0)" }
        lines.append(r.ok ? "ok: \(r.id ?? "") \(r.version ?? "")" : "failed")
        return lines.joined(separator: "\n")
    }

    /// Returns nil unless `arguments` start with `plugin check`; otherwise prints through `output` and returns the exit
    /// code (0 ok, 1 failed, 2 usage).
    public static func main(arguments: [String], pathDirs: () -> [String], output: (String) -> Void) -> Int32? {
        guard arguments.count >= 2, arguments[0] == "plugin", arguments[1] == "check" else { return nil }
        let rest = arguments.dropFirst(2)
        let json = rest.contains("--json")
        let operands = rest.filter { $0 != "--json" }
        guard operands.count == 1, !operands[0].hasPrefix("-") else {
            output(usage)
            return 2
        }
        let folder = URL(filePath: operands[0], directoryHint: .isDirectory)
        let report = run(folder: folder, pathDirs: pathDirs())
        output(render(report, json: json))
        return report.ok ? 0 : 1
    }

    // MARK: Warnings

    private static func warnings(for manifest: PluginManifest, in folder: URL, pathDirs: [String]) -> [String] {
        var out: [String] = []
        let found = Lookup(folder: folder, pathDirs: pathDirs)
        let contributes = manifest.contributes

        for agent in contributes.agents {
            if let problem = found.problem(command: agent.command, hint: agent.installHint) { out.append(problem) }
            out += secretEnvWarnings(agent.env.keys.sorted())
        }
        for (_, server) in contributes.languageServers.sorted(by: { $0.key < $1.key }) {
            if let command = server.command, let problem = found.pathProblem(command: command) { out.append(problem) }
        }
        for task in contributes.taskCommands {
            if let problem = found.pathProblem(command: task.command) { out.append(problem) }
        }
        for theme in contributes.themes {
            let url = folder.appending(path: theme.path)
            guard let data = try? Data(contentsOf: url) else {
                out.append("\(theme.path) does not exist")
                continue
            }
            // The parser the app runs, so a theme it would skip is reported here.
            do { _ = try ThemeFile.parse(data) } catch { out.append("\(theme.path): \(error.message)") }
        }
        let plainEnv = contributes.settings.compactMap { setting -> String? in
            if case .secret = setting.type { return nil }
            return setting.env
        }
        out += secretEnvWarnings(plainEnv)
        out += unusedPermissionWarnings(manifest)
        return out
    }

    private static func secretEnvWarnings(_ names: [String]) -> [String] {
        names.filter { EnvVar.looksSecret($0) }.map { "\($0) looks like a secret; use a secret setting" }
    }

    private static func unusedPermissionWarnings(_ manifest: PluginManifest) -> [String] {
        let c = manifest.contributes
        let spawns = !c.languageServers.isEmpty || !c.taskCommands.isEmpty || !c.agents.isEmpty
        return manifest.permissions.sorted().compactMap { permission in
            let used: Bool
            switch permission {
            case .processSpawn: used = manifest.main != nil || spawns
            case .mcpTools: used = !c.mcpTools.isEmpty
            default: used = manifest.main != nil
            }
            return used ? nil : "Permission \(permission.rawValue) is not used"
        }
    }

    /// Resolves a command the way a plugin's `main` is: a path in the plugin folder, a bare name that is a folder file,
    /// else a bare name on the login PATH.
    private struct Lookup {
        let folder: URL
        let pathDirs: [String]

        /// A language server or task command: one with a `/` is a path (relative to the project, not the plugin) and is not
        /// checked; a bare name must be on PATH.
        func pathProblem(command: String) -> String? {
            guard !command.contains("/") else { return nil }
            return onPathProblem(command, hint: nil)
        }

        func problem(command: String, hint: String?) -> String? {
            let fm = FileManager.default
            let inFolder = folder.appending(path: command).path
            if command.contains("/") || fm.fileExists(atPath: inFolder) {
                guard fm.fileExists(atPath: inFolder) else { return "\(command) does not exist" }
                let resolved = URL(filePath: inFolder).resolvingSymlinksInPath().path
                return fm.isExecutableFile(atPath: resolved) ? nil : "\(command) is not executable"
            }
            return onPathProblem(command, hint: hint)
        }

        private func onPathProblem(_ command: String, hint: String?) -> String? {
            let fm = FileManager.default
            if pathDirs.contains(where: { fm.isExecutableFile(atPath: URL(filePath: $0).appending(path: command).path) }) { return nil }
            let base = "\"\(command)\" was not found on PATH"
            return hint.map { "\(base) Install it with: \($0)" } ?? base
        }
    }
}
