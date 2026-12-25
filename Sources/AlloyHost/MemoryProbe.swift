import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Test-only: with `ALLOY_HOST_TEST_MEMPROBE=<file>` in the environment, a thread samples the bytes the allocator has handed
/// out and not got back (`malloc_zone_statistics(nil).size_in_use`, the daemon's live heap) every 5 ms and writes the peak so
/// far to that file whenever it rises. Linux has no such statistic (the static SDK's mimalloc is not asked for one), so there it
/// samples the resident set without the pages the allocator has freed but the kernel has not yet taken back, and reports its
/// peak as it is: the figure includes the code and data the daemon always keeps resident, so the test takes the idle figure
/// (what it reads from /proc before its burst) off it to get what the macOS statistic means. Without the variable (always, outside tests) nothing starts: no thread,
/// no work.
enum MemoryProbe {
    static let environmentKey = "ALLOY_HOST_TEST_MEMPROBE"

    static func startIfRequested() {
        guard let path = ProcessInfo.processInfo.environment[environmentKey], !path.isEmpty else { return }
        let thread = Thread {
            var peak = 0
            while true {
                let now = currentBytes()
                if now > peak {
                    peak = now
                    try? Data(String(peak).utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
                }
                usleep(5_000)
            }
        }
        thread.name = "alloy-host.memprobe"
        thread.start()
    }

    private static func currentBytes() -> Int {
        #if canImport(Darwin)
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return stats.size_in_use
        #else
        return processFootprint() ?? 0
        #endif
    }

    #if !canImport(Darwin)
    /// Resident set minus `LazyFree` (`/proc/self/smaps_rollup`): the memory the process holds. The allocator frees pages with
    /// `MADV_FREE`, which leaves them in the resident set until the kernel needs them; they are not the process's footprint.
    static func processFootprint(pid: pid_t = getpid()) -> Int? {
        guard let text = try? String(contentsOfFile: "/proc/\(pid)/smaps_rollup", encoding: .utf8) else { return nil }
        func kilobytes(_ key: String) -> Int? {
            text.split(separator: "\n").first { $0.hasPrefix(key + ":") }
                .flatMap { Int($0.split(separator: " ").dropFirst().first ?? "") }
        }
        guard let resident = kilobytes("Rss") else { return nil }
        return max(0, resident - (kilobytes("LazyFree") ?? 0)) * 1024
    }
    #endif
}
