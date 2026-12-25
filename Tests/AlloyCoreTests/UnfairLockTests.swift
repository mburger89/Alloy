@testable import AlloyCore
import Testing

@Suite struct UnfairLockTests {
    @Test func unfairLockSerialisesConcurrentIncrements() async {
        let lock = UnfairLock(initialState: 0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<10_000 { lock.withLock { $0 += 1 } }
                }
            }
        }
        #expect(lock.withLock { $0 } == 80_000)
    }
}
