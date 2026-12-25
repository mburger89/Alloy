import Testing
import Foundation
@testable import BenchCore

/// The alloy-host idle bench on a Linux server: what it reads from `/proc` over ssh, and what it records.
@Suite struct HostIdleLinuxParseTests {
    /// `/proc/<pid>/smaps_rollup` of an idle alloy-host (aarch64, Ubuntu 24.04), straight from the server.
    static let rollup = """
    00200000-ffffcce0b000 ---p 00000000 00:00 0                              [rollup]
    Rss:               10832 kB
    Pss:               10824 kB
    Pss_Dirty:           500 kB
    Pss_Anon:            500 kB
    Pss_File:          10324 kB
    Pss_Shmem:             0 kB
    Shared_Clean:         12 kB
    Shared_Dirty:          0 kB
    Private_Clean:     10320 kB
    Private_Dirty:       500 kB
    Referenced:        10832 kB
    Anonymous:           500 kB
    KSM:                   0 kB
    LazyFree:              0 kB
    AnonHugePages:         0 kB
    ShmemPmdMapped:        0 kB
    FilePmdMapped:         0 kB
    Shared_Hugetlb:        0 kB
    Private_Hugetlb:       0 kB
    Swap:                  7 kB
    SwapPss:               0 kB
    Locked:                0 kB

    """

    /// `/proc/<pid>/stat` of the same process: utime and stime are fields 14 and 15, counted after the command's closing
    /// parenthesis. (The command may hold spaces and parentheses itself.)
    static let stat = "3524 (alloy-host) S 3522 3524 3524 0 -1 4194304 495 0 1 0 10 4 0 0 20 0 2 0 126107 1106391040 2656 18446744073709551615 8059712 25646008 281474119015520 0 0 0 0 6 20480 0 0 0 17 0 0 0 0 0 0 26637248 34307592 306208768 281474119019999 281474119020026 281474119020026 281474119020516 0"

    @Test func privateIsPrivateCleanPlusPrivateDirty() throws {
        let r = try #require(SmapsRollup.parse(Self.rollup))
        #expect(r.privateCleanKB == 10320)
        #expect(r.privateDirtyKB == 500)
        #expect(r.privateKB == 10820)
        #expect(r.rssKB == 10832)
    }

    /// The counterpart of the macOS physical footprint: anonymous memory, swapped-out pages included. What is left of the
    /// resident set is the binary's own file-backed pages.
    @Test func anonymousIncludesSwapAndFileIsTheRest() throws {
        let r = try #require(SmapsRollup.parse(Self.rollup))
        #expect(r.anonKB == 507)
        #expect(r.fileKB == 10832 - 500)
    }

    @Test func aRollupWithoutTheFieldsIsRefused() {
        #expect(SmapsRollup.parse("") == nil)
        #expect(SmapsRollup.parse("Rss: 100 kB\nPrivate_Clean: 4 kB\n") == nil)   // no Private_Dirty: not a rollup of this kernel
        #expect(SmapsRollup.parse("Rss: lots kB\nPrivate_Clean: 4 kB\nPrivate_Dirty: 4 kB\nAnonymous: 4 kB\n") == nil)
    }

    @Test func cpuTicksAreUserPlusSystem() throws {
        #expect(ProcStat.cpuTicks(Self.stat) == 14)
        // A command with spaces and parentheses must not shift the fields.
        let odd = Self.stat.replacingOccurrences(of: "(alloy-host)", with: "(a b) (c)")
        #expect(ProcStat.cpuTicks(odd) == 14)
        #expect(ProcStat.cpuTicks("garbage") == nil)
        #expect(ProcStat.cpuTicks("1 (x) S 1") == nil)
    }

    @Test func medianOfRunsTakesEachMetricOnItsOwn() {
        func run(_ rss: Int, _ priv: Int, _ anon: Int, _ file: Int, _ threads: Int) -> HostIdleRun {
            HostIdleRun(rssKB: rss, privateKB: priv, anonKB: anon, fileKB: file, threads: threads, cpuTicksOverWindow: 0)
        }
        let m = HostIdleRun.median([run(100, 90, 10, 80, 2), run(300, 70, 30, 60, 4), run(200, 80, 20, 70, 3)])
        #expect(m == run(200, 80, 20, 70, 3))
        #expect(HostIdleRun.median([]) == nil)
        #expect(HostIdleRun.median([run(1, 2, 3, 4, 5), run(3, 4, 5, 6, 7)])?.rssKB == 2)   // even count: the mean of the middle two
    }

    @Test func perfHistoryLineCarriesPlatformAndTheFourFigures() throws {
        let runs = [HostIdleRun(rssKB: 14764, privateKB: 14700, anonKB: 1676, fileKB: 13088, threads: 2, cpuTicksOverWindow: 0)]
        let line = HostIdleReport.perfHistoryLine(date: "2026-12-21", alloy: "abc1234", platform: "linux-aarch64", emulated: false,
                                                  scenario: "after one session", runs: runs, windowSeconds: 60, build: "release")
        #expect(!line.contains("\n"))
        let obj = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(obj["platform"] as? String == "linux-aarch64")
        #expect(obj["suite"] as? String == "alloy-host-idle")
        #expect(obj["alloy"] as? String == "abc1234")
        let metrics = try #require(obj["metrics"] as? [String: Any])
        #expect(metrics["private_kb"] as? Int == 14700)
        #expect(metrics["rss_kb"] as? Int == 14764)
        #expect(metrics["anon_kb"] as? Int == 1676)
        #expect(metrics["file_kb"] as? Int == 13088)
        #expect(metrics["threads"] as? Int == 2)
        #expect(metrics["cpu_ticks_over_60s"] as? Int == 0)
        #expect(obj["emulated"] as? Bool == false)
    }

    @Test func driverOutputLineBecomesARun() throws {
        let json = #"{"rollup": "Rss: 100 kB\nPrivate_Clean: 60 kB\nPrivate_Dirty: 10 kB\nAnonymous: 30 kB\nSwap: 0 kB\n", "stat0": "1 (x) S 1 1 1 0 -1 0 0 0 0 0 5 5 0 0", "stat1": "1 (x) S 1 1 1 0 -1 0 0 0 0 0 5 5 0 0", "threads": 2}"#
        let run = try #require(HostIdleRun.fromDriverLine(json))
        #expect(run == HostIdleRun(rssKB: 100, privateKB: 70, anonKB: 30, fileKB: 70, threads: 2, cpuTicksOverWindow: 0))
        #expect(HostIdleRun.fromDriverLine("not json") == nil)
    }
}
