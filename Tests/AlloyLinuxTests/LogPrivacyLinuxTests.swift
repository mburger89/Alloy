#if os(Linux)
@testable import AlloyCore
import Foundation
import Testing

/// On Linux the logger writes one line to stderr (the journal, under systemd). A `.private` interpolation must not reach it.
@Suite struct LogPrivacyLinuxTests {
    @Test func privateInterpolationIsRedactedInTheLineWritten() {
        let logger = AlloyLogger(subsystem: "dev.alloy", category: "host")
        let path = "/home/me/secret/file.txt"
        let line = logger.line("error", "could not record \(path, privacy: .private): \(String(describing: CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: path])), privacy: .private)")
        #expect(line == "alloy[host] error: could not record <private>: <private>\n")
        #expect(!line.contains("secret"))
    }

    @Test func publicAndAutoInterpolationsShowTheirValueExceptStrings() {
        let logger = AlloyLogger(subsystem: "dev.alloy", category: "host")
        let name = "a-name"
        #expect(logger.line("notice", "pid \(42, privacy: .public) name \(name, privacy: .public)") == "alloy[host] notice: pid 42 name a-name\n")
        // os.Logger's default: a String is private, a number is shown.
        #expect(logger.line("notice", "pid \(42) name \(name)") == "alloy[host] notice: pid 42 name <private>\n")
        // `.private` hides a number as well.
        #expect(logger.line("notice", "pid \(42, privacy: .private)") == "alloy[host] notice: pid <private>\n")
    }

    /// A Foundation error carries the path it failed on (`NSFilePath`), so an error's description is never `.public` in the host.
    @Test func noHostLogInterpolatesAnErrorAsPublic() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AlloyHost", isDirectory: true)
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        var scanned = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            scanned += 1
            for (number, line) in try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.contains("String(describing: error), privacy: .public") {
                offenders.append("\(file.lastPathComponent):\(number + 1)")
            }
        }
        #expect(scanned > 10, "Sources/AlloyHost not found from \(#filePath)")
        #expect(offenders.isEmpty, "an error's description is logged as .public at \(offenders)")
    }
}
#endif
