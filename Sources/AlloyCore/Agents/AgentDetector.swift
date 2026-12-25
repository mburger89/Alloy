import Foundation

public enum AgentStatus: Sendable, Equatable {
    case installed(URL)
    case missing(installHint: String?)
}

/// Finds agent commands on the login PATH: one login-shell call resolves every command name.
public struct AgentDetector: Sendable {
    public var resolve: @Sendable ([String]) -> [String: String]
    public var isExecutable: @Sendable (String) -> Bool
    public var home: String
    /// Runs `<command> --help` and returns its output (nil when it cannot run); used for the Gemini flag probe.
    public var helpRunner: @Sendable (URL) -> String?

    public init(resolve: @escaping @Sendable ([String]) -> [String: String] = { CommandLocator.loginShellLookup(names: $0) },
                // host-local: local detection defaults on this Mac; detect(host:) and launchArgs(host:) ask host.processes for a remote project
                isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
                // host-local: local detection defaults on this Mac; detect(host:) and launchArgs(host:) ask host.processes for a remote project
                home: String = NSHomeDirectory(),
                helpRunner: @escaping @Sendable (URL) -> String? = AgentDetector.runHelp) {
        self.resolve = resolve; self.isExecutable = isExecutable; self.home = home; self.helpRunner = helpRunner
    }

    /// One status per definition, in order. A command given as a path is checked directly.
    public func detect(_ defs: [AgentDefinition]) -> [AgentStatus] {
        let names = defs.map(\.command).filter { !$0.contains("/") }
        let found = resolve(names)
        return defs.map { def in
            if def.command.contains("/") {
                // host-local: local twin of the host-aware detect; probes this Mac
                return isExecutable(def.command) ? .installed(URL(fileURLWithPath: def.command))
                                                 : .missing(installHint: def.installHint)
            }
            if let url = CommandLocator.locate(name: def.command, loginShellLookup: { found[def.command] },
                                               isExecutable: isExecutable, home: home) {
                return .installed(url)
            }
            return .missing(installHint: def.installHint)
        }
    }

    /// As `detect`, for the project's host. This Mac runs `detect` unchanged; any other host is asked: a command given
    /// as a path is checked with `fs.isExecutable`, a name goes through `processes.locate` (the host's login PATH, then
    /// the usual install folders under its home).
    public func detect(_ defs: [AgentDefinition], host: any ProjectHost) async -> [AgentStatus] {
        if host.id == .local { return detect(defs) }
        let home = host.processes.home
        let folders = [".local/bin"].map { home.appendingHostPath($0, isDirectory: true) }
            + ["/opt/homebrew/bin", "/usr/local/bin"].map { URL.hostPath($0, isDirectory: true) }
        var out: [AgentStatus] = []
        for def in defs {
            if def.command.contains("/") {
                let url = URL.hostPath(def.command)
                out.append(await host.fs.isExecutable(url) ? .installed(url) : .missing(installHint: def.installHint))
            } else if let url = await host.processes.locate(def.command, override: nil, extraDirectories: folders) {
                out.append(.installed(url))
            } else {
                out.append(.missing(installHint: def.installHint))
            }
        }
        return out
    }

    /// As `launchArgs`, with the Gemini `--help` probe run on the project's host when that is not this Mac.
    public func launchArgs(for def: AgentDefinition, executable: URL, host: any ProjectHost) async -> [String] {
        if host.id == .local { return launchArgs(for: def, executable: executable) }
        guard def.id == "gemini", def.isPreset else { return def.args }
        let run = await host.processes.run(executable, ["--help"], cwd: host.processes.home, stdin: nil, environment: nil,
                                           terminateAfter: 5, killAfter: 6)
        guard run.status == 0, !run.timedOut else { return def.args }
        return Self.geminiArgs(helpOutput: String(decoding: run.stdout, as: UTF8.self))
    }

    /// `--acp` when Gemini's help lists it, else the older `--experimental-acp`.
    public static func geminiArgs(helpOutput: String) -> [String] {
        let tokens = helpOutput.split { !($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        return tokens.contains("--acp") ? ["--acp"] : AgentPresets.geminiFallbackArgs
    }

    /// The args to launch `def` with: Gemini's flag is probed with `--help`, every other agent keeps its args.
    public func launchArgs(for def: AgentDefinition, executable: URL) -> [String] {
        guard def.id == "gemini", def.isPreset else { return def.args }
        guard let help = helpRunner(executable) else { return def.args }
        return Self.geminiArgs(helpOutput: help)
    }

    @Sendable public static func runHelp(_ url: URL) -> String? {
        // host-local: local detection defaults on this Mac; detect(host:) and launchArgs(host:) ask host.processes for a remote project
        let p = ManagedProcess()
        p.executableURL = url
        p.arguments = ["--help"]
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return nil }
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box(), reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async { box.data = pipe.fileHandleForReading.readDataToEndOfFile(); reader.leave() }
        if done.wait(timeout: .now() + 5) == .timedOut {
            p.terminate(); _ = done.wait(timeout: .now() + 1)
            return nil
        }
        reader.wait()
        return String(decoding: box.data, as: UTF8.self)
    }
}
