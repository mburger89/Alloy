import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Test-only: with `ALLOY_HOST_TEST_MEMPROBE=<file>` in the environment, a thread samples the bytes the allocator has handed
/// out and not got back (`malloc_zone_statistics(nil).size_in_use`, the daemon's live heap) every 5 ms and writes the peak so
/// far to that file whenever it rises. Without the variable (always, outside tests) nothing starts: no thread, no work.
enum MemoryProbe {
    static let environmentKey = "ALLOY_HOST_TEST_MEMPROBE"

    static func startIfRequested() {
        #if canImport(Darwin)
        guard let path = ProcessInfo.processInfo.environment[environmentKey], !path.isEmpty else { return }
        let thread = Thread {
            var peak = 0
            while true {
                var stats = malloc_statistics_t()
                malloc_zone_statistics(nil, &stats)
                if stats.size_in_use > peak {
                    peak = stats.size_in_use
                    try? Data(String(peak).utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
                }
                usleep(5_000)
            }
        }
        thread.name = "alloy-host.memprobe"
        thread.start()
        #endif
    }
}
