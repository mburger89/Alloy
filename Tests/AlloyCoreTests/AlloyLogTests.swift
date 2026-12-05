import Foundation
import OSLog
import Testing
@testable import AlloyCore

@Suite(.serialized) struct AlloyLogTests {
    @Test func everyCategoryHasALogger() async throws {
        #expect(AlloyLog.subsystem == "dev.alloy")
        #expect(Set(AlloyLog.Category.allCases.map(\.rawValue))
                == ["app", "remote", "ssh", "host", "lsp", "plugins", "agents", "terminal", "git", "store", "update"])
        let token = "cat-\(UUID().uuidString)"
        for category in AlloyLog.Category.allCases { AlloyLog.logger(category).notice("category \(category.rawValue, privacy: .public) \(token, privacy: .public)") }
        for category in AlloyLog.Category.allCases {
            let hit = try await entry(containing: token, category: category)
            #expect(hit != nil, "no entry for category \(category.rawValue)")
        }
    }

    /// Polls the process's own unified-log entries of `category` until one contains `token`, or the deadline passes.
    private func entry(containing token: String, category: AlloyLog.Category) async throws -> OSLogEntryLog? {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let predicate = NSPredicate(format: "subsystem == %@ AND category == %@", AlloyLog.subsystem, category.rawValue)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while true {
            let entries = try store.getEntries(at: store.position(timeIntervalSinceLatestBoot: 0), matching: predicate)
            if let hit = entries.compactMap({ $0 as? OSLogEntryLog }).first(where: { $0.composedMessage.contains(token) }) { return hit }
            if ContinuousClock.now >= deadline { return nil }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    @Test func loggerWritesToUnifiedLog() async throws {
        let token = "tok-\(UUID().uuidString)"
        AlloyLog.logger(.app).notice("probe \(token, privacy: .public)")
        let hit = try await entry(containing: token, category: .app)
        let found = try #require(hit, "the notice never reached the unified log")
        #expect(found.subsystem == "dev.alloy")
        #expect(found.category == "app")
        #expect(found.level == .notice)
    }

    /// Assumes the default logging profile: no private-data profile installed and no debugger attached. With either, the
    /// store shows private values in clear, so the test skips (records no failure) rather than asserting.
    @Test func gitLogNeverContainsThePath() async throws {
        let argvs = [["-C", "/home/x/secret proj", "status"], ["-c", "core.x=/p", "clone", "/p"], ["--git-dir=/g", "-C", "/r", "frobnicate"]]
        #expect(argvs.map(GitProcess.subcommand) == ["status", "clone", "other"])
        let start = Date().addingTimeInterval(-1)
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        for argv in argvs {
            GitProcess.noteOutcome(argv, GitResult(status: 0))
            GitProcess.noteOutcome(argv, GitResult(status: -1, timedOut: true))
        }
        let predicate = NSPredicate(format: "subsystem == %@ AND category == %@", AlloyLog.subsystem, "git")
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        var messages: [String] = []
        while ContinuousClock.now < deadline {
            messages = try store.getEntries(at: store.position(date: start), matching: predicate)
                .compactMap { ($0 as? OSLogEntryLog)?.composedMessage }.filter { $0.contains("timed out") }
            if messages.count >= argvs.count { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(messages.count >= argvs.count, "git log entries missing: \(messages)")
        for m in messages { #expect(!m.contains("/"), "path in log message: \(m)") }
    }

    @Test func privatePathsAreRedactedByDefault() async throws {
        let token = "tok-\(UUID().uuidString)"
        let secret = "/home/someone/secret-\(UUID().uuidString)/file.swift"
        AlloyLog.logger(.store).error("probe \(token, privacy: .public) at \(secret)")
        let found = try #require(try await entry(containing: token, category: .store), "the error never reached the unified log")
        if found.composedMessage.contains(secret) {
            // Private data is enabled here (profile or debugger): the redaction cannot be observed.
            return
        }
        #expect(found.composedMessage.contains("<private>"))
        #expect(found.level == .error)
    }
}

/// Static guard: nothing in `Sources` writes to stderr behind the logger's back. `print(`, `NSLog(`, `fputs(` and a
/// `FileHandle.standardError` write are accepted only on a line (or the line below a line) marked
/// `// stderr-ok: <reason>`, for output a user reads (a CLI) or an opt-in trace. The `AlloyFake*` test servers are
/// excluded; no module is allowlisted.
extension AlloyLogTests {
@Suite struct StderrGuard {
    static let patterns = [#"(?<![\w.])(Swift\.)?(print|debugPrint|dump)\("#, #"(?<![\w.])NSLog\("#, #"(?<![\w.])(Darwin\.)?(fputs|fprintf)\("#,
                           #"FileHandle\.standardError"#]
    /// Empty since Task L2: AlloyHost and AlloyRemote log through the logger like everything else.
    static let allowlistedPrefixes: [String] = []
    static let marker = "// stderr-ok:"

    static func hasMarker(_ line: String) -> Bool {
        guard let start = HostBoundaryGuardTests.commentStart(line) else { return false }
        return line[start...].hasPrefix(marker)
    }

    static func sourceFiles() throws -> [(rel: String, url: URL)] {
        let root = HostBoundaryGuardTests.sourcesRoot
        let modules = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
            .filter { !$0.hasPrefix("AlloyFake") && !$0.hasPrefix(".") }
        return modules.flatMap { HostBoundaryGuardTests.swiftFiles(in: $0) }
    }

    static func violations() throws -> [String] {
        let regexes = try patterns.map { try NSRegularExpression(pattern: $0) }
        var out: [String] = []
        for (rel, url) in try sourceFiles() where !allowlistedPrefixes.contains(where: rel.hasPrefix) {
            let lines = try HostBoundaryGuardTests.lines(url)
            for (i, line) in lines.enumerated() {
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                let code = HostBoundaryGuardTests.code(line)
                let range = NSRange(code.startIndex..., in: code)
                guard regexes.contains(where: { $0.firstMatch(in: code, range: range) != nil }) else { continue }
                if hasMarker(line) || (i > 0 && hasMarker(lines[i - 1])) { continue }
                out.append("\(rel):\(i + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        return out
    }

    @Test func noStrayStderrWrites() throws {
        let hits = try Self.violations()
        #expect(hits.isEmpty, Comment(rawValue: "Unmarked stderr writes (use AlloyLog, or mark `// stderr-ok: <why>`):\n"
                                      + hits.joined(separator: "\n")))
    }

    @Test func markersCarryAReason() throws {
        var bare: [String] = []
        for (rel, url) in try Self.sourceFiles() {
            for (i, line) in try HostBoundaryGuardTests.lines(url).enumerated() where Self.hasMarker(line) {
                let start = HostBoundaryGuardTests.commentStart(line)!
                if line[start...].dropFirst(Self.marker.count).trimmingCharacters(in: .whitespaces).count < 8 { bare.append("\(rel):\(i + 1)") }
            }
        }
        #expect(bare.isEmpty, Comment(rawValue: "stderr-ok markers without a reason: \(bare)"))
    }
}
}
