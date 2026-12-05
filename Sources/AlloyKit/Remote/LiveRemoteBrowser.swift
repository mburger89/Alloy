import AlloyCore
import AlloyRemote
import Foundation

extension ConnectFailure {
    /// The window's terms for an SSH link error.
    public init(_ error: SSHError) {
        switch error {
        case .authFailed: self = .auth
        case .hostKey(let line): self = .hostKey(fingerprint: line)
        case .unreachable(let detail), .timedOut(let detail): self = .unreachable(detail)
        case .notInstalled: self = .notInstalled
        case .unsupported(let uname): self = .unsupported(uname)
        case .versionMismatch(let detail): self = .versionMismatch(detail)
        case .badAlias: self = .other("that isn't a host name ssh can use.")
        case .bridgeRefused, .exited: self = .other(String(describing: error))
        }
    }

    /// `ConnectFailure` for any error a connect or listing threw.
    static func from(_ error: any Error) -> ConnectFailure {
        if let failure = error as? ConnectFailure { return failure }
        if let ssh = error as? SSHError { return ConnectFailure(ssh) }
        return .other(error.localizedDescription)
    }
}

/// The Connect window's browser over the SSH link: `connect` installs `alloy-host` if needed and opens a short-lived link and
/// `RemoteHost` of its own (not a project window's), `list` lists folders through it, and `close` (the window closed, or the
/// next `connect`) ends it.
@MainActor
public final class LiveRemoteBrowser: RemoteBrowsing {
    /// Installs if needed and opens a link to the target (tests pass the fake ssh's).
    public typealias Opener = @Sendable (SSHTarget) async throws -> SSHLink

    private let open: Opener
    private var link: SSHLink?
    private var host: RemoteHost?
    /// Bumped by every `close` (and so every `connect`): a link that arrives for an older one is closed at once.
    private var generation = 0

    public init(open: @escaping Opener) { self.open = open }

    /// The production browser: the bundled helper, through the user's own ssh. Each value is read at the first connect,
    /// so a launch that never connects looks nothing up.
    public static func live(localBinary: @escaping @Sendable () -> URL?, clientID: @escaping @MainActor @Sendable () -> UUID,
                            clientName: @escaping @MainActor @Sendable () -> String) -> LiveRemoteBrowser {
        LiveRemoteBrowser { target in
            guard let binary = localBinary() else { throw ConnectFailure.other(RemoteWindow.missingHelper) }
            let id = await clientID(), name = await clientName()
            let remote = try await HostInstaller.ensureInstalled(target, localBinary: binary)
            return try await SSHLink.open(target, remoteBinary: remote, clientID: id, clientName: name)
        }
    }

    /// Whether a link is open (tests).
    var isConnected: Bool { link != nil }

    public func connect(alias: String) async throws -> String {
        await close()
        let mine = generation
        do {
            let target = try SSHTarget(alias)
            let opened = try await open(target)
            // A close (the window went) or another connect while this one ran wins: this link is not wanted.
            if mine != generation || Task.isCancelled { await opened.close(); throw CancellationError() }
            link = opened
            host = RemoteHost(target: target, link: opened)
            return opened.hello.userHome ?? opened.hello.home
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ConnectFailure.from(error)
        }
    }

    public func list(_ path: String) async throws -> [HostDirEntry] {
        guard let host else { throw ConnectFailure.other("not connected.") }
        return try await host.fs.list(URL.hostPath(path, isDirectory: true))
    }

    public func close() async {
        generation += 1
        let old = link
        link = nil
        host = nil
        await old?.close()
    }
}
