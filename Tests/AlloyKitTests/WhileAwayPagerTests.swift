@testable import AlloyCore
@testable import AlloyKit
import Foundation
import Testing

/// The while-away import's pager (`WhileAwayPager`): batches until empty, imported before cleared, runs one at a time, bounded.
@MainActor @Suite struct WhileAwayPagerTests {
    /// The host's log: pages of `page` entries past the cursor (or only the first page, for a daemon without one); a clear drops the head.
    private final class Log: @unchecked Sendable {
        var entries: [WhileAwayEntry]
        let page: Int
        var cursor = true
        var applied: [Int] = [], cleared: [Int] = []
        var active = 0, peak = 0
        var shuttingDown = false
        var writable = true
        var settleDelay: Duration = .zero
        var settleEnded = false
        /// `settleEnded` as each fetch saw it.
        var fetchSaw: [Bool] = []
        init(_ count: Int, page: Int = 1) { entries = (0 ..< count).map(Self.entry); self.page = page }
        static func entry(_ n: Int) -> WhileAwayEntry {
            WhileAwayEntry(sessionID: UUID(), path: "f\(n).txt", date: Date(), beforeSHA256: nil, afterSHA256: WhileAwayEntry.hash("\(n)"), before: nil, after: "\(n)")
        }
        func fetch(after: Int) -> [WhileAwayEntry] {
            let from = cursor ? after : 0
            return Array(entries.dropFirst(from).prefix(page))
        }
        func clear(_ n: Int) { cleared.append(n); entries.removeFirst(n) }
    }

    private func pager(_ log: Log, gate: (@MainActor () async -> Void)? = nil) -> WhileAwayPager {
        WhileAwayPager(.init(
            fetch: { after in
                log.active += 1; log.peak = max(log.peak, log.active)
                defer { log.active -= 1 }
                log.fetchSaw.append(log.settleEnded)
                try? await Task.sleep(for: .milliseconds(20))
                return log.fetch(after: after)
            },
            apply: { log.applied.append($0.count) },
            settle: {
                // A settle that ignores cancellation, as the workspace's does.
                let delay = log.settleDelay
                await Task.detached { try? await Task.sleep(for: delay) }.value
                log.settleEnded = true
            },
            clear: { log.clear($0) },
            isShuttingDown: { log.shuttingDown },
            gate: gate,
            persist: { log.writable }))
    }

    @Test func everyPageIsImportedThenAllAreClearedOnce() async {
        let log = Log(3, page: 2)
        await pager(log).run()
        #expect(log.applied == [2, 1] && log.cleared == [3] && log.entries.isEmpty)
    }

    /// NB4: a pass that cannot write the ledger (a reconnect's, before `.online`) still takes in every page, clears nothing and owes the
    /// clear; the owed run, once the ledger can be written, takes the log again and clears all of it.
    @Test func aPassThatCannotWriteTheLedgerTakesEveryPageAndOwesTheClear() async {
        let log = Log(3, page: 1)
        log.writable = false
        let p = pager(log)
        await p.run()
        #expect(log.applied == [1, 1, 1], "every page was taken in: \(log.applied)")
        #expect(log.cleared.isEmpty && log.entries.count == 3 && p.owesClear)
        log.writable = true
        await p.run(onlyIfOwed: true)
        #expect(log.cleared == [3] && log.entries.isEmpty && !p.owesClear)
        // Nothing owed: the run does not ask the host.
        let fetches = log.fetchSaw.count
        await p.run(onlyIfOwed: true)
        #expect(log.fetchSaw.count == fetches)
    }

    /// A fetch that serves the first page each time (a daemon without the cursor; the window's own gate is `RemoteAgentTests`'): each pass
    /// is one page, cleared before the next (never a page counted twice).
    @Test func aFirstPageOnlyFetchIsPagedByClearing() async {
        let log = Log(3, page: 1)
        log.cursor = false
        let p = WhileAwayPager(.init(
            fetch: { after in after > 0 ? [] : log.fetch(after: 0) }, apply: { log.applied.append($0.count) }, settle: {},
            clear: { log.clear($0) }, isShuttingDown: { false }))
        await p.run()
        #expect(log.applied == [1, 1, 1] && log.cleared == [1, 1, 1] && log.entries.isEmpty)
    }

    @Test func nothingIsClearedOnceTheWorkspaceIsShuttingDown() async {
        let log = Log(2)
        log.shuttingDown = true
        await pager(log).run()
        #expect(log.applied.isEmpty && log.cleared.isEmpty, "a closing window imports nothing, so it clears nothing")
        // Shutting down between the import and the clear: the batch stays on the host.
        let late = Log(1)
        let p = WhileAwayPager(.init(fetch: { late.fetch(after: $0) }, apply: { late.applied.append($0.count); late.shuttingDown = true },
                                     settle: {}, clear: { late.clear($0) }, isShuttingDown: { late.shuttingDown }))
        await p.run()
        #expect(late.applied == [1] && late.cleared.isEmpty)
    }

    @Test func runsNeverOverlap() async {
        let log = Log(3)
        let p = pager(log)
        async let a: Void = p.run()
        async let b: Void = p.run()
        _ = await (a, b)
        #expect(log.peak == 1, "the window-open run and a reconnect's wait for each other")
        #expect(log.applied.reduce(0, +) == 3 && log.cleared.reduce(0, +) == 3, "every entry imported and cleared once")
    }

    @Test func aRunPastItsDeadlineStopsAndClearsNothingMore() async {
        let log = Log(2)
        log.settleDelay = .milliseconds(700)
        let started = ContinuousClock.now
        let p = pager(log)
        await p.run(deadline: .milliseconds(200))
        #expect(ContinuousClock.now - started < .seconds(2), "it returned at the deadline")
        // The cut-off run is still going (its settle ignores cancellation): wait for it to really end, then see what it did.
        await p.finished()
        #expect(log.settleEnded, "the cut-off run ended before its settle did")
        #expect(log.cleared.isEmpty, "the unfinished batch was not cleared: it is left for the next attach")
    }

    /// A run that outlived its deadline is still going: the next run waits for it (not just for the bounded wrapper), so the two never
    /// race over what was imported and cleared.
    @Test func theNextRunWaitsForARunThatOutlivedItsDeadline() async {
        let log = Log(1)
        log.settleDelay = .milliseconds(800)
        let p = pager(log)
        await p.run(deadline: .milliseconds(100))
        #expect(!log.settleEnded, "the first run returned at its deadline, still working")
        await p.run()
        #expect(log.settleEnded && log.fetchSaw.dropFirst().allSatisfy { $0 }, "the second run began after the first one's work ended: \(log.fetchSaw)")
        #expect(log.applied == [1, 1] && log.cleared == [1], "the cut-off run cleared nothing; the next took the entry again and cleared it once")
    }

    @Test func aRunThatFinishesEarlyDoesNotWaitOutItsDeadline() async {
        let log = Log(1)
        let started = ContinuousClock.now
        await pager(log).run(deadline: .seconds(30))
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(log.cleared == [1])
    }

    /// A3: owed-clear passes asked for while one is in flight (every `.connected` apply asks) are that one pass, not one each: while the
    /// ledger keeps failing, each of them would fetch the whole log again.
    @Test func owedPassesAskedForTogetherAreOnePass() async {
        let log = Log(3, page: 1)
        log.writable = false
        let p = pager(log)
        await p.run()
        let fetches = log.fetchSaw.count
        async let a: Void = p.run(onlyIfOwed: true)
        async let b: Void = p.run(onlyIfOwed: true)
        async let c: Void = p.run(onlyIfOwed: true)
        _ = await (a, b, c)
        // One pass over three entries: three entries and the empty page that ends it.
        #expect(log.fetchSaw.count - fetches == 4, "each caller took the log again: \(log.fetchSaw.count - fetches) fetches")
        #expect(p.owesClear && log.cleared.isEmpty)
        // A later request, with nothing in flight, is a pass of its own and now clears.
        log.writable = true
        await p.run(onlyIfOwed: true)
        #expect(log.cleared == [3] && !p.owesClear)
    }

    /// M5: a request that joins an owed run queued behind another run leaves at its own deadline, though that run is still going, and does
    /// not cancel what it did not start.
    @Test func aJoinerKeepsItsOwnDeadline() async {
        let log = Log(1)
        log.writable = false
        let hold = HoldFlag()
        // The first run waits at its gate until the test lets it go (a condition, not a time).
        let p = pager(log, gate: { while hold.on && !hold.released { try? await Task.sleep(for: .milliseconds(5)) } })
        await p.run()  // owes the clear
        log.writable = true
        hold.on = true
        let busy = Task { await p.run() }  // waits at its gate
        let queued = Task { await p.run(onlyIfOwed: true) }  // waits behind it, not started
        while p.owedRun == nil { await Task.yield() }
        // A guard against a hang if the joiner wrongly waits for the run: it lets the hold go after 5 s and says so.
        let failsafe = Task { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { hold.failsafe = true; hold.released = true } }
        defer { failsafe.cancel() }
        await p.run(deadline: .milliseconds(100), onlyIfOwed: true)  // joins `queued`, and returns at its own deadline
        #expect(!hold.failsafe && !hold.released && log.cleared.isEmpty, "the joiner returned only when the run it joined was over")
        hold.released = true
        await busy.value
        await queued.value
        #expect(log.cleared == [1] && !p.owesClear, "the joined run did not finish its work: \(log.cleared)")
    }

    private final class HoldFlag: @unchecked Sendable { var on = false; var released = false; var failsafe = false }
}
