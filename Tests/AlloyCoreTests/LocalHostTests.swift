@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

@Suite struct LocalHostTests {
    let dir = TempDir("alloy-localhost")
    let fs = LocalHost().fs

    @Test func replaceKeepsMode() async throws {
        let f = dir.file("a.sh")
        try "old".write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: f.path)
        let outcome = try await fs.replaceAtomically(Data("new".utf8), at: f, unlessMovedFrom: nil)
        guard case .wrote = outcome else { Issue.record("expected wrote"); return }
        let mode = try FileManager.default.attributesOfItem(atPath: f.path)[.posixPermissions] as? Int
        #expect(mode == 0o750)
        #expect(try String(contentsOf: f, encoding: .utf8) == "new")
    }

    @Test func replaceAbortsWhenStampMoved() async throws {
        let f = dir.file("b.txt")
        try "one".write(to: f, atomically: true, encoding: .utf8)
        let expected = await fs.stamp(f)
        try "changed elsewhere".write(to: f, atomically: true, encoding: .utf8)
        let outcome = try await fs.replaceAtomically(Data("mine".utf8), at: f, unlessMovedFrom: expected)
        guard case .moved(let current) = outcome else { Issue.record("expected moved"); return }
        #expect(current != expected)
        #expect(try String(contentsOf: f, encoding: .utf8) == "changed elsewhere")
    }

    @Test func replaceWritesWhenStampMatches() async throws {
        let f = dir.file("c.txt")
        try "one".write(to: f, atomically: true, encoding: .utf8)
        let expected = await fs.stamp(f)
        let outcome = try await fs.replaceAtomically(Data("three!".utf8), at: f, unlessMovedFrom: expected)
        guard case .wrote(let stamp) = outcome else { Issue.record("expected wrote"); return }
        #expect(stamp.size == 6)
    }

    /// A regular file whose non-blocking open is refused (EAGAIN: a lock or lease conflict, some network file systems) still
    /// opens, blocking, as it did before the fifo guard. A fifo is never opened that way.
    @Test func readForEditingFallsBackToABlockingOpenOnEAGAIN() async throws {
        let f = dir.file("leased.txt")
        try "hello\n".write(to: f, atomically: true, encoding: .utf8)
        let fifo = dir.file("leased-fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        // A symlink to the regular file is a regular file too; one to the fifo is not.
        let link = dir.file("leased-link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f)
        let fifoLink = dir.file("leased-fifo-link")
        try FileManager.default.createSymbolicLink(at: fifoLink, withDestinationURL: fifo)
        let refused = PathLog()
        LocalFileSystem.testOpenHook = { path, flags in
            // Only this test's paths; every other open goes to open(2).
            guard [f.path, fifo.path, link.path, fifoLink.path].contains(path), flags & O_NONBLOCK != 0 else { return nil }
            refused.add(path)
            errno = EAGAIN
            return -1
        }
        defer { LocalFileSystem.testOpenHook = nil }
        guard case .text(let bytes, _, false) = LocalFileSystem.readForEditingSync(f, limit: 1024) else {
            Issue.record("expected text"); return
        }
        #expect(bytes == Array("hello\n".utf8))
        guard case .unreadable = LocalFileSystem.readForEditingSync(fifo, limit: 1024) else {
            Issue.record("a fifo is not opened blocking"); return
        }
        guard case .text(let viaLink, _, false) = LocalFileSystem.readForEditingSync(link, limit: 1024) else {
            Issue.record("a symlinked regular file opens blocking too"); return
        }
        #expect(viaLink == Array("hello\n".utf8))
        guard case .unreadable = LocalFileSystem.readForEditingSync(fifoLink, limit: 1024) else {
            Issue.record("a symlinked fifo is not opened blocking"); return
        }
        #expect(refused.all == [f.path, fifo.path, link.path, fifoLink.path])
    }

    @Test func readForEditingRejectsBinary() async throws {
        let f = dir.file("bin")
        try Data([0x41, 0x00, 0x42]).write(to: f)
        guard case .binary = await fs.readForEditing(f, limit: 1024) else { Issue.record("expected binary"); return }
    }

    @Test func readForEditingTruncatesAtLimit() async throws {
        let f = dir.file("big.txt")
        try String(repeating: "é", count: 10).write(to: f, atomically: true, encoding: .utf8)   // 20 bytes
        guard case .text(let bytes, _, let truncated) = await fs.readForEditing(f, limit: 5) else { Issue.record("expected text"); return }
        #expect(truncated)
        #expect(bytes.count == 4)                                   // cut back off the half scalar
        #expect(String(validatingUTF8: bytes.map { CChar(bitPattern: $0) } + [0]) == "éé")
    }

    @Test func gitRunsWithReadOnlyLocks() async throws {
        let repo = try makeRepo(files: ["a.txt": "x"])
        try git(repo, "config", "user.name", "t")
        let run = await LocalHost().processes.git(["config", "--get", "user.name"], in: repo, stdin: nil, readOnly: true,
                                                 terminateAfter: 10, killAfter: 12)
        #expect(run.status == 0)
        #expect(String(decoding: run.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "t")
    }

    @Test func locateFindsShOnPATH() async {
        let url = await LocalHost().processes.locate("sh", override: nil, extraDirectories: [])
        #expect(url != nil)
    }

    @Test func replaceThroughSymlinkKeepsTheLinkAndTheTargetMode() async throws {
        let target = dir.file("real.sh"), link = dir.file("link.sh")
        try "old".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        _ = try await fs.replaceAtomically(Data("new".utf8), at: link, unlessMovedFrom: await fs.stamp(link))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8) == "new")
        #expect(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int == 0o750)
    }

    @Test func replaceAbortsWhenTheFileMovesBeforeTheRename() throws {
        let f = dir.file("race.txt")
        try "one".write(to: f, atomically: true, encoding: .utf8)
        let expected = FileStamp.read(f.path)
        let outcome = try LocalFileSystem().replaceChecked(Data("mine".utf8), at: f, unlessMovedFrom: expected) {
            try? "theirs, landed while the temp file was written".write(to: f, atomically: true, encoding: .utf8)
        }
        guard case .moved = outcome else { Issue.record("expected moved"); return }
        #expect(try String(contentsOf: f, encoding: .utf8) == "theirs, landed while the temp file was written")
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.url.path).filter { $0.hasPrefix(".alloy-save-") }
        #expect(left.isEmpty)
    }

    // MARK: Processes

    private let sh = URL(fileURLWithPath: "/bin/sh")

    @Test func runReturnsOutputOnNormalExit() async {
        let r = await LocalHost().processes.run(sh, ["-c", "echo out; echo err >&2; exit 3"], cwd: dir.url, stdin: nil,
                                               environment: nil, terminateAfter: 10, killAfter: 12)
        #expect(r.status == 3 && !r.timedOut)
        #expect(String(decoding: r.stdout, as: UTF8.self) == "out\n")
        #expect(String(decoding: r.stderr, as: UTF8.self) == "err\n")
    }

    @Test func runTimesOutWithTimedOutSet() async {
        let started = Date()
        let r = await LocalHost().processes.run(URL(fileURLWithPath: "/bin/sleep"), ["30"], cwd: dir.url, stdin: nil,
                                               environment: nil, terminateAfter: 0.3, killAfter: 5)
        #expect(r.timedOut)
        #expect(Date().timeIntervalSince(started) < 4)
    }

    @Test func runKeepsOutputWhenGrandchildHoldsPipe() async {
        let started = Date()
        let r = await LocalHost().processes.run(sh, ["-c", "echo hi; sleep 5 &"], cwd: dir.url, stdin: nil,
                                               environment: nil, terminateAfter: 10, killAfter: 12)
        #expect(String(decoding: r.stdout, as: UTF8.self) == "hi\n")
        #expect(Date().timeIntervalSince(started) < 4)
    }

    @Test func runCapsStderr() async {
        let r = await LocalHost().processes.run(sh, ["-c", "head -c 300000 /dev/zero >&2"], cwd: dir.url, stdin: nil,
                                               environment: nil, terminateAfter: 10, killAfter: 12)
        #expect(r.stderr.count == 64 * 1024)
    }

    // MARK: Workspace defaults

    @Test func localLocateKeepsTheFullTriedList() async {
        let locate = Workspace.hostLocate(LocalHost())
        do {
            _ = try await locate("/nonexistent/claude-override")
        } catch let e as ClaudeNotFound {
            #expect(e.tried.first == "/nonexistent/claude-override")
            #expect(e.tried.contains("/opt/homebrew/bin/claude") && e.tried.contains("/usr/local/bin/claude"))
            #expect(e.tried.contains { $0.hasSuffix("/.local/bin/claude") })
        } catch { Issue.record("unexpected \(error)") }
        // A machine with claude installed finds it instead; either way the default did not throw something else.
    }
}

/// Paths recorded from any thread.
private final class PathLog: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    var all: [String] { lock.withLock { paths } }
    func add(_ path: String) { lock.withLock { paths.append(path) } }
}
