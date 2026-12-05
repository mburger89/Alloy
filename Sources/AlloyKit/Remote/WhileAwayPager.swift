import AlloyCore
import Foundation

/// Takes in what agents wrote on the server while no Mac was attached. A pass fetches page after page (each past what the pass already
/// took) and imports each, settling it (the import is asynchronous), until a page comes back empty; only then, once the ledger holding
/// all of it is written, does it clear what it took on the host. Passes repeat while each one cleared what it took (entries appended
/// meanwhile), within `batchLimit` fetches. A daemon without the cursor serves only the first page, so each of its passes is one page.
///
/// A pass that cannot write the ledger (the window is read-only: a reconnect's import runs before `.online`, "Reopen here"'s while the
/// outside re-sync is held) still takes in every page, so no write is first seen as an outside edit, and clears nothing; it leaves
/// `owesClear` set, and `run(onlyIfOwed: true)` after the re-sync has loaded and written the store takes the log again (nothing is
/// recorded twice), writes the ledger and clears.
///
/// Runs never overlap: the window-open import and a reconnect's wait for each other, so no batch is imported or cleared twice at
/// once. A batch is cleared only when it was imported: nothing is cleared when the workspace is shutting down (its import does
/// nothing then) or when the run was cancelled or ran out of its deadline; what is left stays on the host for the next attach.
@MainActor
final class WhileAwayPager {
    struct Ports {
        /// The next page past the first `after` entries of the log (0: from the start).
        var fetch: @MainActor (_ after: Int) async throws -> [WhileAwayEntry]
        var apply: @MainActor ([WhileAwayEntry]) -> Void
        var settle: @MainActor () async -> Void
        var clear: @MainActor (Int) async throws -> Void
        var isShuttingDown: @MainActor () -> Bool
        /// Tests: runs first in every run.
        var gate: (@MainActor () async -> Void)?
        /// Writes what the import recorded and waits for the write; false when it could not be written now. The host's log is cleared only
        /// after this, so a crash or quit between the clear and the write never loses an attribution.
        var persist: @MainActor () async -> Bool = { true }
    }

    /// Most fetches one run makes (each page is at most 8 MiB; the log is capped far below this).
    static let batchLimit = 64

    private let ports: Ports
    private var tail: Task<Void, Never>?
    /// The last run did not end on a log empty of what it took: it took entries in it could not clear (the ledger could not be written),
    /// or it was cut off or failed before it knew. A later run (`onlyIfOwed`) takes the log again and clears it.
    private(set) var owesClear = false
    /// The `onlyIfOwed` run queued or going. Another asked for meanwhile is that run (every `.connected` apply and every ledger write
    /// that follows asks); without this, a ledger that keeps failing would have each of them fetch the whole log again.
    private(set) var owedRun: Task<Void, Never>?
    /// The last run took in what it should but could not clear it because the ledger could not be written then (the window was
    /// read-only, a ledger batch was open, or the write failed): a later ledger write that succeeds, or a batch that ends, is the moment
    /// to try again. Not set when the clear itself failed (the host or link failed; the next attach retries).
    private(set) var awaitingLedger = false

    init(_ ports: Ports) { self.ports = ports }

    /// Runs after any run already going. With a `deadline`, returns when it has passed even if the run has not finished (the run is
    /// cancelled and clears nothing more). With `onlyIfOwed`, does nothing unless the runs before it left entries uncleared, and at most
    /// one such run is queued or going: a request made while one is waits for it instead of starting another.
    func run(deadline: Duration? = nil, onlyIfOwed: Bool = false) async {
        // A request for an owed run joins the one queued that has not begun its pages (it will see the state as of now); one that has begun
        // may already have decided what it cannot clear, so a request then queues a fresh run behind it. The joiner leaves at its own deadline
        // and does not cancel what it did not start.
        if onlyIfOwed, let owed = owedRun, !owedStarted {
            await wait(for: owed, deadline: deadline, cancelling: false)
            return
        }
        let previous = tail
        if onlyIfOwed { owedGeneration += 1 }
        let generation = owedGeneration
        let work = Task { @MainActor [self] in
            await previous?.value
            defer { if onlyIfOwed, owedGeneration == generation { owedRun = nil } }
            guard !onlyIfOwed || owesClear else { return }
            if onlyIfOwed, owedGeneration == generation { owedStarted = true }
            await pages()
        }
        // The next run waits for this run's own work, not for the wait below: a run cut off at its deadline may still be going.
        tail = work
        if onlyIfOwed { owedRun = work; owedStarted = false }
        await wait(for: work, deadline: deadline, cancelling: true)
    }

    private var owedGeneration = 0
    /// The queued or going owed run has begun its pages (see `run`).
    private var owedStarted = false

    /// Returns when `work` has ended or `deadline` has passed (cancelling `work` then, when it is this caller's own).
    private func wait(for work: Task<Void, Never>, deadline: Duration?, cancelling: Bool) async {
        guard let deadline else { await work.value; return }
        let once = Once()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let timer = Task {
                try? await Task.sleep(for: deadline)
                guard !Task.isCancelled else { return }
                if cancelling { work.cancel() }
                once.resume(continuation)
            }
            Task {
                await work.value
                timer.cancel()
                once.resume(continuation)
            }
        }
    }

    /// Returns once every run so far has really ended, a run cut off at its deadline included (which `run` did not wait for).
    func finished() async { await tail?.value }

    private func pages() async {
        owesClear = true
        awaitingLedger = false
        await ports.gate?()
        var fetches = 0
        while fetches < Self.batchLimit {
            // One pass: every page, then the ledger, then the clear.
            var taken = 0
            while fetches < Self.batchLimit {
                guard live else { return }
                fetches += 1
                guard let entries = try? await ports.fetch(taken), live else { return }
                if entries.isEmpty { break }
                ports.apply(entries)
                await ports.settle()
                // Imported? Not when the window is closing or the run was cut off: leave it where it is.
                guard live else { return }
                taken += entries.count
            }
            // The log holds nothing this run has not cleared.
            guard taken > 0 else { owesClear = false; return }
            // Durable first: what the ledger could not be written for stays on the host (the next run imports it again, skipping what it has).
            guard await ports.persist() else { awaitingLedger = live; return }
            guard live else { return }
            do { try await ports.clear(taken) } catch { return }
        }
    }

    private var live: Bool { !Task.isCancelled && !ports.isShuttingDown() }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func resume(_ continuation: CheckedContinuation<Void, Never>) {
        if lock.withLock({ let was = done; done = true; return !was }) { continuation.resume() }
    }
}
