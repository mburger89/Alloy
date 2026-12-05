import AlloyCore
import Foundation

/// What a window on another host turns on and off. Terminals and agents follow what the host's daemon can do; language servers and
/// plugin processes stay off (they would run on this Mac, not on the host). Each says why where the user would reach for it.
enum RemoteGating {
    static let laterUpdate = "Available for remote projects in a later update"

    /// Why agents are off on a host whose daemon runs none: the daemon has no GUI login session there, and one login makes it.
    static func agentsLoginNotice(host: String) -> String { "Log in at \(host) once to enable agents." }

    /// The count line of the confirmations: `1 session` or `3 sessions`.
    static func sessions(_ n: Int) -> String { n == 1 ? "1 session" : "\(n) sessions" }
}

extension Workspace {
    /// Language servers and plugin processes are off in every remote window: they would run on this Mac.
    var remoteToolsOff: Bool { host.id != .local }

    /// Terminals are off: the project is on another host whose daemon has no ptys (an older daemon), or whose window's terminal spawner is
    /// not host-routed (its shells would run on this Mac: `TerminalPanelStore` says so in `remoteTerminalsUnrouted`).
    var remoteTerminalsOff: Bool { host.id != .local && (!remoteTerminalsAvailable || remoteTerminalsUnrouted) }

    /// The alias of the host this project is on; nil for a local project.
    var remoteHostAlias: String? {
        if case .remote(let alias) = host.id { alias } else { nil }
    }

    /// What the agent buttons and the sidebar say while agents are off in a remote window.
    /// "Log in at <host> once to enable agents." when the host has no login session; for an older daemon, the later-update line.
    var remoteAgentsOffNotice: String {
        remoteAgentsNeedLogin ? RemoteGating.agentsLoginNotice(host: remoteHostAlias ?? "the server") : RemoteGating.laterUpdate
    }

    /// Agent sessions are off: the project is on another host whose daemon does not run agents (no GUI session there, or an older
    /// daemon). `RemoteWindow` sets `remoteAgentsAvailable` from the daemon's features.
    var remoteAgentsOff: Bool { host.id != .local && !remoteAgentsAvailable }
}

/// A factory that would start a process on this Mac for a project on another host refused to (language servers and plugin
/// processes do not run on the host yet; agents and terminals do, in its daemon).
public enum RemoteFeatureRefused: Error, LocalizedError, Equatable, Sendable {
    case languageServers
    case pluginProcesses

    public var errorDescription: String? {
        switch self {
        case .languageServers: "Language servers aren't available for remote projects yet."
        case .pluginProcesses: "Plugin processes aren't available for remote projects yet."
        }
    }
}
