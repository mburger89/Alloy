import AlloyTestSupport
import CryptoKit
import Foundation
import Testing
@testable import AlloyRemote

private func hex16(_ data: Data) -> String { SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined() }

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}

/// A short scratch directory straight under /tmp (a Unix socket path must stay under 104 bytes), removed on deinit.
private final class ShortTemp: @unchecked Sendable {
    let url: URL
    init() {
        var template = Array("/tmp/p0a-XXXXXX".utf8CString)
        url = URL(fileURLWithPath: String(cString: mkdtemp(&template)), isDirectory: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

@Suite(.serialized) struct HostSocketTests {
    // MARK: - Privacy without touching the process umask

    /// `listen` must not change the process-wide umask: a directory another thread creates meanwhile would come out 0600
    /// (no owner-execute) and be unusable. The socket file itself is 0600 once `listen` returns.
    @Test func listenKeepsTheSocketPrivateWithoutAffectingOtherThreadsFiles() throws {
        let temp = ShortTemp()
        let stop = Locked(false)
        let finished = DispatchSemaphore(value: 0)
        let unusable = Locked<[String]>([])  // only the writer thread appends
        let writer = Thread {
            var n = 0
            while !stop.get() {
                n += 1
                let path = temp.url.appendingPathComponent("d\(n)").path
                guard mkdir(path, 0o755) == 0 else { continue }
                var info = stat()
                if stat(path, &info) == 0, info.st_mode & 0o100 == 0 { unusable.set(unusable.get() + [path]) }
            }
            finished.signal()
        }
        writer.start()
        var joined = false
        func stopAndJoin() { if !joined { joined = true; stop.set(true); finished.wait() } }
        defer { stopAndJoin() }  // however the test ends, the thread is stopped and joined
        let socketURL = temp.url.appendingPathComponent("s.sock")
        for _ in 0..<300 {
            let fd = try UnixSocket.listen(socketURL)
            var info = stat()
            #expect(stat(socketURL.path, &info) == 0 && info.st_mode & 0o777 == 0o600, "the socket file is 0600 when listen returns")
            close(fd)
            unlink(socketURL.path)
        }
        stopAndJoin()
        #expect(unusable.get().isEmpty, "directories made by another thread lost their owner-execute bit: \(unusable.get().prefix(3))")
    }

    // MARK: - Address length

    @Test func pathTooLongThrows() throws {
        func url(ofLength n: Int) -> URL {
            let prefix = "/tmp/"
            let name = String(repeating: "a", count: n - prefix.utf8.count - ".sock".utf8.count) + ".sock"
            return URL(fileURLWithPath: prefix + name)
        }
        let tooLong = url(ofLength: 104)
        #expect(tooLong.path.utf8.count == 104)
        #expect(throws: HostSocketError.pathTooLong) { try UnixSocket.listen(tooLong) }
        #expect(throws: HostSocketError.pathTooLong) { try UnixSocket.connect(tooLong) }
        #expect(throws: HostSocketError.pathTooLong) { try UnixSocket.connect(url(ofLength: 300)) }
        // One byte shorter fits: nothing listens there, which is a nil, not an error.
        let fits = url(ofLength: 103)
        #expect(try UnixSocket.connect(fits) == nil)
    }

    @Test func withAddressNeverChangesCwd() throws {
        let dir = TempDir("ahost-cwd")
        var deep = dir.url
        while deep.path.utf8.count < 140 { deep = deep.appendingPathComponent("nested-directory-name", isDirectory: true) }
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        let target = deep.appendingPathComponent("host.sock")
        func cwd() -> String {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            return getcwd(&buffer, buffer.count) == nil ? "?" : String(cString: buffer)
        }
        let before = cwd()
        let stop = Locked(false)
        let changes = Locked(0)
        let sampler = Thread {
            while !stop.get() { if cwd() != before { changes.add(1) } }
        }
        sampler.start()
        let done = DispatchSemaphore(value: 0)
        let caller = Thread {
            for _ in 0..<300 {
                _ = try? UnixSocket.connect(target)
                _ = try? UnixSocket.listen(target)
            }
            done.signal()
        }
        caller.start()
        done.wait()
        stop.set(true)
        #expect(changes.get() == 0)
        #expect(cwd() == before)
    }

    @Test func longSocketPathFallsBackToShortTmp() throws {
        let root = ShortTemp()
        let longHome = TempDir("ahost-long").url.appendingPathComponent(String(repeating: "h", count: 100), isDirectory: true)
        #expect(longHome.appendingPathComponent("host.sock").path.utf8.count >= HostPaths.maxSocketPathBytes)
        let url = try HostPaths.socket(home: longHome, shortRoot: root.url)
        #expect(url.path.utf8.count < HostPaths.maxSocketPathBytes)
        let dir = url.deletingLastPathComponent()
        #expect(dir.deletingLastPathComponent().path == root.url.path)
        #expect(dir.lastPathComponent == "alloy-host-\(getuid())")
        #expect(url.pathExtension == "sock")
        #expect(url.deletingPathExtension().lastPathComponent.count == 12)
        var info = stat()
        #expect(lstat(dir.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
        #expect(info.st_uid == getuid())
        // Stable for a home (so every version of the host finds the same socket), distinct between homes, and usable.
        #expect(try HostPaths.socket(home: longHome, shortRoot: root.url) == url)
        let other = longHome.deletingLastPathComponent().appendingPathComponent(String(repeating: "g", count: 100), isDirectory: true)
        #expect(try HostPaths.socket(home: other, shortRoot: root.url) != url)
        let listener = try UnixSocket.listen(url)
        let client = try #require(try UnixSocket.connect(url))
        close(client)
        close(listener)
    }

    @Test func shortFallbackDirectoryMustBePrivateAndOurs() throws {
        let longHome = URL(fileURLWithPath: "/tmp/" + String(repeating: "h", count: 110), isDirectory: true)
        // Group/other access: refused (not repaired).
        let open = ShortTemp()
        let openDir = open.url.appendingPathComponent("alloy-host-\(getuid())")
        try FileManager.default.createDirectory(at: openDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        #expect(throws: HostSocketError.self) { try HostPaths.socket(home: longHome, shortRoot: open.url) }
        // A symlink planted in its place: refused.
        let planted = ShortTemp()
        let elsewhere = ShortTemp()
        try FileManager.default.createSymbolicLink(at: planted.url.appendingPathComponent("alloy-host-\(getuid())"),
                                                   withDestinationURL: elsewhere.url)
        #expect(throws: HostSocketError.self) { try HostPaths.socket(home: longHome, shortRoot: planted.url) }
    }

    // MARK: - Layout

    @Test func socketIsVersionIndependent() throws {
        let home = URL(fileURLWithPath: "/tmp/ahost-layout", isDirectory: true)
        #expect(try HostPaths.socket(home: home).path == "/tmp/ahost-layout/host.sock")
        #expect(HostPaths.pidFile(home: home).path == "/tmp/ahost-layout/daemon.pid")
        #expect(HostPaths.lockFile(home: home).path == "/tmp/ahost-layout/daemon.lock")
        // Only the binaries' directory depends on the version.
        #expect(HostPaths.versionDir(home: home, version: "aaaa").path == "/tmp/ahost-layout/aaaa")
        #expect(HostPaths.versionDir(home: home, version: "bbbb").path == "/tmp/ahost-layout/bbbb")
    }

    @Test func setCurrentSwapsAtomically() async throws {
        let home = TempDir("ahost-current")
        #expect(HostPaths.current(home: home.url) == nil)
        try HostPaths.setCurrent(version: "aaaa", home: home.url)
        #expect(HostPaths.current(home: home.url) == "aaaa")
        let link = home.url.appendingPathComponent("current").path
        let stop = Locked(false)
        let bad = Locked(0)
        let reader = Thread {
            while !stop.get() {
                var buffer = [CChar](repeating: 0, count: 64)
                let n = readlink(link, &buffer, buffer.count - 1)
                // Never missing, never half-written: always one of the two targets.
                if n <= 0 { bad.add(1); continue }
                let target = String(cString: buffer)
                if target != "aaaa" && target != "bbbb" { bad.add(1) }
            }
        }
        reader.start()
        for i in 0..<2000 { try HostPaths.setCurrent(version: i.isMultiple(of: 2) ? "bbbb" : "aaaa", home: home.url) }
        stop.set(true)
        #expect(bad.get() == 0)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: home.url.path).filter { $0 != "current" }
        #expect(leftovers.isEmpty)
    }

    // MARK: - Content-hash version

    @Test func versionIsContentHashOfBinary() throws {
        let dir = TempDir("ahost-hash")
        let copy = dir.file("alloy-host-copy")
        try FileManager.default.copyItem(at: hostBinary(), to: copy)
        let expected = hex16(try Data(contentsOf: copy))
        let version = try HostPaths.contentVersion(ofBinaryAt: copy)
        #expect(version == expected)
        #expect(version.count == 16)
        #expect(version.allSatisfy { "0123456789abcdef".contains($0) })
        // Any change to the bytes changes it.
        let handle = try FileHandle(forWritingTo: copy)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        #expect(try HostPaths.contentVersion(ofBinaryAt: copy) != version)
        // The binary reports the hash of itself (no override in the environment).
        let process = Process()
        process.executableURL = hostBinary()
        process.arguments = ["--version"]
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "ALLOY_HOST_APP_VERSION")
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(text.trimmingCharacters(in: .whitespacesAndNewlines) == (try HostPaths.contentVersion(ofBinaryAt: hostBinary())))
    }

    @Test func contentVersionOfMissingFileThrows() {
        #expect(throws: (any Error).self) { try HostPaths.contentVersion(ofBinaryAt: URL(fileURLWithPath: "/nonexistent/alloy-host")) }
    }

    // MARK: - Reader thread and descriptor

    @Test func fdClosedOnlyAfterReaderEnds() async throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let fd = fds[0]
        defer { close(fds[1]) }
        let log = Log()
        let reader = FDReader(fd: fd)
        let stream = reader.stream(onEnd: { log.add("ended") })
        let consumer = Task { for await _ in stream {} }
        // One chunk through, so the consumer is asking for the next one and the thread is blocked in read(2) on `fd`.
        try fdWriteAll(fds[1], Data([1]))
        try await Task.sleep(for: .milliseconds(150))
        // Stopping the stream does not interrupt that read.
        reader.stop()
        let closer = Task {
            await reader.waitUntilEnded()
            log.add("closing")
            close(fd)
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(log.all.isEmpty, "the descriptor must not be closed while the reader may still read it")
        shutdown(fd, SHUT_RD)  // what the owner does to wake it
        await closer.value
        await consumer.value
        #expect(log.all == ["ended", "closing"])
    }

    @Test func waitUntilEndedReturnsForAReaderThatNeverStarted() async {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        await FDReader(fd: fds[0]).waitUntilEnded()
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ new: Value) { lock.withLock { value = new } }
}

private extension Locked where Value == Int {
    func add(_ n: Int) { lock.withLock { value += n } }
}
