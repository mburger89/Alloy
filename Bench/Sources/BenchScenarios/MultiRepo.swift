import Foundation
import BenchCore

/// N throwaway repos for a multi-repo Alloy window: folders `repo-1` ... `repo-N` in one fresh temporary directory, each
/// holding a copy of the corpus file and an empty git entry (`.git/HEAD`), plus the `settings.json` that makes Alloy
/// restore all of them with the first one shown.
struct RepoSet: Sendable {
    /// The temporary directory holding every repo; removed by `remove()`.
    let directory: String
    /// Repo folders in sidebar order (symlinks resolved, as Alloy sees them).
    let repos: [String]

    static func stage(count: Int, corpusFile: String) throws -> RepoSet {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSTemporaryDirectory() + "bench-repos-\(getpid())-\(UUID().uuidString)").resolvingSymlinksInPath()
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        var repos: [String] = []
        do {
            for i in 1...max(count, 1) {
                let repo = base.appendingPathComponent("repo-\(i)")
                try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
                try Data("ref: refs/heads/main\n".utf8).write(to: repo.appendingPathComponent(".git/HEAD"))
                try fm.copyItem(atPath: corpusFile, toPath: repo.appendingPathComponent((corpusFile as NSString).lastPathComponent).path)
                repos.append(repo.path)
            }
        } catch { try? fm.removeItem(at: base); throw error }
        return RepoSet(directory: base.path, repos: repos)
    }

    func remove() { try? FileManager.default.removeItem(atPath: directory) }

    /// Minimal `AlloySettings` JSON: every other key is optional for Alloy's decoder and falls back to its default.
    var settingsJSON: String {
        let object: [String: Any] = ["openProjects": repos, "lastProjectPath": repos[0]]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// The app launched with no argument (so Alloy restores the saved set) and with the settings seeded into the per-run data folder.
    func configure(_ app: TargetApp) -> TargetApp {
        var a = app
        a.launchArguments = { _ in [] }
        a.seededFiles["Alloy/settings.json"] = settingsJSON
        return a
    }

    /// Why a repo count cannot be measured for `app`; nil when fine. No count (nil) and a count of 1 are fine for any app.
    static func unsupported(repos: Int?, app: TargetApp) -> String? {
        (repos ?? 1) > 1 && app.id != "alloy" ? "n/a: only Alloy has several repos in one window" : nil
    }

    /// The repo count that applies to `app`: an explicit count (1 included) means the restored-set launch for Alloy; every other
    /// app keeps its single-file launch (it has no repo set to restore).
    static func count(for repos: Int?, app: TargetApp) -> Int? { app.id == "alloy" ? repos : nil }
}
