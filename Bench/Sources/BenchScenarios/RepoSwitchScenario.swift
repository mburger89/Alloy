import CoreGraphics
import Foundation
import BenchCore
import BenchDrivers

/// Switching the shown repo of a two-repo Alloy window. The first switch makes the dormant repo live (cold); later
/// switches go between repos that are both live (warm). Each sample is the time from posting the Next Repo shortcut
/// (Option+Command+Down) to the first frame whose content differs from the previous frame (typing latency's rule).
///
/// The dormant repo is reached with the shortcut, not by clicking its sidebar header: the header id is
/// `repo-header-<UUID>` with a fresh UUID per launch, and nothing in the bench reads the accessibility tree.
/// Not a `Metric` (the published parity table has no such row); reported through `outcomes`.
public struct RepoSwitchScenario: Sendable {
    public static let coldKey = "firstSwitchMilliseconds"
    public static let warmKey = "warmSwitchMilliseconds"
    public var warmSwitches: Int
    public var settle: Duration
    public var windowTimeout: Duration
    public init(warmSwitches: Int = 4, settle: Duration = .seconds(1), windowTimeout: Duration = .seconds(30)) {
        self.warmSwitches = warmSwitches; self.settle = settle; self.windowTimeout = windowTimeout
    }

    /// Milliseconds from `post` to the first change at or after it, nil when none came before `limit` (ticks after the post).
    static func latency(post: UInt64, changes: [UInt64], limitTicks: UInt64) -> Double? {
        guard let c = changes.sorted().first(where: { $0 >= post && $0 < post &+ limitTicks }) else { return nil }
        return ms(c &- post)
    }

    /// One launch per run: the first switch is cold, `warmSwitches` more alternate between the two live repos.
    public func run(_ app: TargetApp, corpus: Corpus, runs: Int) async -> [String: Outcome] {
        if let why = RepoSet.unsupported(repos: 2, app: app) { return [Self.coldKey: .notApplicable(why), Self.warmKey: .notApplicable(why)] }
        var cold: [Double] = [], warm: [Double] = []
        var failures: [String] = []
        for run in 1...max(runs, 1) {
            do {
                let r: (cold: Double, warm: [Double]) = try await Harness.withApp(app, file: corpus.small, repos: 2, capture: .window, windowTimeout: windowTimeout) { p in
                    _ = try await Harness.firstVisible(p, timeout: windowTimeout)
                    await Input.activate(pid: p.launched.pid)
                    try await Task.sleep(for: settle)
                    let changes = Box<[UInt64]>([])
                    let prev = Box<CGImage?>(nil)
                    await p.consume { f in
                        if let a = prev.value, FrameDiff.isContentChange(FrameDiff.changedBounds(a, f.image, in: nil)) {
                            changes.update { $0.append(f.hostTime) }
                        }
                        prev.update { $0 = f.image }
                        return true
                    }
                    try await Task.sleep(for: .milliseconds(300))
                    let limit = DisplayScan.ticks(ms: 1500)
                    var samples: [Double] = []
                    for _ in 0...warmSwitches {
                        let post = Input.nextRepo(to: p.launched.pid)
                        try await Task.sleep(for: .milliseconds(1500))
                        guard let v = Self.latency(post: post, changes: changes.value, limitTicks: limit) else {
                            throw ScenarioFailure("switch \(samples.count + 1) produced no frame change within 1.5 s")
                        }
                        samples.append(v)
                        try await Task.sleep(for: settle)
                    }
                    await p.finish()
                    return (samples[0], Array(samples.dropFirst()))
                }
                cold.append(r.cold); warm += r.warm
            } catch { failures.append("run \(run): \(error)") }
        }
        let notes = ["2 repos restored from settings, repo 1 shown; switch posted as Option+Command+Down; frame diff over the window"]
        func outcome(_ s: [Double], _ extra: String) -> Outcome {
            guard let sum = Stats.summarize(s, unit: "ms") else {
                return .notMeasured("all runs failed: " + failures.joined(separator: "; "))
            }
            return .measured(sum, samples: s, notes: notes + [extra], failures: failures)
        }
        return [Self.coldKey: outcome(cold, "first switch to the dormant repo, one sample per launch"),
                Self.warmKey: outcome(warm, "switches between two live repos, \(warmSwitches) per launch")]
    }
}
