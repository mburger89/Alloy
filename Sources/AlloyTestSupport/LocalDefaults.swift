import AlloyCore
import Foundation

/// Tests build a workspace for a project on this Mac's own disk unless they pass a host. Production always passes one
/// (`main.swift` passes `LocalHost()`), so the real initialiser has no default.
public extension Workspace {
    convenience init(projectRoot: URL, appSupport: URL, settings: AlloySettings,
                     locate: (@Sendable (String?) async throws -> URL)? = nil,
                     makeTransport: @escaping TransportFactory = { ClaudeProcess(configuration: $0) },
                     makeACPTransport: ACPTransportFactory? = nil,
                     agentDefinitions: @escaping @Sendable () -> [AgentDefinition] = { AgentPresets.all },
                     agentSecrets: any AgentSecretStore = systemSecretStore(),
                     agentDetector: AgentDetector = AgentDetector(),
                     loginPATH: @escaping @Sendable () -> String? = { nil },
                     now: @escaping () -> Date = Date.init,
                     writeFile: (@Sendable (Data, URL, FileStamp?) async throws -> Bool)? = nil,
                     home: URL? = nil,
                     autosaveClock: any AutosaveClock = SystemAutosaveClock(),
                     changes: ((URL) -> any FileChangeSource)? = nil,
                     poolBusyTimeoutMS: Int = 1000) {
        self.init(projectRoot: projectRoot, appSupport: appSupport, settings: settings, host: LocalHost(), locate: locate,
                  makeTransport: makeTransport, makeACPTransport: makeACPTransport, agentDefinitions: agentDefinitions,
                  agentSecrets: agentSecrets, agentDetector: agentDetector, loginPATH: loginPATH, now: now, writeFile: writeFile,
                  home: home, autosaveClock: autosaveClock, changes: changes, poolBusyTimeoutMS: poolBusyTimeoutMS)
    }
}

public extension FileIndex {
    init(root: URL) { self.init(root: root, host: LocalHost()) }
}

public extension SearchEngine {
    init(root: URL, limits: SearchLimits = SearchLimits()) { self.init(root: root, fs: LocalFileSystem(), limits: limits) }
}
