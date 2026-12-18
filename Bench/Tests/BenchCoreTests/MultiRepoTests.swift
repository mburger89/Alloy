import Testing
import Foundation
@testable import BenchCore
@testable import BenchDrivers
@testable import BenchScenarios

@Suite struct MultiRepoTests {
    private var small: String { Corpus.default.small }

    @Test func stagesNRepoFoldersWithCorpusCopyAndGitEntry() throws {
        let set = try RepoSet.stage(count: 5, corpusFile: small)
        defer { set.remove() }
        #expect(set.repos.count == 5)
        #expect(set.repos.map { ($0 as NSString).lastPathComponent } == (1...5).map { "repo-\($0)" })
        for repo in set.repos {
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: repo, isDirectory: &isDir) && isDir.boolValue)
            #expect(FileManager.default.fileExists(atPath: repo + "/.git/HEAD"))
            #expect(try Data(contentsOf: URL(fileURLWithPath: repo + "/small.rs")) == Data(contentsOf: URL(fileURLWithPath: small)))
        }
    }

    @Test func settingsListReposInOrderAndShowTheFirst() throws {
        let set = try RepoSet.stage(count: 3, corpusFile: small)
        defer { set.remove() }
        let object = try #require(try JSONSerialization.jsonObject(with: Data(set.settingsJSON.utf8)) as? [String: Any])
        #expect(object["openProjects"] as? [String] == set.repos)
        #expect(object["lastProjectPath"] as? String == set.repos[0])
        #expect(Set(object.keys) == ["openProjects", "lastProjectPath"])
    }

    @Test func configuredAppLaunchesWithoutArgumentsAndSeedsSettings() throws {
        let set = try RepoSet.stage(count: 2, corpusFile: small)
        defer { set.remove() }
        let app = set.configure(.alloy(buildDir: "/tmp/alloy"))
        #expect(Launcher.arguments(for: app, file: nil, userDataDir: "/tmp/data").isEmpty)
        #expect(app.seededFiles["Alloy/settings.json"] == set.settingsJSON)
        // The seeded file lands where Alloy reads it: <ALLOY_DATA_DIR>/Alloy/settings.json.
        let dir = NSTemporaryDirectory() + "bench-seed-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try Launcher.seed(app.seededFiles, into: dir)
        #expect(try String(contentsOfFile: dir + "/Alloy/settings.json", encoding: .utf8) == set.settingsJSON)
    }

    @Test func removeDeletesTheTemporaryDirectory() throws {
        let set = try RepoSet.stage(count: 2, corpusFile: small)
        #expect(FileManager.default.fileExists(atPath: set.directory))
        set.remove()
        #expect(!FileManager.default.fileExists(atPath: set.directory))
    }

    @Test func severalReposAreAlloyOnly() {
        #expect(RepoSet.unsupported(repos: 5, app: .zed) != nil)
        #expect(RepoSet.unsupported(repos: 1, app: .zed) == nil)
        #expect(RepoSet.unsupported(repos: 5, app: .alloy(buildDir: "/tmp/alloy")) == nil)
        #expect(RepoSet.unsupported(repos: nil, app: .zed) == nil)
    }

    @Test func noFlagKeepsTheSingleFileLaunchAndAnExplicitCountEvenOneRestoresTheSet() {
        let alloy = TargetApp.alloy(buildDir: "/tmp/alloy")
        #expect(RepoSet.count(for: nil, app: alloy) == nil, "no --repos: the old single-file launch")
        #expect(RepoSet.count(for: 1, app: alloy) == 1, "--repos 1 runs through the RepoSet path like 5 does")
        #expect(RepoSet.count(for: 5, app: alloy) == 5)
        #expect(RepoSet.count(for: 1, app: .zed) == nil, "other apps have no repo set: their launch is unchanged")
        #expect(IdleCPUScenario().repos == nil && StartupScenario().repos == nil && TypingLatencyScenario().repos == nil)
        #expect(IdleCPUScenario.childNotes([0], [0], repos: nil)[0].contains("1 repo(s)"))
    }

    @Test func switchLatencyIsTheFirstChangeAfterThePost() {
        let ms1: UInt64 = DisplayScan.ticks(ms: 1)
        let post: UInt64 = 1_000_000
        let changes = [post - ms1, post + 40 * ms1, post + 90 * ms1]
        let v = RepoSwitchScenario.latency(post: post, changes: changes, limitTicks: DisplayScan.ticks(ms: 1500))
        #expect(abs((v ?? 0) - 40) < 1)
        #expect(RepoSwitchScenario.latency(post: post, changes: [post - ms1], limitTicks: DisplayScan.ticks(ms: 1500)) == nil)
    }

    @Test func idleChildNotesNameCountsPerRun() {
        let notes = IdleCPUScenario.childNotes([0, 1, 0], [0, 1, 0], repos: 5)
        #expect(notes.count == 1 && notes[0].contains("direct children [0, 1, 0]") && notes[0].contains("5 repo"))
        #expect(IdleCPUScenario.childNotes([], [], repos: 1).isEmpty)
    }
}
