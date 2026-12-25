import AlloyCore
import Foundation

/// Where `alloy-host` keeps its files: `$ALLOY_HOST_HOME` (default `~/.alloy/host`).
///
/// ```
/// <home>/host.sock        the one socket; any version's bridge relays to whatever daemon listens here
/// <home>/daemon.pid       the running daemon
/// <home>/daemon.lock      flock: one daemon per home
/// <home>/current          symlink to the version directory that should run
/// <home>/<version>/alloy-host   the binaries, one directory per content hash
/// ```
public enum HostPaths {
    /// This `alloy-host`'s version: the first 16 hex characters of the SHA-256 of its own binary, computed once.
    /// `ALLOY_HOST_APP_VERSION` (when not empty) overrides it (tests, packaging). If the binary cannot be hashed there is no
    /// honest version to run under, so the process exits with an error rather than using a made-up directory.
    public static let version: String = {
        if let override = ProcessInfo.processInfo.environment["ALLOY_HOST_APP_VERSION"], !override.isEmpty { return override }
        do {
            guard let path = Bundle.main.executablePath else { throw HostSocketError(what: "no executable path", code: ENOENT) }
            return try contentVersion(ofBinaryAt: URL(fileURLWithPath: path))
        } catch {
            AlloyLog.logger(.host).error("cannot compute the host version (hash of its own binary): \(String(describing: error), privacy: .private)")
            exit(1)
        }
    }()

    /// First 16 lowercase hex characters of the SHA-256 of the file's bytes. Streamed through one 64 KiB buffer: the daemon
    /// hashes its own binary at start-up and must stay small when idle.
    public static func contentVersion(ofBinaryAt url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw HostSocketError(what: "open \(url.path)", code: errno) }
        defer { close(fd) }
        var hasher = SHA256Digest.Hasher()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            if n < 0 { throw HostSocketError(what: "read \(url.path)", code: errno) }
            if n == 0 { break }
            hasher.update(buffer, count: n)
        }
        return SHA256Digest.hexString(ofDigest: Array(hasher.finalize().prefix(8)))
    }

    public static func home() -> URL {
        if let override = ProcessInfo.processInfo.environment["ALLOY_HOST_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".alloy/host", isDirectory: true)
    }

    public static func versionDir(home: URL = home(), version: String = version) -> URL {
        home.appendingPathComponent(version, isDirectory: true)
    }
    public static func pidFile(home: URL = home()) -> URL { home.appendingPathComponent("daemon.pid") }
    public static func lockFile(home: URL = home()) -> URL { home.appendingPathComponent("daemon.lock") }

    /// A socket path must fit `sockaddr_un.sun_path`, which holds 104 bytes on macOS and 108 on Linux (including the terminating NUL).
    #if canImport(Darwin)
    public static let maxSocketPathBytes = 104
    #else
    public static let maxSocketPathBytes = 108
    #endif

    /// The daemon's socket: `<home>/host.sock`, or, when that path is too long for a Unix socket,
    /// `<shortRoot>/alloy-host-<uid>/<12 hex of SHA-256(home path)>.sock`. The fallback is keyed by the home (not the version),
    /// so every version of the host finds the same socket. Its directory is created 0700 and, whether new or found, must be a
    /// real directory owned by this user with no group or other access, or this throws (nothing is chmod-ed or trusted).
    public static func socket(home: URL = home(), shortRoot: URL = URL(fileURLWithPath: "/tmp", isDirectory: true)) throws -> URL {
        let direct = home.appendingPathComponent("host.sock")
        if direct.path.utf8.count < maxSocketPathBytes { return direct }
        let digest = SHA256Digest.hexString(ofDigest: Array(SHA256Digest.hash(Data(home.standardizedFileURL.path.utf8)).prefix(6)))
        let dir = shortRoot.appendingPathComponent("alloy-host-\(getuid())", isDirectory: true)
        try ensureOwnerOnlyDirectory(dir)
        let url = dir.appendingPathComponent("\(digest).sock")
        guard url.path.utf8.count < maxSocketPathBytes else { throw HostSocketError.pathTooLong }
        return url
    }

    private static func ensureOwnerOnlyDirectory(_ dir: URL) throws {
        if mkdir(dir.path, 0o700) != 0 && errno != EEXIST { throw HostSocketError(what: "mkdir \(dir.path)", code: errno) }
        var info = stat()
        guard lstat(dir.path, &info) == 0 else { throw HostSocketError(what: "stat \(dir.path)", code: errno) }
        // lstat: a symlink planted at the path is refused, never followed.
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw HostSocketError(what: "\(dir.path) is not a private directory owned by this user", code: EACCES)
        }
    }

    /// The version `<home>/current` points at, or nil when there is no such link.
    public static func current(home: URL = home()) -> String? {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: home.appendingPathComponent("current").path))
            .map { ($0 as NSString).lastPathComponent }
    }

    /// Points `<home>/current` at `version` (a relative link) atomically: a temporary link, then `rename` over `current`, so a
    /// reader sees the old target or the new one, never a missing link.
    public static func setCurrent(version: String, home: URL = home()) throws {
        let link = home.appendingPathComponent("current").path
        let tmp = home.appendingPathComponent(".current.\(getpid()).\(UInt32.random(in: 0...UInt32.max))").path
        guard symlink(version, tmp) == 0 else { throw HostSocketError(what: "symlink", code: errno) }
        guard rename(tmp, link) == 0 else {
            let code = errno
            unlink(tmp)
            throw HostSocketError(what: "rename", code: code)
        }
    }
}

public struct HostSocketError: Error, CustomStringConvertible, Equatable {
    public var what: String
    public var code: Int32
    public var description: String { "\(what): \(String(cString: strerror(code)))" }

    /// The path does not fit a Unix socket address.
    public static let pathTooLong = HostSocketError(what: "socket path too long", code: ENAMETOOLONG)
}

/// Unix-domain sockets, with no TCP anywhere.
public enum UnixSocket {
    /// `sockaddr_un` holds 104 bytes of path on macOS; a path of that length or longer throws `HostSocketError.pathTooLong`.
    /// (`HostPaths.socket` always hands out a short one.) It never changes the working directory: that is process-wide.
    private static func withAddress<T>(_ url: URL, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        let path = url.path
        guard path.utf8.count < capacity else { throw HostSocketError.pathTooLong }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, byte) in path.utf8.enumerated() { raw[i] = byte }
            raw[path.utf8.count] = 0
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        return try withUnsafePointer(to: &addr) { try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, size) } }
    }

    private static func makeSocket() throws -> Int32 {
        #if canImport(Darwin)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #elseif canImport(Glibc)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)  // glibc imports these as an enum
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0)  // close-on-exec from birth: no window for a concurrent spawn
        #endif
        guard fd >= 0 else { throw HostSocketError(what: "socket", code: errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        return fd
    }

    /// Binds and listens; the socket file is owner-only (0600). The process umask is not touched (it is process-wide, and a
    /// directory another thread creates meanwhile would come out unusable): the file is made 0600 between `bind` and `listen`,
    /// and nobody can connect before `listen`.
    public static func listen(_ url: URL) throws -> Int32 {
        let fd = try makeSocket()
        var bound = false
        do {
            try withAddress(url) { addr, size in
                guard bind(fd, addr, size) == 0 else { throw HostSocketError(what: "bind", code: errno) }
            }
            bound = true
            guard chmod(url.path, 0o600) == 0 else { throw HostSocketError(what: "chmod", code: errno) }
            guard Darwin_listen(fd, 128) == 0 else { throw HostSocketError(what: "listen", code: errno) }
        } catch {
            close(fd)
            if bound { unlink(url.path) }  // the file this call created; a failed bind leaves someone else's file alone
            throw error
        }
        return fd
    }

    /// A connected descriptor, or nil if nothing is listening. Throws `pathTooLong` for an address that cannot be expressed.
    public static func connect(_ url: URL) throws -> Int32? {
        let fd = try makeSocket()
        do {
            let ok = try withAddress(url) { addr, size in Darwin_connect(fd, addr, size) == 0 }
            if !ok { close(fd); return nil }
        } catch {
            close(fd)
            throw error
        }
        return fd
    }
}

private func Darwin_listen(_ fd: Int32, _ backlog: Int32) -> Int32 { listen(fd, backlog) }
private func Darwin_connect(_ fd: Int32, _ addr: UnsafePointer<sockaddr>, _ size: socklen_t) -> Int32 { connect(fd, addr, size) }

public func fdWriteAll(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
            let n = write(fd, base + offset, raw.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                throw HostSocketError(what: "write", code: errno)
            }
            offset += n
        }
    }
}

/// Blocking reads from a descriptor on a dedicated thread (no polling, no timers). Read the first line with `readLine()`,
/// then take the rest as a stream. The stream has backpressure: the thread reads the next chunk only once the consumer has
/// asked for it, so a slow consumer never makes the process buffer without limit (the kernel socket buffer pushes back).
public final class FDReader: @unchecked Sendable {
    private let fd: Int32
    private var leftover = Data()
    private let state = Handoff()

    public init(fd: Int32) { self.fd = fd }

    /// One line (without the newline), or nil on EOF/error/oversize. Bytes after the newline are kept for `stream`.
    public func readLine(maxLength: Int = 4096) -> Data? {
        var buffer = Data(capacity: 256)
        var chunk = [UInt8](repeating: 0, count: 256)
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                leftover = Data(buffer[(nl + 1)...])
                return Data(buffer[..<nl])
            }
            if buffer.count > maxLength { return nil }
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    /// Ends the stream: wakes the reader thread if it is waiting for the consumer. A thread blocked in `read` ends when the
    /// owner of the descriptor does `shutdown(fd, SHUT_RD)`.
    public func stop() { state.stop() }

    /// Returns once the reader thread has left its loop (after `onEnd`), or at once if `stream` was never started. The owner of
    /// the descriptor closes it only after this, so the thread can never `read` a closed (or reused) descriptor number. Wake
    /// the thread first: `stop()`, and `shutdown(fd, SHUT_RD)` if it may be blocked in `read`.
    public func waitUntilEnded() async { await state.waitExited() }

    /// Everything that follows, in chunks. `onEnd` runs once at EOF, error or `stop()`, before the stream finishes.
    public func stream(onEnd: (@Sendable () -> Void)? = nil) -> AsyncStream<Data> {
        let fd = fd
        let handoff = state
        handoff.preload(leftover)
        handoff.markStarted()
        leftover = Data()
        let thread = Thread {
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while handoff.waitForDemand() {
                let n = read(fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { handoff.retryDemand(); continue }
                if n <= 0 { break }
                handoff.put(Data(chunk[0..<n]))
            }
            onEnd?()
            handoff.finish()
            handoff.threadExited()
        }
        thread.stackSize = 256 * 1024
        thread.start()
        return AsyncStream(unfolding: { await handoff.take() })
    }
}

/// One-slot handoff between the reader thread and the stream's consumer.
private final class Handoff: @unchecked Sendable {
    private let lock = NSLock()
    private let demand = DispatchSemaphore(value: 0)
    private var slot: Data?
    private var finished = false
    private var stopped = false
    private var waiter: CheckedContinuation<Data?, Never>?
    private var first: Data?
    private var started = false
    private var exited = false
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() { lock.withLock { started = true } }

    func threadExited() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            exited = true
            defer { exitWaiters = [] }
            return exitWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func waitExited() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = lock.withLock { () -> Bool in
                if !started || exited { return true }
                exitWaiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }

    func preload(_ data: Data) { lock.withLock { first = data.isEmpty ? nil : data } }

    /// Reader side: blocks until the consumer wants more. False once stopped.
    func waitForDemand() -> Bool {
        demand.wait()
        return !lock.withLock { stopped }
    }

    func retryDemand() { demand.signal() }

    func put(_ data: Data) {
        let resume = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
            if let w = waiter { waiter = nil; return w }
            slot = data
            return nil
        }
        resume?.resume(returning: data)
    }

    func finish() {
        let resume = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
            finished = true
            let w = waiter
            waiter = nil
            return w
        }
        resume?.resume(returning: nil)
    }

    func stop() {
        lock.withLock { stopped = true }
        demand.signal()
    }

    /// Consumer side: asks for one chunk and waits for it.
    func take() async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            enum Action { case value(Data?), wait }
            let action = lock.withLock { () -> Action in
                if let d = first { first = nil; return .value(d) }
                if let d = slot { slot = nil; return .value(d) }
                if finished || stopped { return .value(nil) }
                waiter = continuation
                return .wait
            }
            switch action {
            case .value(let d):
                // The slot is free again: let the reader fetch the next chunk.
                if d != nil { demand.signal() }
                continuation.resume(returning: d)
            case .wait:
                demand.signal()
            }
        }
    }
}
