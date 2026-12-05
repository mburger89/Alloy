import Foundation
import Testing
@testable import AlloyCore

@Suite struct HostPathURLTests {
    /// An existing directory: `URL(fileURLWithPath:)` would add a trailing slash after a stat; `hostPath` follows the hint only.
    @Test func hostPathNeverStats() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostpath-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(URL(fileURLWithPath: dir.path).hasDirectoryPath)
        #expect(!URL.hostPath(dir.path).hasDirectoryPath)
        #expect(URL.hostPath(dir.path, isDirectory: true).hasDirectoryPath)
        #expect(URL.hostPath(dir.path).path == dir.path)
    }

    @Test func missingPathKeepsHint() {
        #expect(!URL.hostPath("/srv/proj/a.txt").hasDirectoryPath)
        #expect(URL.hostPath("/srv/proj/a", isDirectory: true).hasDirectoryPath)
        #expect(URL.hostPath("/srv/proj/a", isDirectory: true).path == "/srv/proj/a")
    }

    @Test func appendingNeverStats() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostpath-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = URL.hostPath(dir.path, isDirectory: true)
        #expect(!base.appendingHostPath("sub").hasDirectoryPath)
        #expect(base.appendingHostPath("sub", isDirectory: true).hasDirectoryPath)
        #expect(base.appendingHostPath("a/b.txt").path == dir.path + "/a/b.txt")
    }
}
