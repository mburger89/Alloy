@testable import AlloyCore
import AlloyTestSupport
import Darwin
import Foundation
import Testing

@Suite(.serialized) struct GitProcessTests {
    private func repo() throws -> URL { try makeRepo(files: ["a.txt": "one\n"]) }

    @Test func exitStatusAndStderrAreReturned() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(at: root) }
        let r = await GitProcess.run(["rev-parse", "--verify", "nope"], in: root, readOnly: true)
        #expect(r.status != 0)
        #expect(!r.stderr.isEmpty)
        #expect(!r.timedOut)
    }

    @Test func stdinIsWrittenThenClosed() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(at: root) }
        let r = await GitProcess.run(["hash-object", "--stdin"], in: root, stdin: Data("abc".utf8), readOnly: true)
        #expect(r.status == 0)
        #expect(String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "f2ba8f84ab5c1bce84a7b441cb1959cfc7093b7f")
    }

    @Test func stdinWriteToExitedGitDoesNotRaiseSigpipe() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(at: root) }
        let big = Data(repeating: 0x61, count: 1_000_000)
        let r = await GitProcess.run(["-c", "alias.x=!true", "x"], in: root, stdin: big, readOnly: true)
        #expect(r.status == 0)
    }

    /// Open descriptors of this process.
    private static func openFDCount() -> Int {
        let bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        return bytes <= 0 ? -1 : Int(bytes) / MemoryLayout<proc_fdinfo>.size
    }

    /// The terminate/kill timers must not keep a finished run's process and pipes alive until they fire.
    @Test func manyRunsWithLongTimeoutsReleaseFDs() async throws {
        let dir = TempDir("alloy-fdrelease")
        let before = Self.openFDCount()
        for _ in 0..<50 {
            let r = await ProcessRunner.run(URL(fileURLWithPath: "/bin/echo"), ["hi"], cwd: dir.url, environment: nil, stdin: nil,
                                            terminateAfter: 600, killAfter: 610)
            #expect(r.status == 0)
        }
        let after = Self.openFDCount()
        #expect(before > 0)
        #expect(after <= before + 2, "fds grew from \(before) to \(after)")
    }

    /// A child that ends before the run has finished starting up must still release its process and pipes.
    @Test func instantChildrenReleaseFDs() async throws {
        let dir = TempDir("alloy-fdrelease-fast")
        let before = Self.openFDCount()
        for _ in 0..<500 {
            _ = await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/true"), [], cwd: dir.url, environment: nil, stdin: nil,
                                        terminateAfter: 600, killAfter: 610)
        }
        let after = Self.openFDCount()
        #expect(after <= before + 2, "fds grew from \(before) to \(after)")
    }

    /// Even when the start-up is held up (the hook runs between creating the run and starting the child), nothing leaks.
    @Test func slowStartUpStillReleasesFDs() async throws {
        let dir = TempDir("alloy-fdrelease-slow")
        ProcessRunner.testHookBeforeRun = { usleep(2000) }
        defer { ProcessRunner.testHookBeforeRun = nil }
        let before = Self.openFDCount()
        for _ in 0..<50 {
            _ = await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/true"), [], cwd: dir.url, environment: nil, stdin: nil,
                                        terminateAfter: 600, killAfter: 610)
        }
        #expect(Self.openFDCount() <= before + 2)
    }

    @Test func hungProcessIsKilled() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(at: root) }
        let start = Date()
        let r = await GitProcess.run(["-c", "alias.x=!sleep 30", "x"], in: root, readOnly: true, terminateAfter: 0.2, killAfter: 0.5)
        #expect(r.timedOut)
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func readOnlyControlsOptionalLocks() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(at: root) }
        let ro = await GitProcess.run(["-c", "alias.e=!env", "e"], in: root, readOnly: true)
        let rw = await GitProcess.run(["-c", "alias.e=!env", "e"], in: root, readOnly: false)
        let roEnv = String(decoding: ro.stdout, as: UTF8.self), rwEnv = String(decoding: rw.stdout, as: UTF8.self)
        #expect(roEnv.contains("GIT_OPTIONAL_LOCKS=0"))
        #expect(!rwEnv.contains("GIT_OPTIONAL_LOCKS"))
        for env in [roEnv, rwEnv] {
            #expect(env.contains("GIT_TERMINAL_PROMPT=0"))
            #expect(env.contains("GIT_LITERAL_PATHSPECS=1"))
        }
    }

    @Test func stderrIsCapped() async throws {
        let root = try repo(); defer { try? FileManager.default.removeItem(at: root) }
        let r = await GitProcess.run(["-c", "alias.e=!head -c 200000 /dev/zero | tr '\\0' x >&2", "e"], in: root, readOnly: true)
        #expect(r.stderr.count == GitProcess.stderrCap)
    }
}
