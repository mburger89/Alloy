import AlloyCore
import AlloyRPC
import Foundation

/// A validated ssh host alias (a name from `~/.ssh/config`, or `user@host`). Only `[A-Za-z0-9._@:\[\]-]`, nonempty, never
/// starting with "-" (it would be an ssh option). ssh gets it after `--` as well.
public struct SSHTarget: Sendable, Hashable, Codable {
    public let alias: String

    public init(_ alias: String) throws {
        guard Self.isValid(alias) else { throw SSHError.badAlias }
        self.alias = alias
    }

    private static func isValid(_ alias: String) -> Bool {
        guard !alias.isEmpty, !alias.hasPrefix("-") else { return false }
        return alias.utf8.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true  // 0-9 A-Z a-z
            case UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "@"), UInt8(ascii: ":"),
                 UInt8(ascii: "["), UInt8(ascii: "]"), UInt8(ascii: "-"): true
            default: false
            }
        }
    }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        try self.init(value)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(alias)
    }
}

public enum SSHError: Error, Equatable, Sendable {
    case badAlias
    case authFailed(String)
    /// The host's key changed, or is unknown. The string is the fingerprint line ssh printed ("changed" case); empty when ssh
    /// printed none (an unknown key under BatchMode only says "Host key verification failed.").
    case hostKey(String)
    case unreachable(String)
    case notInstalled
    case unsupported(String)
    case versionMismatch(String)
    case bridgeRefused(String)
    /// This copy of Alloy has no server program for the server's platform (the string names it: "Linux x86_64"). Retrying cannot fix it.
    case noServerProgram(String)
    case exited(Int32, String)
    /// A command or the handshake got no answer in time; the string is the end of ssh's stderr.
    case timedOut(String)

    /// Maps how an ssh child ended to a reason. ssh exits 255 and says why on stderr; 127 is "command not found" from the
    /// remote shell.
    static func classify(status: Int32, stderr: String) -> SSHError {
        let detail = Self.tail(stderr)
        let lower = stderr.lowercased()
        if status == 255 {
            if lower.contains("host key verification failed") || lower.contains("remote host identification has changed") {
                let fingerprint = stderr.split(whereSeparator: \.isNewline).first { $0.contains("SHA256:") }
                return .hostKey(fingerprint.map { $0.trimmingCharacters(in: .whitespaces) } ?? "")
            }
            if lower.contains("permission denied") || lower.contains("too many authentication failures") { return .authFailed(detail) }
            if lower.contains("could not resolve") || lower.contains("connection refused") || lower.contains("timed out")
                || lower.contains("no route to host") || lower.contains("network is unreachable")
                || (lower.contains("timeout, server") && lower.contains("not responding"))
                || lower.contains("connection reset by peer") || lower.contains("connection closed by")
                || lower.contains("closed by remote host") || lower.contains("send disconnect: broken pipe") {
                return .unreachable(detail)
            }
        }
        if status == 127 { return .notInstalled }
        return .exited(status, detail)
    }

    /// The case name and nothing else (no associated text: ssh's stderr names hosts and paths), safe for the public log.
    public var logName: String {
        switch self {
        case .badAlias: "badAlias"
        case .authFailed: "authFailed"
        case .hostKey: "hostKey"
        case .unreachable: "unreachable"
        case .notInstalled: "notInstalled"
        case .unsupported: "unsupported"
        case .versionMismatch: "versionMismatch"
        case .bridgeRefused: "bridgeRefused"
        case .noServerProgram: "noServerProgram"
        case .exited(let status, _): "exited(\(status))"
        case .timedOut: "timedOut"
        }
    }

    static func tail(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count <= 2048 ? trimmed : String(trimmed.suffix(2048))
    }
}

/// One live connection to a host: `ssh <alias> ~/.alloy/host/<version>/alloy-host bridge`, whose stdio is a `Mux` carrying
/// JSON-RPC on channel 1 (`rpc`) and a `BlobStore` on channel 2 (`blobs`).
///
/// Shell safety: the remote command is built only from the fixed word `bridge` and a path that must match
/// `~/.alloy/host/<16 hex>/alloy-host` exactly (`HostInstaller.remoteBinary(version:)`). Aliases go after `--`. User paths
/// (project roots, file names) only ever travel inside RPC JSON.
public final class SSHLink: Sendable {
    public static let handshakeTimeout: Duration = .seconds(30)
    public static let closeGrace: Duration = .seconds(2)

    public let rpc: JSONRPCConnection
    public let blobs: BlobStore
    /// Channel 2, where `blobs` sends and receives. Callers outside this module send with `sendBlob`.
    let blobChannel: MuxChannel
    /// Filled by `open` (always, before it returns). Internal tests that stop before `host.hello` see an empty value.
    public var hello: HostRPC.HelloResult { state.hello }
    /// One element when the link ends: nil for a clean end (including `close()`), else the reason. A late subscriber still
    /// receives it.
    public var closed: AsyncStream<SSHError?> { state.closedStream() }

    let appVersion: String
    /// The link's mux, for claiming the dynamic channels the daemon opens (`RemoteStream`). Inside the package only.
    package let mux: Mux
    private let proc: SSHProcess
    private let state: LinkState

    /// Mutable state shared with the ssh exit watcher.
    final class LinkState: @unchecked Sendable {
        private let lock = NSLock()
        private var helloResult = HostRPC.HelloResult(home: "", storeRoot: "", os: "", arch: "", version: "", agentsAvailable: false)
        private var closing = false
        private var forced: SSHError?
        private var result: SSHError??
        private var subscribers: [UUID: AsyncStream<SSHError?>.Continuation] = [:]

        var hello: HostRPC.HelloResult { lock.withLock { helloResult } }
        func setHello(_ value: HostRPC.HelloResult) { lock.withLock { helloResult = value } }
        func markClosing() { lock.withLock { closing = true } }
        /// `close()` was called, or the ssh child has ended.
        var ended: Bool { lock.withLock { closing || result != nil } }
        /// A reason of our own (a protocol violation) that wins over what the exit status says.
        func force(_ error: SSHError) { lock.withLock { if forced == nil { forced = error } } }

        func finish(status: Int32, stderr: String) {
            let (error, subs) = lock.withLock { () -> (SSHError?, [AsyncStream<SSHError?>.Continuation]) in
                let error: SSHError?
                if let forced { error = forced } else if closing || status == 0 { error = nil } else {
                    error = SSHError.classify(status: status, stderr: stderr)
                }
                result = .some(error)
                let subs = Array(subscribers.values)
                subscribers = [:]
                return (error, subs)
            }
            // Once per link: how it ended (a clean end, or the classified reason; ssh's own text stays out of the log).
            if let error { AlloyLog.logger(.ssh).error("ssh link ended: \(error.logName, privacy: .public)") } else {
                AlloyLog.logger(.ssh).notice("ssh link ended: clean")
            }
            for c in subs { c.yield(error); c.finish() }
        }

        func closedStream() -> AsyncStream<SSHError?> {
            let (stream, cont) = AsyncStream<SSHError?>.makeStream()
            let done = lock.withLock { () -> SSHError?? in
                if let result { return result }
                subscribers[UUID()] = cont
                return nil
            }
            if let done { cont.yield(done); cont.finish() }
            return stream
        }
    }

    private init(rpc: JSONRPCConnection, blobs: BlobStore, blobChannel: MuxChannel, mux: Mux, proc: SSHProcess, state: LinkState,
                 appVersion: String) {
        self.rpc = rpc
        self.blobs = blobs
        self.blobChannel = blobChannel
        self.mux = mux
        self.proc = proc
        self.state = state
        self.appVersion = appVersion
    }

    /// True once `close()` has been called or the link has ended on its own. An ended link is never usable again.
    public var isEnded: Bool { state.ended }

    /// Sends `data` as a blob on this link's blob channel and returns the reference to put in a call (`BlobStore.send`).
    public func sendBlob(_ data: Data) async throws -> HostRPC.BlobRef {
        try await blobs.send(data, over: blobChannel)
    }

    // MARK: - Opening

    /// argv: `[ssh, -T, -o BatchMode=yes, …, --, alias, remoteCommand]`; ssh = `$ALLOY_SSH`, else `/usr/bin/ssh`.
    /// The options also keep the user's ssh_config from changing what the link is: no RemoteCommand, no forwardings (nothing
    /// is ever opened on the server), no ControlMaster of ours (we may still ride an existing one), no agent or X11 forwarding.
    static func argv(_ target: SSHTarget, remoteCommand: String, environment: [String: String?] = [:]) -> [String] {
        let env = SSHProcess.environment(applying: environment)
        let ssh = env["ALLOY_SSH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin/ssh"
        return [ssh, "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                "-o", "ConnectTimeout=10", "-o", "RemoteCommand=none", "-o", "ClearAllForwardings=yes",
                "-o", "ControlMaster=no", "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "PermitLocalCommand=no",
                "--", target.alias, remoteCommand]
    }

    /// Connects, handshakes, asks the host who it is (`host.hello`) and, when this app's `alloy-host` release is newer than
    /// the running daemon's (`HostBuild.release` against `hello.release`; content hashes have no order), asks it to upgrade:
    /// "now" reconnects once, "deferred" keeps the older daemon. `remoteBinary` is what `HostInstaller.ensureInstalled` returned.
    public static func open(_ target: SSHTarget, remoteBinary: String, clientID: UUID, clientName: String) async throws -> SSHLink {
        try await open(target, remoteBinary: remoteBinary, clientID: clientID, clientName: clientName, environment: [:])
    }

    static func open(_ target: SSHTarget, remoteBinary: String, clientID: UUID, clientName: String,
                     environment: [String: String?]) async throws -> SSHLink {
        var link = try await openAndHello(target, remoteBinary: remoteBinary, clientID: clientID, clientName: clientName, environment: environment)
        guard link.hello.version != link.appVersion, HostBuild.isNewer(HostBuild.release, than: link.hello.release) else { return link }
        guard let upgrade = await link.requestUpgrade() else { return link }
        AlloyLog.logger(.ssh).notice("host upgrade requested: \(upgrade, privacy: .public)")
        if upgrade == "now" {
            // The daemon exits (code 75) right after answering; wait for the link to end so the next bridge starts the new one.
            await link.waitEnded(timeout: .seconds(5))
            await link.close()
            link = try await openAndHello(target, remoteBinary: remoteBinary, clientID: clientID, clientName: clientName, environment: environment)
        }
        return link
    }

    private static func openAndHello(_ target: SSHTarget, remoteBinary: String, clientID: UUID, clientName: String,
                                     environment: [String: String?]) async throws -> SSHLink {
        let log = AlloyLog.logger(.ssh)
        log.debug("ssh link attempt")
        do {
            let link = try await connect(target, remoteBinary: remoteBinary, environment: environment)
            do { try await link.performHello(clientID: clientID, clientName: clientName) } catch {
                await link.close()
                throw error
            }
            RemoteLogDedupe.clear("link:\(target.alias)")
            log.notice("ssh link up: host version \(link.hello.version, privacy: .public), protocol ok, agents \(link.hello.agentsAvailable, privacy: .public)")
            return link
        } catch {
            if !(error is CancellationError) {
                let kind = (error as? SSHError)?.logName ?? "other"
                // A retry loop that keeps failing the same way logs once (error), then at debug until the result changes.
                if RemoteLogDedupe.changed("link:\(target.alias)", to: kind) {
                    log.error("ssh link failed: \(kind, privacy: .public)")
                } else {
                    log.debug("ssh link failed again: \(kind, privacy: .public)")
                }
            }
            throw error
        }
    }

    /// Set once by a timer and read after: whether the handshake watchdog fired.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    /// The connection up to and including the handshake and the mux, without `host.hello` (so `hello` stays empty).
    static func connect(_ target: SSHTarget, remoteBinary: String, environment: [String: String?] = [:],
                        handshakeTimeout: Duration = SSHLink.handshakeTimeout) async throws -> SSHLink {
        guard let version = HostInstaller.version(ofRemoteBinary: remoteBinary) else {
            throw SSHError.bridgeRefused("not a managed alloy-host path: \(remoteBinary)")
        }
        let proc = try SSHProcess(argv: argv(target, remoteCommand: "\(remoteBinary) bridge", environment: environment), environment: environment)
        let mine = Handshake(appVersion: version, role: .client)

        // A failed write means ssh already ended; the read below then sees EOF and the exit status explains why.
        try? await proc.send(mine.line())
        let timedOut = Flag()
        let line: Data? = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
                DispatchQueue.global().async {
                    // A host that connects but never answers must not hang the open: end our own ssh child after the limit.
                    let watchdog = DispatchWorkItem { timedOut.set(); proc.terminate() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(handshakeTimeout.nanoseconds), execute: watchdog)
                    let line = proc.reader.readLine()
                    watchdog.cancel()
                    c.resume(returning: line)
                }
            }
        } onCancel: { proc.terminate() }

        func fail(_ error: SSHError) async -> SSHError {
            await proc.closeInput()
            await proc.stop(grace: .seconds(1))
            return error
        }
        guard let line else {
            await proc.closeInput()
            let status = await withTimeout(.seconds(5)) { await proc.waitExit() }
            await proc.stop(grace: .seconds(1))
            if timedOut.isSet { throw SSHError.timedOut(SSHError.tail(proc.stderrTail)) }
            guard let status else { throw SSHError.bridgeRefused("the host closed the connection during the handshake") }
            if status == 0 { throw SSHError.bridgeRefused("the host closed the connection during the handshake") }
            throw SSHError.classify(status: status, stderr: proc.stderrTail)
        }
        guard let reply = HandshakeReply.decode(line) else { throw await fail(.bridgeRefused("unreadable handshake reply")) }
        if let message = reply.error {
            throw await fail(message.contains("protocol major") ? .versionMismatch(message) : .bridgeRefused(message))
        }
        guard let daemon = reply.handshake, daemon.role == .daemon, daemon.window.isValid else {
            throw await fail(.bridgeRefused("invalid handshake reply"))
        }
        guard daemon.protocolMajor == Handshake.protocolMajor else {
            throw await fail(.versionMismatch("host speaks protocol \(daemon.protocolMajor), this app speaks \(Handshake.protocolMajor)"))
        }

        // What ssh says from here on explains how the session ended; what it said before (banners, warnings) does not.
        let stderrMark = proc.stderrMark
        let state = LinkState()
        let mux = Mux(send: { try await proc.send($0) }, incoming: proc.reader.stream(), role: .client,
                      localWindow: mine.window, peerWindow: daemon.window,
                      onClose: { reason in
                          // A mux that ended for any reason but EOF leaves ssh running: end it so `closed` reports it.
                          if reason != .clean {
                              AlloyLog.logger(.ssh).error("ssh link mux closed: \(String(describing: reason), privacy: .public)")
                              state.force(.bridgeRefused("connection error (\(reason))"))
                              proc.terminate()
                          }
                      })
        let blobs = BlobStore(onViolation: {
            state.force(.bridgeRefused("blob protocol violation"))
            Task { await mux.close(); proc.terminate() }
        })
        let rpc = JSONRPCConnection(channel: await mux.open(Handshake.controlChannel))
        await rpc.start()
        let blobChannel = await mux.open(Handshake.blobChannel)
        await blobs.receive(from: blobChannel)

        Task {
            let status = await proc.waitExit()
            state.finish(status: status, stderr: proc.stderrTail(since: stderrMark))
            await rpc.close()
            await mux.close()
            proc.finishIO()
        }
        return SSHLink(rpc: rpc, blobs: blobs, blobChannel: blobChannel, mux: mux, proc: proc, state: state, appVersion: version)
    }

    func performHello(clientID: UUID, clientName: String) async throws {
        do {
            let result: HostRPC.HelloResult = try await HostRPC.call(.hello, HostRPC.HelloParams(clientID: clientID, clientName: clientName), on: rpc)
            state.setHello(result)
        } catch let error as JSONRPCError where error == .connectionClosed {
            // The link ended under us: report why ssh ended rather than a bare "closed".
            throw await endReason() ?? SSHError.bridgeRefused("the host closed the connection")
        } catch let error as JSONRPCError {
            throw SSHError.bridgeRefused("host.hello failed: \(error.message)")
        } catch let error as HostRPCRemoteError {
            throw SSHError.bridgeRefused("host.hello failed: \(error.message)")
        } catch let error as DecodingError {
            throw SSHError.bridgeRefused("unexpected reply from host: \(error)")
        }
    }

    /// Asks the daemon to move to this app's version. Returns its state ("now", "deferred", "same"), or nil when there is none
    /// to act on: the call failed (an older daemon without the method, an error answer, a timeout, a closed link) or the reply
    /// was malformed (no `result`, or no `state` string in it). nil keeps the running daemon, on purpose: the link has already
    /// said hello to it and works with it, so a host that cannot answer the upgrade cleanly is used as it is rather than
    /// failing the connection.
    private func requestUpgrade() async -> String? {
        guard let upgrade: HostRPC.UpgradeResult = try? await HostRPC.call(.upgrade, HostRPC.UpgradeParams(version: appVersion), on: rpc)
        else { return nil }
        return upgrade.state
    }

    private func endReason() async -> SSHError? {
        for await error in closed { return error }
        return nil
    }

    private func waitEnded(timeout: Duration) async {
        _ = await withTimeout(timeout) { for await _ in self.closed { return true }; return true }
    }

    // MARK: - Closing

    /// Ends the link: closes the channels, lets the bridge see EOF and exit, and reaps the ssh child. A write stuck behind a
    /// host that stopped reading cannot hold this up: after `grace` the ssh child (this one only) gets SIGTERM, which makes the
    /// blocked write fail, then SIGKILL if it still lingers.
    public func close() async { await close(grace: Self.closeGrace) }

    func close(grace: Duration) async {
        state.markClosing()
        let proc = proc
        let killer = Task { try? await Task.sleep(for: grace); if !Task.isCancelled { proc.terminate() } }
        await rpc.close()
        await mux.close()
        await proc.closeInput(within: grace)
        await proc.stop(grace: grace)
        killer.cancel()
    }
}

/// Runs `body`, giving up (returning nil) after `limit`. The body keeps running in the background if it ignores cancellation.
private func withTimeout<T: Sendable>(_ limit: Duration, _ body: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await body() }
        group.addTask { try? await Task.sleep(for: limit); return nil }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

/// Remembers the last failure kind logged per key, so a retry loop that fails the same way again and again logs it once (at
/// `error`) and the repeats at `debug`. The key holds the host alias, but only ever lives in memory; it is never logged.
enum RemoteLogDedupe {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: [String: String] = [:]

    /// True when `kind` differs from the last one recorded under `key` (and records it).
    static func changed(_ key: String, to kind: String) -> Bool {
        lock.withLock {
            defer { last[key] = kind }
            return last[key] != kind
        }
    }

    static func clear(_ key: String) { lock.withLock { _ = last.removeValue(forKey: key) } }
}
