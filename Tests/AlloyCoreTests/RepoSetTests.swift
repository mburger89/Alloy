@testable import AlloyCore
import Foundation
import Testing

struct RepoSetTests {
    private func set(_ s: AlloySettings, gone: Set<String> = []) -> (projects: [String], current: String)? {
        ProjectChoice.launchRepoSet(settings: s, isDirectory: { !gone.contains($0) }, home: "/home/me/.home", cwd: "/", resolveSymlinks: { $0 })
    }

    @Test func launchRepoSetKeepsOrderDropsMissingAndDuplicates() {
        var s = AlloySettings(lastProjectPath: "/home/me/b")
        s.openProjects = ["/home/me/a", "/home/me/gone", "/home/me/b", "/home/me/a"]
        let result = set(s, gone: ["/home/me/gone"])
        #expect(result?.projects == ["/home/me/a", "/home/me/b"])
        #expect(result?.current == "/home/me/b")
    }

    @Test func oldSettingsReadAsOneRepo() {
        let s = AlloySettings(lastProjectPath: "/home/me/a")
        #expect(s.openProjects == nil)
        #expect(set(s)?.projects == ["/home/me/a"])
        #expect(set(s)?.current == "/home/me/a")
    }

    @Test func currentMissingFromListIsAppended() {
        var s = AlloySettings(lastProjectPath: "/home/me/c")
        s.openProjects = ["/home/me/a"]
        #expect(set(s)?.projects == ["/home/me/a", "/home/me/c"])
    }

    @Test func aMissingCurrentFolderOpensTheOtherSavedOnes() {
        var s = AlloySettings(lastProjectPath: "/home/me/b")
        s.openProjects = ["/home/me/a", "/home/me/b", "/home/me/c"]
        let result = set(s, gone: ["/home/me/b"])
        #expect(result?.projects == ["/home/me/a", "/home/me/c"])
        #expect(result?.current == "/home/me/a")
        // The same through the resolver the launch uses: it opens, it does not ask.
        let choice = ProjectChoice.resolveDetailed(arguments: [], settings: s, isDirectory: { $0 != "/home/me/b" }, home: "/home/me/.home",
                                                   cwd: "/", resolveSymlinks: { $0 }, fileExists: { _ in true })
        #expect(choice.choice == .open(root: URL(fileURLWithPath: "/home/me/a"), file: nil))
    }

    @Test func nothingSurvivingAsksTheUser() {
        var s = AlloySettings(lastProjectPath: "/home/me/b")
        s.openProjects = ["/home/me/a", "/home/me/b"]
        #expect(set(s, gone: ["/home/me/a", "/home/me/b"]) == nil)
        let choice = ProjectChoice.resolveDetailed(arguments: [], settings: s, isDirectory: { _ in false }, home: "/home/me/.home",
                                                   cwd: "/", resolveSymlinks: { $0 }, fileExists: { _ in false })
        #expect(choice.choice == .askUser)
        #expect(set(AlloySettings()) == nil)
    }

    @Test func openProjectsRoundTripsThroughJSON() throws {
        var s = AlloySettings()
        s.openProjects = ["/home/me/a", "/home/me/b"]
        let back = try JSONDecoder().decode(AlloySettings.self, from: JSONEncoder().encode(s))
        #expect(back.openProjects == ["/home/me/a", "/home/me/b"])
        let old = try JSONDecoder().decode(AlloySettings.self, from: Data("{}".utf8))
        #expect(old.openProjects == nil)
    }
}
