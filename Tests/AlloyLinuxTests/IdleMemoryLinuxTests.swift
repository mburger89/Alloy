#if os(Linux)
import AlloyCore
import AlloyRPC
import AlloyTestSupport
import Foundation
import Testing
@testable import AlloyHost
@testable import AlloyRemote

/// What the idle daemon keeps of its own after a session, read from `/proc/<pid>/smaps_rollup` (the counterpart of the macOS
/// physical footprint): the static musl daemon runs mimalloc, which used to keep 27 MB of arena after a session.
@Suite(.serialized) struct IdleMemoryLinuxTests {
    /// A session as the app makes one: attach, a watch, the login-shell PATH, a few dozen listings and reads; then it leaves.
    static func runSession(_ daemon: HostOnLinuxTests.Daemon) async throws {
        let tree = TempDir("lin-idle-tree")
        for i in 0..<200 { try Data(String(repeating: "hello\n", count: 200).utf8).write(to: tree.file("f\(i).txt")) }
        let (fd, rpc, blobs) = try await daemon.connectWithBlobs()
        defer { daemon.closeClient(fd) }
        let _: HostRPC.HelloResult = try await HostRPC.call(.hello, HostRPC.HelloParams(clientID: UUID(), clientName: "idle-test"), on: rpc)
        let _: HostRPC.AttachResult = try await HostRPC.call(.attach, HostRPC.AttachParams(root: tree.url.path), on: rpc)
        let _: HostRPC.WatchStartResult = try await HostRPC.call(.watch, HostRPC.WatchStartParams(root: tree.url.path), on: rpc)
        let _: HostRPC.LoginPATHResult = try await HostRPC.call(.loginPATH, HostRPC.Empty(), on: rpc)
        for _ in 0..<30 {
            let _: HostRPC.ListResult = try await HostRPC.call(.list, HostRPC.PathParams(path: tree.url.path), on: rpc)
            let _: HostRPC.KindResult = try await HostRPC.call(.kind, HostRPC.PathParams(path: tree.url.path), on: rpc)
        }
        for i in 0..<30 {
            let r: HostRPC.ReadResult = try await HostRPC.call(.read, HostRPC.ReadParams(path: tree.file("f\(i).txt").path), on: rpc)
            _ = try await blobs.claim(r.data)
        }
        // The session ends without a watch.stop: the daemon cleans up after a client that is gone.
    }

    @Test func daemonReturnsItsArenaAfterASession() async throws {
        let daemon = try HostOnLinuxTests.Daemon()
        defer { daemon.stop() }
        let pid = daemon.process.processIdentifier
        let fresh = try ProcRollup.read(pid: pid).anonymousKB
        try await Self.runSession(daemon)
        try await Task.sleep(for: .seconds(6))
        let after = try ProcRollup.read(pid: pid)
        print("alloy-host anonymous memory: fresh \(fresh) KB, after a session \(after.anonymousKB) KB (private \(after.privateKB) KB)")
        // 27 MB with mimalloc's defaults (a 1 GB arena committed up front and backed by huge pages); about 1.7 MB with the options
        // CHostSupport sets and the collect on idle entry.
        #expect(after.anonymousKB <= 4 * 1024, "anonymous memory after a session: \(after.anonymousKB) KB")
    }

    /// Fifty requests at once (the shape of the burst in HostServicesTests.idleAfterBurstUnder15MB), then the client leaves.
    @Test func daemonReturnsItsArenaAfterABurst() async throws {
        let daemon = try HostOnLinuxTests.Daemon()
        defer { daemon.stop() }
        let pid = daemon.process.processIdentifier
        let tree = TempDir("lin-burst-tree")
        try Data(repeating: 0x61, count: 5000).write(to: tree.file("long.txt"))
        let (fd, rpc, blobs) = try await daemon.connectWithBlobs()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask {
                    switch i % 3 {
                    case 0: let _: HostRPC.KindResult = try await HostRPC.call(.kind, HostRPC.PathParams(path: tree.url.path), on: rpc)
                    case 1: let _: HostRPC.ListResult = try await HostRPC.call(.list, HostRPC.PathParams(path: tree.url.path), on: rpc)
                    default:
                        let r: HostRPC.ReadResult = try await HostRPC.call(.read, HostRPC.ReadParams(path: tree.file("long.txt").path), on: rpc)
                        _ = try await blobs.claim(r.data)
                    }
                }
            }
            try await group.waitForAll()
        }
        daemon.closeClient(fd)
        try await Task.sleep(for: .seconds(6))  // the workers retire after 2 s without work
        let after = try ProcRollup.read(pid: pid)
        print("alloy-host after a burst: rss \(after.rssKB) KB, anonymous \(after.anonymousKB) KB, file \(after.fileKB) KB")
        #expect(after.anonymousKB <= 4 * 1024, "anonymous memory after a burst: \(after.anonymousKB) KB")
    }

    /// Foundation's `Process` starts a thread, on first use, that never ends; the daemon runs its commands (the systemd probe at
    /// hello, git, the login shell, agents) without it. A thread left after a session is the sign it is back.
    @Test func daemonKeepsTwoThreadsAfterASession() async throws {
        let daemon = try HostOnLinuxTests.Daemon()
        defer { daemon.stop() }
        let pid = daemon.process.processIdentifier
        try await Self.runSession(daemon)
        var threads = 0
        for _ in 0..<60 {
            threads = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/task").count) ?? -1
            if threads <= 2 { break }
            try await Task.sleep(for: .seconds(1))
        }
        #expect(threads == 2, "threads after a session: \(threads)")
    }
}
#endif
