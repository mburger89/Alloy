import ArgumentParser
import Foundation
import BenchCore
import BenchDrivers
import BenchScenarios

struct RepoSwitchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "repo-switch",
        abstract: "Alloy only: time from the Next Repo shortcut to the first changed frame, cold (first switch) and warm.")

    @Option(help: "Alloy repo root (binary at <dir>/.build/release/Alloy)") var alloyBuild: String
    @Option(help: "Launches (each yields one cold sample and several warm ones)") var runs: Int = 5
    @Option(help: "Output directory for the JSON result (default: Bench/results of the enclosing repo)") var out: String?

    func run() async throws {
        let app = TargetApp.alloy(buildDir: alloyBuild)
        if let fail = Preflight.check(apps: [app]) {
            FileHandle.standardError.write(Data((fail.message + "\n").utf8))
            throw ExitCode(fail.code)
        }
        SignalGuard.install()
        let results = await RepoSwitchScenario().run(app, corpus: .default, runs: runs)
        let dir = out ?? BenchPaths.defaultDirectory("results", cwd: FileManager.default.currentDirectoryPath)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let stamp = Int(Date().timeIntervalSince1970)
        let file = dir + "/repo-switch-\(stamp).json"
        try enc.encode(results).write(to: URL(fileURLWithPath: file))
        for key in results.keys.sorted() {
            switch results[key]! {
            case .measured(let s, _, let notes, let failures):
                print(String(format: "%@: median %.1f ms, p95 %.1f ms, min %.1f, max %.1f (n=%d)", key, s.median, s.p95, s.min, s.max, s.count))
                for n in notes + failures { print("  - \(n)") }
            case .notApplicable(let why), .notMeasured(let why): print("\(key): \(why)")
            }
        }
        print("wrote \(file)")
    }
}
