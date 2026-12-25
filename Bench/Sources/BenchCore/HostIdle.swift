import Foundation

/// `/proc/<pid>/smaps_rollup` of an alloy-host on a Linux server. Sizes are in kB, as the kernel writes them.
public struct SmapsRollup: Sendable, Equatable {
    public var rssKB: Int
    public var privateCleanKB: Int
    public var privateDirtyKB: Int
    public var anonymousKB: Int
    public var swapKB: Int

    /// Private_Clean + Private_Dirty, recorded only. It counts the binary's own resident pages (clean, file-backed, 10 to 13 MB).
    public var privateKB: Int { privateCleanKB + privateDirtyKB }
    /// The counterpart of the macOS physical footprint: anonymous memory, with what was swapped out. The 15 MB idle target
    /// applies to this figure alone (user decision, 2026-12-22).
    public var anonKB: Int { anonymousKB + swapKB }
    /// What is resident and not anonymous: the pages of the binary and of the libraries (there are none: the daemon is static).
    public var fileKB: Int { rssKB - anonymousKB }

    /// nil when the text lacks Rss, Private_Clean, Private_Dirty or Anonymous, or one of them is not a number.
    public static func parse(_ text: String) -> SmapsRollup? {
        var values: [String: Int] = [:]
        var broken = false
        for line in text.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix("0") else { continue }   // the `[rollup]` header starts with an address
            let key = String(line[..<colon])
            let rest = line[line.index(after: colon)...].split(separator: " ", omittingEmptySubsequences: true)
            guard let first = rest.first else { continue }
            if let n = Int(first) { values[key] = n } else if ["Rss", "Private_Clean", "Private_Dirty", "Anonymous"].contains(key) { broken = true }
        }
        guard !broken, let rss = values["Rss"], let clean = values["Private_Clean"], let dirty = values["Private_Dirty"],
              let anon = values["Anonymous"] else { return nil }
        return SmapsRollup(rssKB: rss, privateCleanKB: clean, privateDirtyKB: dirty, anonymousKB: anon, swapKB: values["Swap"] ?? 0)
    }
}

public enum ProcStat {
    /// utime + stime (clock ticks) from the text of `/proc/<pid>/stat`: fields 14 and 15, counted after the command's closing
    /// parenthesis (the command itself may hold spaces and parentheses). nil when the text is not that.
    public static func cpuTicks(_ text: String) -> UInt64? {
        guard let close = text.range(of: ")", options: .backwards) else { return nil }
        let fields = text[close.upperBound...].split(separator: " ")
        // fields[0] is the state (field 3), so utime (14) is fields[11] and stime (15) fields[12].
        guard fields.count > 12, let user = UInt64(fields[11]), let system = UInt64(fields[12]) else { return nil }
        return user + system
    }
}

/// One measured run: the daemon after a session, idle.
public struct HostIdleRun: Sendable, Equatable {
    public var rssKB: Int
    public var privateKB: Int
    public var anonKB: Int
    public var fileKB: Int
    public var threads: Int
    /// utime + stime ticks used during the idle window; 0 is the target.
    public var cpuTicksOverWindow: Int

    public init(rssKB: Int, privateKB: Int, anonKB: Int, fileKB: Int, threads: Int, cpuTicksOverWindow: Int) {
        self.rssKB = rssKB; self.privateKB = privateKB; self.anonKB = anonKB; self.fileKB = fileKB
        self.threads = threads; self.cpuTicksOverWindow = cpuTicksOverWindow
    }

    /// One line of the driver's output (JSON: the rollup and stat texts read at the start and the end of the window, and the thread count).
    public static func fromDriverLine(_ line: String) -> HostIdleRun? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let rollup = (object["rollup"] as? String).flatMap(SmapsRollup.parse),
              let first = (object["stat0"] as? String).flatMap(ProcStat.cpuTicks),
              let last = (object["stat1"] as? String).flatMap(ProcStat.cpuTicks),
              let threads = object["threads"] as? Int else { return nil }
        return HostIdleRun(rssKB: rollup.rssKB, privateKB: rollup.privateKB, anonKB: rollup.anonKB, fileKB: rollup.fileKB,
                           threads: threads, cpuTicksOverWindow: Int(last) - Int(first))
    }

    /// Each metric's own median (the mean of the middle two for an even count); nil for no runs.
    public static func median(_ runs: [HostIdleRun]) -> HostIdleRun? {
        guard !runs.isEmpty else { return nil }
        func middle(_ values: [Int]) -> Int {
            let sorted = values.sorted(), n = sorted.count
            return n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
        }
        return HostIdleRun(rssKB: middle(runs.map(\.rssKB)), privateKB: middle(runs.map(\.privateKB)), anonKB: middle(runs.map(\.anonKB)),
                           fileKB: middle(runs.map(\.fileKB)), threads: middle(runs.map(\.threads)),
                           cpuTicksOverWindow: middle(runs.map(\.cpuTicksOverWindow)))
    }
}

public enum HostIdleReport {
    /// One line for `Bench/results/perf-history.jsonl`: the median of `runs`, and every run's figures beside it.
    public static func perfHistoryLine(date: String, alloy: String, platform: String, emulated: Bool, scenario: String,
                                       runs: [HostIdleRun], windowSeconds: Int, build: String) -> String {
        let median = HostIdleRun.median(runs)
        var metrics: [String: Any] = [:]
        if let m = median {
            metrics = ["private_kb": m.privateKB, "rss_kb": m.rssKB, "anon_kb": m.anonKB, "file_kb": m.fileKB, "threads": m.threads,
                       "cpu_ticks_over_\(windowSeconds)s": m.cpuTicksOverWindow]
        }
        let object: [String: Any] = [
            "date": date, "suite": "alloy-host-idle", "platform": platform, "emulated": emulated, "alloy": alloy, "build": build,
            "scenario": scenario, "runs": runs.count,
            "unit": "kB from /proc/<pid>/smaps_rollup; private = Private_Clean + Private_Dirty (includes the binary's resident file pages); anon = Anonymous + Swap (the macOS-footprint counterpart); file = Rss - Anonymous; median of runs; daemon idle after one attach, watch, login-PATH, 60 listings and 30 reads, then detach; cpu = utime+stime ticks over the window",
            "metrics": metrics,
            "per_run": runs.map { ["private_kb": $0.privateKB, "rss_kb": $0.rssKB, "anon_kb": $0.anonKB, "file_kb": $0.fileKB, "threads": $0.threads, "cpu_ticks": $0.cpuTicksOverWindow] },
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
