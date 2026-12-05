@testable import AlloyCore
import Foundation
import Testing

@Suite struct ProcessWaitTests {
    @Test func processWaitIsBoundedForAStuckChild() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        let started = Date()
        let exited = p.waitUntilExit(timeout: 0.3)
        #expect(!exited)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(!p.isRunning, "the stuck child was not ended")
    }

    @Test func processWaitReturnsTheStatusOfANormalExit() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "exit 3"]
        try p.run()
        #expect(p.waitUntilExit(timeout: 10))
        #expect(p.terminationStatus == 3)
    }
}
