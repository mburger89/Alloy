@testable import AlloyCore
import Foundation
import Testing

@Suite struct LoginShellCacheTests {
    typealias Info = ClaudeLocator.LoginShellInfo
    final class Rig: @unchecked Sendable {
        var time = 0.0, runs = 0
        var outcomes: [LoginShellCache.Outcome] = []
        lazy var cache = LoginShellCache(now: { [weak self] in self?.time ?? 0 }, run: { [weak self] in
            guard let self else { return .failed }
            self.runs += 1
            return self.outcomes.isEmpty ? .failed : self.outcomes.removeFirst()
        })
    }
    static let path = Info(claude: nil, path: "/a:/b")
    static let full = Info(claude: "/x/claude", path: "/x:/a")

    @Test func aFailedRunIsRememberedFor60SecondsOnly() {
        let r = Rig(); r.outcomes = [.failed, .answered(Self.path)]
        #expect(r.cache.lookup(needClaude: false) == Info(claude: nil, path: nil))
        r.time = 59
        #expect(r.cache.lookup(needClaude: false) == Info(claude: nil, path: nil))
        #expect(r.cache.lookup(needClaude: true) == Info(claude: nil, path: nil))
        #expect(r.runs == 1)
        r.time = 61
        #expect(r.cache.lookup(needClaude: false) == Self.path)
        #expect(r.runs == 2)
        r.time = 100_000
        #expect(r.cache.lookup(needClaude: false) == Self.path)
        #expect(r.runs == 2)
    }

    @Test func aGoodResultIsNeverReplacedByAFailure() {
        let r = Rig(); r.outcomes = [.answered(Self.path), .failed, .answered(Self.full)]
        #expect(r.cache.lookup(needClaude: false) == Self.path)
        #expect(r.cache.lookup(needClaude: true) == Self.path)   // asked again, failed: the PATH stays
        #expect(r.runs == 2)
        r.time = 30
        #expect(r.cache.lookup(needClaude: true) == Self.path)   // inside the 60 s: not asked
        #expect(r.cache.lookup(needClaude: false) == Self.path)
        #expect(r.runs == 2)
        r.time = 61
        #expect(r.cache.lookup(needClaude: true) == Self.full)   // claude installed meanwhile
        #expect(r.runs == 3)
        r.time = 5000
        #expect(r.cache.lookup(needClaude: true) == Self.full)
        #expect(r.runs == 3)
    }

    @Test func aShellThatAnsweredWithoutClaudeKeepsItsPathAndIsAskedAgainForClaude() {
        let r = Rig(); r.outcomes = [.answered(Self.path), .answered(Self.path), .answered(Self.full)]
        for _ in 0..<5 { #expect(r.cache.lookup(needClaude: false) == Self.path) }
        #expect(r.runs == 1)
        #expect(r.cache.lookup(needClaude: true).claude == nil)   // missing
        #expect(r.cache.lookup(needClaude: true).claude == "/x/claude")   // installed later, found
        #expect(r.runs == 3)
        #expect(r.cache.lookup(needClaude: true).claude == "/x/claude")
        #expect(r.runs == 3)
    }

    @Test func aFirstClaudeLookupThatMissesRunsTheShellOnce() {
        let r = Rig(); r.outcomes = [.answered(Self.path)]
        #expect(r.cache.lookup(needClaude: true).claude == nil)
        #expect(r.runs == 1)
    }

    @Test func resetForgetsEverything() {
        let r = Rig(); r.outcomes = [.failed, .answered(Self.path)]
        _ = r.cache.lookup(needClaude: false)
        r.cache.reset()
        #expect(r.cache.lookup(needClaude: false) == Self.path)
    }

    @Test func anAnswerWithoutAPathIsAFailure() {
        func isFailed(_ o: LoginShellCache.Outcome) -> Bool { if case .failed = o { true } else { false } }
        #expect(isFailed(LoginShellCache.outcome(output: nil)))
        #expect(isFailed(LoginShellCache.outcome(output: "")))
        #expect(isFailed(LoginShellCache.outcome(output: "Welcome\n/usr/bin/claude\n")))   // a path-looking line is not the marker
        if case .answered(let info) = LoginShellCache.outcome(output: "banner\nALLOY_LOGIN_PATH=/usr/bin:/bin\n") {
            #expect(info == Info(claude: nil, path: "/usr/bin:/bin"))
        } else { Issue.record("a PATH without claude is an answer") }
    }
}
