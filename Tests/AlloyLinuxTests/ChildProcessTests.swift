#if os(Linux)
import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

/// `ChildProcess`, the `posix_spawn` replacement for `Process` that keeps the daemon free of Foundation's immortal process thread.
@Suite struct ChildProcessTests {
    /// Runs `body` on a child and waits for the termination handler.
    static func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil, cwd: String? = nil,
                    stdin: Data? = nil) throws -> (status: Int32, reason: Process.TerminationReason, out: Data) {
        let p = ChildProcess()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        p.environment = environment
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let out = Pipe(), inPipe = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        try withDefaultSignalMask { try p.run() }
        if let stdin {
            try inPipe.fileHandleForWriting.write(contentsOf: stdin)
            try inPipe.fileHandleForWriting.close()  // the child must see EOF: its copy of this end was closed at spawn
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()  // EOF: the parent's copy of the write end was closed at spawn
        #expect(done.wait(timeout: .now() + 10) == .success, "no termination callback")
        #expect(!p.isRunning)
        return (p.terminationStatus, p.terminationReason, data)
    }

    @Test func outputAndExitCode() throws {
        let r = try Self.run("/bin/sh", ["-c", "echo hi; exit 3"])
        #expect(String(decoding: r.out, as: UTF8.self) == "hi\n")
        #expect(r.status == 3)
        #expect(r.reason == .exit)
    }

    @Test func diedFromASignal() throws {
        let r = try Self.run("/bin/sh", ["-c", "kill -9 $$"])
        #expect(r.status == SIGKILL)
        #expect(r.reason == .uncaughtSignal)
    }

    @Test func environmentAndDirectory() throws {
        let r = try Self.run("/bin/sh", ["-c", "echo $ALLOY_CHILD_TEST; pwd"], environment: ["ALLOY_CHILD_TEST": "yes", "PATH": "/usr/bin:/bin"], cwd: "/usr")
        #expect(String(decoding: r.out, as: UTF8.self) == "yes\n/usr\n")
    }

    @Test func stdinReachesTheChildAndEndsWithEOF() throws {
        let r = try Self.run("/bin/cat", [], stdin: Data("through\n".utf8))
        #expect(String(decoding: r.out, as: UTF8.self) == "through\n")
        #expect(r.status == 0)
    }

    /// The child starts with nothing blocked, whatever the thread that spawned it had blocked, and SIGPIPE at its default even
    /// though the daemon ignores it.
    @Test func childStartsWithAnEmptySignalMaskAndDefaultSIGPIPE() throws {
        var blocked = sigset_t(), old = sigset_t()
        sigfillset(&blocked)
        pthread_sigmask(SIG_SETMASK, &blocked, &old)
        let previousPipe = signal(SIGPIPE, SIG_IGN)
        defer { pthread_sigmask(SIG_SETMASK, &old, nil); signal(SIGPIPE, previousPipe) }
        let r = try Self.run("/bin/sh", ["-c", "grep -E '^(SigBlk|SigIgn):' /proc/self/status"])
        let text = String(decoding: r.out, as: UTF8.self)
        #expect(text.contains("SigBlk:\t0000000000000000"), "\(text)")
        // SIGPIPE is signal 13: bit 12 of the ignored mask (0x1000).
        let ignored = text.split(separator: "\n").first { $0.hasPrefix("SigIgn:") }.flatMap { UInt64($0.split(separator: "\t").last ?? "", radix: 16) } ?? 0
        #expect(ignored & 0x1000 == 0, "SIGPIPE ignored in the child: \(text)")
    }

    @Test func terminateEndsARunningChild() throws {
        let p = ChildProcess()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        try withDefaultSignalMask { try p.run() }
        #expect(p.isRunning)
        p.terminate()
        #expect(done.wait(timeout: .now() + 10) == .success)
        #expect(p.terminationReason == .uncaughtSignal && p.terminationStatus == SIGTERM)
        #expect(!p.isRunning)
    }

    @Test func waitUntilExitTimesOutAndKills() throws {
        let p = ChildProcess()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try withDefaultSignalMask { try p.run() }
        #expect(p.waitUntilExit(timeout: 0.2) == false)
        #expect(!p.isRunning)
    }

    @Test func missingExecutableThrows() {
        let p = ChildProcess()
        p.executableURL = URL(fileURLWithPath: "/nonexistent/alloy-nothing")
        #expect(throws: (any Error).self) { try p.run() }
        #expect(!p.isRunning)
    }

    /// Running children leaves no descriptor behind: the pipes, the pidfd and the parent's copies of the child's ends are all closed.
    @Test func manyRunsLeaveNoDescriptorsBehind() throws {
        func openDescriptors() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").count) ?? -1 }
        _ = try Self.run("/bin/true", [])
        let before = openDescriptors()
        for _ in 0..<40 { _ = try Self.run("/bin/true", []) }
        Thread.sleep(forTimeInterval: 0.3)
        #expect(openDescriptors() <= before + 2, "descriptors \(before) -> \(openDescriptors())")
    }

    /// Foundation's `Pipe` descriptors are not close-on-exec, so a child must not inherit the ones other code holds open.
    @Test func childSeesOnlyItsOwnStdio() throws {
        let other = Pipe(), another = Pipe()
        defer { try? other.fileHandleForReading.close(); try? other.fileHandleForWriting.close()
                try? another.fileHandleForReading.close(); try? another.fileHandleForWriting.close() }
        let r = try Self.run("/bin/sh", ["-c", "ls /proc/$$/fd"])
        let fds = String(decoding: r.out, as: UTF8.self).split(separator: "\n").map(String.init).sorted()
        #expect(fds == ["0", "1", "2"], "the child holds \(fds)")
    }

    /// A long-lived child must not hold another run's pipe open: a run whose child exits at once sees EOF at once.
    @Test func exitingChildGivesEOFWhileAnotherChildLives() throws {
        let pipe = Pipe()
        let sleeper = ChildProcess()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try withDefaultSignalMask { try sleeper.run() }
        defer { sleeper.terminate(); _ = sleeper.waitUntilExit(timeout: 5) }
        let quick = ChildProcess()
        quick.executableURL = URL(fileURLWithPath: "/bin/echo")
        quick.arguments = ["hi"]
        quick.standardOutput = pipe
        quick.standardError = FileHandle.nullDevice
        quick.standardInput = FileHandle.nullDevice
        try withDefaultSignalMask { try quick.run() }
        let got = DispatchSemaphore(value: 0)
        let box = OutputBox()
        let reader = Thread { box.data = pipe.fileHandleForReading.readDataToEndOfFile(); got.signal() }
        reader.start()
        let finished = got.wait(timeout: .now() + 5) == .success
        if !finished { sleeper.terminate(); _ = sleeper.waitUntilExit(timeout: 5); _ = got.wait(timeout: .now() + 5) }
        #expect(finished, "the read waited for the other child to end")
        #expect(String(decoding: box.data, as: UTF8.self) == "hi\n")
    }
    final class OutputBox: @unchecked Sendable { var data = Data() }
}
#endif
