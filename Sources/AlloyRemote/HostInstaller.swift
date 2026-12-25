import AlloyCore
import Foundation

/// The servers Alloy can install on, named by what `uname -sm` prints there. Nothing else is accepted: the text from the
/// server never reaches a shell command.
public enum ServerPlatform: Equatable, Hashable, Sendable {
    case macOSArm64, linuxX86_64, linuxAarch64

    /// From a `uname -sm` line (`Darwin arm64`, `Linux x86_64`, `Linux aarch64`); nil for anything else.
    public init?(uname: String) {
        switch uname {
        case "Darwin arm64": self = .macOSArm64
        case "Linux x86_64": self = .linuxX86_64
        case "Linux aarch64": self = .linuxAarch64
        default: return nil
        }
    }

    /// The `uname -sm` line, for messages.
    public var uname: String {
        switch self {
        case .macOSArm64: "Darwin arm64"
        case .linuxX86_64: "Linux x86_64"
        case .linuxAarch64: "Linux aarch64"
        }
    }

    /// What a message calls the platform: "macOS arm64", "Linux x86_64", "Linux aarch64".
    public var displayName: String {
        switch self {
        case .macOSArm64: "macOS arm64"
        case .linuxX86_64: "Linux x86_64"
        case .linuxAarch64: "Linux aarch64"
        }
    }

    /// The value of the test hook `ALLOY_SERVER_PLATFORM` (`linux-x86_64`, `linux-aarch64`, `macos-arm64`); nil for anything else.
    /// The installer reads the hook only in DEBUG builds (see `HostInstaller.install`); a release build never looks at it.
    init?(hook: String) {
        switch hook {
        case "macos-arm64": self = .macOSArm64
        case "linux-x86_64": self = .linuxX86_64
        case "linux-aarch64": self = .linuxAarch64
        default: return nil
        }
    }

    /// The directory name under `linux/` (nil for macOS).
    var linuxArchitecture: String? {
        switch self {
        case .macOSArm64: nil
        case .linuxX86_64: "x86_64"
        case .linuxAarch64: "aarch64"
        }
    }
}

/// Finds the `alloy-host` that ships with the app, one per server platform.
public enum HostBinary {
    /// How the installer asks for the program to put on a server of a given platform (nil: this build has none).
    public typealias Lookup = @Sendable (ServerPlatform) -> URL?

    /// macOS: `Alloy.app/Contents/Helpers/alloy-host`, else (dev builds) `.build/debug|release/alloy-host` under the current
    /// directory. (`Bundle.url(forAuxiliaryExecutable:)` only looks in `Contents/MacOS`, where the helper is not.)
    /// Linux: `Alloy.app/Contents/Resources/linux/<arch>/alloy-host.gz` (a gzip file and a resource, not a helper, so codesign
    /// leaves it alone), else the raw `build/linux/<arch>/alloy-host` under the current directory. Either way the program's
    /// version is the hash of its uncompressed bytes (`HostInstaller.identity(of:)`).
    public static func locate(for platform: ServerPlatform) -> URL? {
        locate(for: platform, bundleURL: Bundle.main.bundleURL,
               currentDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
    }

    static func locate(for platform: ServerPlatform, bundleURL: URL, currentDirectory: URL) -> URL? {
        let fm = FileManager.default
        if let arch = platform.linuxArchitecture {
            // Uploaded, never run here. An unreadable one is still found, so the installer can say why it cannot use it.
            let candidates = [
                bundleURL.appendingPathComponent("Contents/Resources/linux/\(arch)/alloy-host.gz"),
                currentDirectory.appendingPathComponent("build/linux/\(arch)/alloy-host"),
            ]
            return candidates.first {
                var isDirectory: ObjCBool = false
                return fm.fileExists(atPath: $0.path, isDirectory: &isDirectory) && !isDirectory.boolValue
            }
        }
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

    /// Version and full SHA-256 of a local binary, hashed once (one pass) per path, off the calling actor. A `.gz` file is hashed as
    /// its decompressed bytes (streamed, never written out), so a bundled program and the raw build of the same bytes have one
    /// version.
    struct Identity: Sendable, Equatable { var version: String; var sha256: String }
    private static let cache = NSLock()
    nonisolated(unsafe) private static var identities: [String: Identity] = [:]

    static func identity(of binary: URL) async throws -> Identity {
        let key = binary.standardizedFileURL.path
        if let known = cache.withLock({ identities[key] }) { return known }
        let identity = try await Task.detached { () throws -> Identity in
            let sha = isGzip(binary) ? try await GzipFile.sha256Hex(of: binary) : try sha256Hex(of: binary)
            return Identity(version: String(sha.prefix(16)), sha256: sha)
        }.value
        cache.withLock { identities[key] = identity }
        return identity
    }

    static func isGzip(_ url: URL) -> Bool { url.pathExtension == "gz" }

    private static func sha256Hex(of url: URL) throws -> String {
        SHA256Digest.hexString(ofDigest: try SHA256Digest.hashFile(at: url, chunkSize: 64 * 1024))
    }

    /// Installs in flight, by alias, platform and version: a second caller joins the first instead of uploading again. Each caller waits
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

    /// One ssh probe (what every installed version prints for `--version`, then `uname -sm`); uploads when the right version is
    /// missing. The right version is the hash of the binary `binaries` gives for the server's platform, so it is known only
    /// after the probe, and a server that already has it costs no second command. Returns the remote binary path for
    /// `SSHLink.open`. macOS arm64 and Linux x86_64/aarch64 servers are supported. Concurrent calls for the same host,
    /// platform and version share one upload. Each command gets 30 s (the upload: 30 s without progress); a longer wait is `.timedOut`.
    public static func ensureInstalled(_ target: SSHTarget, binaries: @escaping HostBinary.Lookup) async throws -> String {
        try await ensureInstalled(target, binaries: binaries, environment: [:], commandTimeout: .seconds(30))
    }

    /// Tests: one binary for every platform.
    static func ensureInstalled(_ target: SSHTarget, localBinary: URL, environment: [String: String?],
                                commandTimeout: Duration) async throws -> String {
        try await ensureInstalled(target, binaries: { _ in localBinary }, environment: environment, commandTimeout: commandTimeout)
    }

    static func ensureInstalled(_ target: SSHTarget, binaries: @escaping HostBinary.Lookup, environment: [String: String?],
                                commandTimeout: Duration) async throws -> String {
        do {
            let binary = try await install(target, binaries: binaries, environment: environment, timeout: commandTimeout)
            RemoteLogDedupe.clear("install:\(target.alias)")
            return binary
        } catch {
            // A cancelled caller is cancelled, whatever the interrupted ssh command reported.
            if Task.isCancelled { throw CancellationError() }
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

    private static func install(_ target: SSHTarget, binaries: HostBinary.Lookup, environment: [String: String?],
                                timeout: Duration) async throws -> String {
        @Sendable func run(_ command: String, input: URL? = nil, deadline: SSHDeadline? = nil) async throws -> SSHResult {
            let result = try await SSHCommand.run(target, command: command, input: input, deadline: deadline ?? .total(timeout),
                                                  environment: environment)
            guard result.status == 0 else { throw SSHError.classify(status: result.status, stderr: result.stderr) }
            return result
        }

        // The version this app has for each platform (hashed once per path, off the calling actor).
        // A binary that cannot be read only affects servers of its own platform: it gets no entry in the probe, and a server
        // that reports it fails with the real reason.
        var identities: [ServerPlatform: Identity] = [:]
        var unreadable: Set<ServerPlatform> = []
        for platform in [ServerPlatform.macOSArm64, .linuxAarch64, .linuxX86_64] {
            guard let url = binaries(platform) else { continue }
            do { identities[platform] = try await identity(of: url) } catch {
                if error is CancellationError { throw error }
                unreadable.insert(platform)
            }
        }

        // Fixed text and hex versions computed here, nothing from the server. The server maps its own `uname -sm` to the
        // version this app has for it, runs `--version` of that exact path only (MISSING if absent), then prints `uname -sm`.
        // A platform this app has no binary for has no entry. The login shell's own output (a noisy .zshenv) can precede
        // ours: uname is the last line, the version line the one before.
        let entries = [ServerPlatform.macOSArm64, .linuxX86_64, .linuxAarch64].compactMap { platform in
            identities[platform].map { "\"\(platform.uname)\") v=\($0.version);;" }
        }.joined(separator: " ")
        // The line before those two says whether the server has `gzip` (a compressed upload is unpacked there).
        let command = "/bin/sh -c 'if command -v gzip >/dev/null 2>&1; then echo GZIP; else echo NOGZIP; fi; "
            + "case \"$(uname -sm)\" in \(entries) *) v=;; esac; b=~/.alloy/host/$v/alloy-host; "
            + "if [ -n \"$v\" ] && test -x \"$b\"; then \"$b\" --version </dev/null; else echo MISSING; fi; uname -sm'"
        // Run as a private, never-shared `join`, so a cancelled caller returns at once even when the ssh child is slow to die.
        let probe = try await inFlight.join("\(target.alias)\nprobe\n\(UUID())") {
            String(decoding: try await run(command).stdout, as: UTF8.self)
        }
        let lines = probe.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let uname = lines.last ?? ""
        let serverHasGzip = lines.count >= 3 && lines[lines.count - 3] == "GZIP"
        guard var platform = ServerPlatform(uname: uname) else { throw SSHError.unsupported(uname) }
#if DEBUG
        // Test hook: put the program of another platform on this server (an x86_64 one on a Rosetta VM). Compiled out of release.
        if let hook = (environment["ALLOY_SERVER_PLATFORM"] ?? nil) ?? ProcessInfo.processInfo.environment["ALLOY_SERVER_PLATFORM"],
           let forced = ServerPlatform(hook: hook) {
            platform = forced
        }
#endif
        if unreadable.contains(platform) { throw SSHError.bridgeRefused("the server program for \(platform.uname) could not be read") }
        guard let localBinary = binaries(platform), let identity = identities[platform] else {
            throw SSHError.noServerProgram(platform.displayName)
        }
        let version = identity.version
        let binary = try remoteBinary(version: version)
        if lines.count >= 2, lines[lines.count - 2] == version {
            AlloyLog.logger(.ssh).notice("host install: version \(version, privacy: .public) already on the server, reused")
            return binary
        }

        // The platform is in the key beside the version: two platforms' programs are never confused, whatever they hash to.
        let key = "\(target.alias)\n\(platform.uname)\n\(version)"
        return try await inFlight.join(key) {
            try await upload(target, localBinary: localBinary, identity: identity, serverHasGzip: serverHasGzip,
                             environment: environment, timeout: timeout)
        }
    }

    private static func upload(_ target: SSHTarget, localBinary: URL, identity: Identity, serverHasGzip: Bool,
                               environment: [String: String?], timeout: Duration) async throws -> String {
        let version = identity.version
        let binary = try remoteBinary(version: version)
        let dir = "~/.alloy/host/\(version)"
        let temp = "\(dir)/.alloy-host.tmp.\(String(format: "%016llx", UInt64.random(in: 0...UInt64.max)))"

        func run(_ command: String, input: URL? = nil, gunzipInput: Bool = false, deadline: SSHDeadline? = nil) async throws -> SSHResult {
            let result = try await SSHCommand.run(target, command: command, input: input, gunzipInput: gunzipInput,
                                                  deadline: deadline ?? .total(timeout), environment: environment)
            guard result.status == 0 else { throw SSHError.classify(status: result.status, stderr: result.stderr) }
            return result
        }
        AlloyLog.logger(.ssh).notice("host install: uploading version \(version, privacy: .public)")

        // Upload to a temporary name of our own, verify, then move into place: a half-written binary is never run, and a
        // concurrent upload from another process cannot truncate this one's file.
        do {
            // A compressed program goes as it is to a server that has gzip, which unpacks it into the temp file; any other server is
            // sent the decompressed bytes. The check below compares the whole unpacked file with the uncompressed hash either way.
            if isGzip(localBinary) && serverHasGzip {
                _ = try await run("umask 077; mkdir -p \(dir) && gzip -dc > \(temp)", input: localBinary, deadline: .stall(timeout))
            } else {
                _ = try await run("umask 077; mkdir -p \(dir) && cat > \(temp)", input: localBinary, gunzipInput: isGzip(localBinary),
                                  deadline: .stall(timeout))
            }
            // POSIX `if` goes to /bin/sh: the login shell may be fish or csh (the probe does the same). `temp` is `~/` and hex, so
            // it needs no quoting inside the single quotes, and `~` expands in sh.
            let sum = try await run("/bin/sh -c 'if command -v sha256sum >/dev/null 2>&1; then sha256sum \(temp); else shasum -a 256 \(temp); fi'")
            let remoteHash = String(decoding: sum.stdout, as: UTF8.self).split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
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
