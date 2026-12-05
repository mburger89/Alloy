import AlloyCore
import CryptoKit
import Foundation

/// Finds the `alloy-host` that ships with the app.
public enum HostBinary {
    /// `Alloy.app/Contents/Helpers/alloy-host`, else (dev builds) `.build/debug|release/alloy-host` under the current directory.
    /// (`Bundle.url(forAuxiliaryExecutable:)` only looks in `Contents/MacOS`, where the helper is not.)
    public static func locate() -> URL? {
        locate(bundleURL: Bundle.main.bundleURL, currentDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
    }

    static func locate(bundleURL: URL, currentDirectory: URL) -> URL? {
        let fm = FileManager.default
        let candidates = [
            bundleURL.appendingPathComponent("Contents/Helpers/alloy-host"),
            bundleURL.appendingPathComponent("Contents/MacOS/alloy-host"),
            currentDirectory.appendingPathComponent(".build/debug/alloy-host"),
            currentDirectory.appendingPathComponent(".build/release/alloy-host"),
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }
}

/// Puts the bundled `alloy-host` on a server over ssh, once per version.
///
/// The server directory is `~/.alloy/host/<version>/`, where `<version>` is the first 16 hex characters of the SHA-256 of the
/// bundled binary (what `HostPaths.contentVersion(ofBinaryAt:)` computes; never `HostPaths.version`, which hashes the app's own
/// binary). Every remote command is fixed text plus that validated hex version and a locally generated hex temp suffix: no user
/// path ever reaches the remote shell.
public enum HostInstaller {
    /// What `ensureInstalled` returns and `SSHLink.open` takes: `~/.alloy/host/<version>/alloy-host`.
    static func remoteBinary(version: String) throws -> String {
        guard isValidVersion(version) else { throw SSHError.bridgeRefused("invalid host version") }
        return "~/.alloy/host/\(version)/alloy-host"
    }

    /// The version inside a path made by `remoteBinary(version:)`, or nil for any other string.
    static func version(ofRemoteBinary path: String) -> String? {
        let prefix = "~/.alloy/host/", suffix = "/alloy-host"
        guard path.hasPrefix(prefix), path.hasSuffix(suffix) else { return nil }
        let version = String(path.dropFirst(prefix.count).dropLast(suffix.count))
        return isValidVersion(version) ? version : nil
    }

    static func isValidVersion(_ version: String) -> Bool {
        version.utf8.count == 16 && version.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    /// Version and full SHA-256 of a local binary, hashed once (one pass) per path, off the calling actor.
    struct Identity: Sendable { var version: String; var sha256: String }
    private static let cache = NSLock()
    nonisolated(unsafe) private static var identities: [String: Identity] = [:]

    static func identity(of binary: URL) async throws -> Identity {
        let key = binary.standardizedFileURL.path
        if let known = cache.withLock({ identities[key] }) { return known }
        let identity = try await Task.detached { () throws -> Identity in
            let sha = try sha256Hex(of: binary)
            return Identity(version: String(sha.prefix(16)), sha256: sha)
        }.value
        cache.withLock { identities[key] = identity }
        return identity
    }

    private static func sha256Hex(of url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hasher = SHA256()
        while let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Installs in flight, by alias and version: a second caller joins the first instead of uploading again. Each caller waits
    /// on its own continuation, so a cancelled caller returns `CancellationError` at once; the shared install is cancelled when
    /// its last joiner leaves.
    private final class InFlight: @unchecked Sendable {
        private struct Entry {
            var token = UUID()
            var task: Task<Void, Never>?
            var waiters: [UUID: CheckedContinuation<String, any Error>] = [:]
        }
        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func join(_ key: String, _ work: @escaping @Sendable () async throws -> String) async throws -> String {
            let id = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, any Error>) in
                    lock.lock()
                    if Task.isCancelled { lock.unlock(); c.resume(throwing: CancellationError()); return }
                    if entries[key] == nil {
                        var entry = Entry()
                        let token = entry.token
                        entry.task = Task { [self] in
                            let result: Result<String, any Error>
                            do { result = .success(try await work()) } catch { result = .failure(error) }
                            finish(key, token, result)
                        }
                        entries[key] = entry
                    }
                    entries[key]?.waiters[id] = c
                    lock.unlock()
                }
            } onCancel: { leave(key, id) }
        }

        private func finish(_ key: String, _ token: UUID, _ result: Result<String, any Error>) {
            let waiters: [CheckedContinuation<String, any Error>] = lock.withLock {
                guard let entry = entries[key], entry.token == token else { return [] }
                entries[key] = nil
                return Array(entry.waiters.values)
            }
            for c in waiters { c.resume(with: result) }
        }

        private func leave(_ key: String, _ id: UUID) {
            let (waiter, task): (CheckedContinuation<String, any Error>?, Task<Void, Never>?) = lock.withLock {
                guard var entry = entries[key], let waiter = entry.waiters.removeValue(forKey: id) else { return (nil, nil) }
                if entry.waiters.isEmpty {
                    entries[key] = nil
                    return (waiter, entry.task)
                }
                entries[key] = entry
                return (waiter, nil)
            }
            task?.cancel()
            waiter?.resume(throwing: CancellationError())
        }
    }
    private static let inFlight = InFlight()

    /// One ssh probe (`uname -sm`, then whether the right version is installed); uploads when it is missing. Returns the
    /// remote binary path for `SSHLink.open`. Only macOS arm64 servers are supported. Concurrent calls for the same host and
    /// version share one upload. Each command gets 30 s (the upload: 30 s without progress); a longer wait is `.timedOut`.
    public static func ensureInstalled(_ target: SSHTarget, localBinary: URL) async throws -> String {
        try await ensureInstalled(target, localBinary: localBinary, environment: [:], commandTimeout: .seconds(30))
    }

    static func ensureInstalled(_ target: SSHTarget, localBinary: URL, environment: [String: String?],
                                commandTimeout: Duration) async throws -> String {
        let identity = try await identity(of: localBinary)
        let key = "\(target.alias)\n\(identity.version)"
        return try await inFlight.join(key) {
            do {
                let binary = try await install(target, localBinary: localBinary, identity: identity, environment: environment,
                                               timeout: commandTimeout)
                RemoteLogDedupe.clear("install:\(target.alias)")
                return binary
            } catch {
                // Not the error's text: ssh's stderr names hosts and paths. A retry loop that keeps failing the same way logs once.
                if !(error is CancellationError) {
                    let kind = (error as? SSHError)?.logName ?? "other"
                    if RemoteLogDedupe.changed("install:\(target.alias)", to: kind) {
                        AlloyLog.logger(.ssh).error("host install failed: \(kind, privacy: .public)")
                    } else {
                        AlloyLog.logger(.ssh).debug("host install failed again: \(kind, privacy: .public)")
                    }
                }
                throw error
            }
        }
    }

    private static func install(_ target: SSHTarget, localBinary: URL, identity: Identity, environment: [String: String?],
                                timeout: Duration) async throws -> String {
        let version = identity.version
        let binary = try remoteBinary(version: version)
        let dir = "~/.alloy/host/\(version)"
        let temp = "\(dir)/.alloy-host.tmp.\(String(format: "%016llx", UInt64.random(in: 0...UInt64.max)))"

        func run(_ command: String, input: URL? = nil, deadline: SSHDeadline? = nil) async throws -> SSHResult {
            let result = try await SSHCommand.run(target, command: command, input: input, deadline: deadline ?? .total(timeout),
                                                  environment: environment)
            guard result.status == 0 else { throw SSHError.classify(status: result.status, stderr: result.stderr) }
            return result
        }

        // The login shell's own output (a noisy .zshenv) can precede ours: uname is the last line, the version line the one before.
        let probe = try await run("/bin/sh -c 'test -x \(binary) && \(binary) --version || echo MISSING; uname -sm'")
        let lines = String(decoding: probe.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let uname = lines.last ?? ""
        guard uname == "Darwin arm64" else { throw SSHError.unsupported(uname) }
        if lines.count >= 2, lines[lines.count - 2] == version {
            AlloyLog.logger(.ssh).notice("host install: version \(version, privacy: .public) already on the server, reused")
            return binary
        }
        AlloyLog.logger(.ssh).notice("host install: uploading version \(version, privacy: .public)")

        // Upload to a temporary name of our own, verify, then move into place: a half-written binary is never run, and a
        // concurrent upload from another process cannot truncate this one's file.
        do {
            _ = try await run("umask 077; mkdir -p \(dir) && cat > \(temp)", input: localBinary, deadline: .stall(timeout))
            let sum = try await run("shasum -a 256 \(temp)")
            let remoteHash = String(decoding: sum.stdout, as: UTF8.self).split(separator: " ").first.map(String.init) ?? ""
            guard remoteHash == identity.sha256 else { throw SSHError.bridgeRefused("the uploaded alloy-host did not verify") }
            _ = try await run("chmod 0755 \(temp) && mv -f \(temp) \(binary)")
        } catch {
            // Remove only our own temp file (best effort, short). Detached: a cancelled install must still clean up.
            let command = "rm -f \(temp)"
            _ = await Task.detached { try? await SSHCommand.run(target, command: command, deadline: .total(.seconds(5)), environment: environment) }.value
            throw error
        }
        AlloyLog.logger(.ssh).notice("host install: version \(version, privacy: .public) installed")
        return binary
    }
}
