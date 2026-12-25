import AlloyCore
@testable import AlloyHost
@testable import AlloyRemote
import AlloyTestSupport
import Foundation
import Testing

/// Records what a service sends, decoded back from JSON like a client would see it.
private actor Recorder {
    private(set) var watch: [HostRPC.WatchBatch] = []
    private(set) var search: [(id: UInt64, batch: SearchBatch)] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var blocked = false

    nonisolated var notify: HostNotify {
        { n, value in try await self.record(n, value) }
    }

    func record(_ n: HostRPC.Notification, _ value: any Encodable & Sendable) async throws {
        let data = try JSONEncoder().encode(value)
        switch n {
        case .watchBatch:
            if blocked { await withCheckedContinuation { gate = $0 } }
            watch.append(try JSONDecoder().decode(HostRPC.WatchBatch.self, from: data))
        case .searchBatch:
            let m = try JSONDecoder().decode(HostRPC.SearchBatchMessage.self, from: data)
            search.append((m.searchID, m.batch))
        case .takenOver: break
        }
    }

    func block() { blocked = true }
    func unblock() { blocked = false; gate?.resume(); gate = nil }
    func watchPaths() -> Set<String> { Set(watch.flatMap(\.paths)) }
    func clear() { watch = [] }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    private var total = 0
    var current: Int { lock.withLock { n } }
    var entered: Int { lock.withLock { total } }
    func enter() { lock.withLock { n += 1; total += 1 } }
    func exit() { lock.withLock { n -= 1 } }
}

@Suite(.serialized) struct HostStreamsTests {
    private let client = UUID()
    private let token: UInt64 = 1
    private let searcher: UInt64 = 1

    /// The resolved path (`/private/var/...`), which is how the service and FSEvents name things.
    private func real(_ root: TempDir) -> String { FileWatchPaths.realPath(root.url) }

    private func touch(_ root: TempDir, _ name: String, _ text: String = "x") throws {
        try text.write(to: root.file(name), atomically: true, encoding: .utf8)
    }

    // MARK: Watch

    @Test func watchStreamsBatchesForTouchedFiles() async throws {
        let root = TempDir("hs-watch", resolveSymlinks: true)
        let service = WatchService.fsEvents(grace: .seconds(60))
        let rec = Recorder()
        let r = await service.start(.init(root: root.url.path), client: client, token: token, notify: rec.notify)
        #expect(r.epoch < (1 << 53))
        try touch(root, "a.txt")
        let target = real(root) + "/a.txt"
        #expect(await eventually { await rec.watchPaths().contains(target) })
        let batches = await rec.watch
        #expect(batches.allSatisfy { $0.watchID == r.watchID })
        #expect(batches.map(\.seq) == Array(1 ... UInt64(batches.count)))
        try? await service.stop(.init(watchID: r.watchID), token: token)
    }

    @Test func watchResumeReplaysAfterSeq() async throws {
        let root = TempDir("hs-resume", resolveSymlinks: true)
        let service = WatchService.fsEvents(grace: .seconds(60))
        let first = Recorder()
        let r = await service.start(.init(root: root.url.path), client: client, token: token, notify: first.notify)
        for i in 1 ... 3 {
            try touch(root, "f\(i).txt")
            let p = real(root) + "/f\(i).txt"
            #expect(await eventually { await first.watchPaths().contains(p) })
        }
        let all = await first.watch
        let last = try #require(all.last?.seq)
        let second = Recorder()
        _ = try await service.resume(.init(watchID: r.watchID, epoch: r.epoch, after: 1), client: client, token: token, notify: second.notify)
        let replayed = await second.watch
        #expect(replayed.map(\.seq) == Array(2 ... last))
        #expect(replayed == Array(all.dropFirst()))
        // Caught up: nothing to replay.
        let third = Recorder()
        _ = try await service.resume(.init(watchID: r.watchID, epoch: r.epoch, after: last), client: client, token: token, notify: third.notify)
        #expect(await third.watch.isEmpty)
        // An ack frees ring space.
        let before = try #require(await service.ringBytes(of: r.watchID))
        try await service.ack(.init(watchID: r.watchID, through: last), token: token)
        #expect(try #require(await service.ringBytes(of: r.watchID)) < before)
        try? await service.stop(.init(watchID: r.watchID), token: token)
    }

    @Test func watchGapBecomesRootRescan() async throws {
        let tmp = TempDir("hs-gap", resolveSymlinks: true)
        let root = real(tmp)
        let feed = AsyncStream<[String]>.makeStream()
        let service = WatchService(grace: .seconds(60)) { _ in feed.stream }
        let rec = Recorder()
        let r = await service.start(.init(root: root), client: client, token: token, notify: rec.notify)
        // Overflow the 1 MiB ring: 15 batches of ~100 KB of long names (one at a time, so none coalesce).
        let name = String(repeating: "n", count: 500)
        for batch in 1 ... 15 {
            feed.continuation.yield((0 ..< 200).map { "\(root)/\(name)-\(batch)-\($0)" })
            #expect(await eventually { await rec.watch.last?.seq == UInt64(batch) })
        }
        let ringBytes = try #require(await service.ringBytes(of: r.watchID))
        #expect(ringBytes <= WatchService.defaultRingCap)
        let resumed = Recorder()
        _ = try await service.resume(.init(watchID: r.watchID, epoch: r.epoch, after: 1), client: client, token: token, notify: resumed.notify)
        let got = await resumed.watch
        #expect(got.map(\.paths) == [[root + "/"]])
        #expect(got.first?.seq == 16)
        // The rescan superseded everything retained.
        #expect(try #require(await service.ringBytes(of: r.watchID)) < ringBytes / 4)
        try? await service.stop(.init(watchID: r.watchID), token: token)
    }

    @Test func resumeAcrossDaemonRestartRescans() async throws {
        let mine = TempDir("hs-epoch-a", resolveSymlinks: true), theirs = TempDir("hs-epoch-b", resolveSymlinks: true)
        // The first daemon's watch (id 1) is gone after a restart; the new daemon hands out id 1 to someone else's root.
        let service = WatchService.fsEvents(grace: .seconds(60))
        let other = await service.start(.init(root: theirs.url.path), client: UUID(), token: UInt64.random(in: 2 ... UInt64.max), notify: Recorder().notify)
        #expect(other.watchID == 1)
        let rec = Recorder()
        let result = try await service.resume(.init(watchID: 1, epoch: other.epoch &+ 1, after: 5, root: mine.url.path),
                                              client: client, token: token, notify: rec.notify)
        #expect(!result.resumed)
        #expect(result.watchID != other.watchID)
        #expect(await eventually { await rec.watch.count == 1 })
        let got = await rec.watch
        #expect(got.map(\.paths) == [[real(mine) + "/"]])  // never the other watch's root
        #expect(got.first?.seq == 1 && got.first?.watchID == result.watchID)
        try? await service.stop(.init(watchID: result.watchID), token: token)
        try? await service.stop(.init(watchID: other.watchID), token: token)
    }

    @Test func resumeUnknownWatchStartsFreshAndRescans() async throws {
        let root = TempDir("hs-unknown", resolveSymlinks: true)
        let service = WatchService.fsEvents(grace: .seconds(60))
        let rec = Recorder()
        let result = try await service.resume(.init(watchID: 999, epoch: 1, after: 3, root: root.url.path),
                                              client: client, token: token, notify: rec.notify)
        #expect(!result.resumed)
        #expect(await eventually { await rec.watch.count == 1 })
        #expect(await rec.watch.first?.paths == [real(root) + "/"])
        #expect(await rec.watch.first?.seq == 1)
        // The fresh watch is live: later changes arrive as seq 2.
        try touch(root, "later.txt")
        let p = real(root) + "/later.txt"
        #expect(await eventually { await rec.watchPaths().contains(p) })
        #expect(await rec.watch.map(\.seq) == Array(1 ... UInt64(await rec.watch.count)))
        try? await service.stop(.init(watchID: result.watchID), token: token)
    }

    @Test func resumeWithoutRootIsUnknownWatch() async throws {
        let service = WatchService.fsEvents(grace: .seconds(60))
        let rec = Recorder()
        await #expect(throws: HostRPCError.unknownWatch) {
            _ = try await service.resume(.init(watchID: 7, epoch: 1, after: 0), client: client, token: token, notify: rec.notify)
        }
        #expect(await rec.watch.isEmpty)
        #expect(await service.watchCount == 0)
    }

    @Test func oldConnectionDetachAfterResumeKeepsWatchAlive() async throws {
        let tmp = TempDir("hs-handover", resolveSymlinks: true)
        let root = real(tmp)
        let feed = AsyncStream<[String]>.makeStream()
        let service = WatchService(grace: .milliseconds(50)) { _ in feed.stream }
        let oldToken: UInt64 = 10, newToken: UInt64 = 11
        let r = await service.start(.init(root: root), client: client, token: oldToken, notify: Recorder().notify)
        let rec = Recorder()
        _ = try await service.resume(.init(watchID: r.watchID, epoch: r.epoch, after: 0), client: client, token: newToken, notify: rec.notify)
        await service.detach(client: client, token: oldToken)  // the old connection's late teardown
        try await Task.sleep(for: .milliseconds(200))  // well past the grace
        #expect(await service.watchCount == 1)
        #expect(await service.hasOwner(r.watchID))
        feed.continuation.yield([root + "/x"])
        #expect(await eventually { await rec.watchPaths().contains(root + "/x") })
        // The new connection's own teardown does detach.
        await service.detach(client: client, token: newToken)
        #expect(await eventually { await service.watchCount == 0 })
    }

    @Test func staleSubscriberDoesNotStallNewOne() async throws {
        let tmp = TempDir("hs-stale", resolveSymlinks: true)
        let root = real(tmp)
        let feed = AsyncStream<[String]>.makeStream()
        let service = WatchService(grace: .seconds(60)) { _ in feed.stream }
        let stale = Recorder()
        await stale.block()  // a half-open connection: notify never returns
        let r = await service.start(.init(root: root), client: client, token: UInt64.random(in: 2 ... UInt64.max), notify: stale.notify)
        feed.continuation.yield([root + "/one"])
        #expect(await eventually { await service.ringBytes(of: r.watchID).map { $0 > 0 } ?? false })
        let fresh = Recorder()
        let result = try await within(5) {
            try await service.resume(.init(watchID: r.watchID, epoch: r.epoch, after: 0), client: client, token: UInt64.random(in: 2 ... UInt64.max), notify: fresh.notify)
        }
        #expect(result.resumed)
        #expect(await fresh.watch.map(\.paths) == [[root + "/one"]])  // missed batch came from the ring
        feed.continuation.yield([root + "/two"])
        #expect(await eventually { await fresh.watchPaths().contains(root + "/two") })
        #expect(await fresh.watch.map(\.seq) == [1, 2])
        await stale.unblock()
        try? await service.stop(.init(watchID: r.watchID), token: token)
    }

    @Test func resumeAheadOfLastSeqIsAGap() async throws {
        let root = TempDir("hs-ahead", resolveSymlinks: true)
        let service = WatchService.fsEvents(grace: .seconds(60))
        let first = Recorder()
        let r = await service.start(.init(root: root.url.path), client: client, token: token, notify: first.notify)
        try touch(root, "a.txt")
        let p = real(root) + "/a.txt"
        #expect(await eventually { await first.watchPaths().contains(p) })
        let last = try #require(await first.watch.last?.seq)
        let rec = Recorder()
        _ = try await service.resume(.init(watchID: r.watchID, epoch: r.epoch, after: last + 10), client: client, token: token, notify: rec.notify)
        #expect(await rec.watch.map(\.paths) == [[real(root) + "/"]])
        try? await service.stop(.init(watchID: r.watchID), token: token)
    }

    @Test func watchStopsAfterDetachGrace() async throws {
        let root = TempDir("hs-grace", resolveSymlinks: true)
        let service = WatchService.fsEvents(grace: .milliseconds(200))
        let r = await service.start(.init(root: root.url.path), client: client, token: token, notify: Recorder().notify)
        #expect(await service.watchCount == 1)
        #expect(await service.sourceCount == 1)
        await service.detach(client: client, token: token)
        // Re-attaching inside the grace keeps the watch.
        _ = try await service.resume(.init(watchID: r.watchID, epoch: r.epoch, after: 0), client: client, token: token, notify: Recorder().notify)
        try await Task.sleep(for: .milliseconds(400))  // the first detach's timer fires here and must not expire the re-attached watch
        #expect(await service.watchCount == 1)
        await service.detach(client: client, token: token)
        #expect(await eventually { await service.watchCount == 0 })
        #expect(await service.sourceCount == 0)
        #expect(await service.ringBytes(of: r.watchID) == nil)
    }

    @Test func attachedWatchSurvivesPastGrace() async throws {
        let root = TempDir("hs-attached", resolveSymlinks: true)
        let service = WatchService.fsEvents(grace: .milliseconds(50))
        let rec = Recorder()
        let r = await service.start(.init(root: root.url.path), client: client, token: token, notify: rec.notify)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await service.watchCount == 1)
        try? await service.stop(.init(watchID: r.watchID), token: token)
        #expect(await service.watchCount == 0)
        #expect(await service.sourceCount == 0)
    }

    @Test func twoWatchesOnOneRootShareASource() async throws {
        let root = TempDir("hs-share", resolveSymlinks: true)
        let service = WatchService.fsEvents(grace: .seconds(60))
        let a = Recorder(), b = Recorder()
        let ra = await service.start(.init(root: root.url.path), client: client, token: token, notify: a.notify)
        let rb = await service.start(.init(root: root.url.path), client: client, token: token, notify: b.notify)
        #expect(ra.watchID != rb.watchID)
        #expect(await service.sourceCount == 1)
        try touch(root, "s.txt")
        let p = real(root) + "/s.txt"
        #expect(await eventually { await a.watchPaths().contains(p) })
        #expect(await eventually { await b.watchPaths().contains(p) })
        try? await service.stop(.init(watchID: ra.watchID), token: token)
        #expect(await service.sourceCount == 1)
        try? await service.stop(.init(watchID: rb.watchID), token: token)
        #expect(await service.sourceCount == 0)
    }

    @Test func oneConsumersStopDoesNotEndAnother() async throws {
        let root = TempDir("hs-twoconsumers", resolveSymlinks: true)
        let service = WatchService.fsEvents(grace: .seconds(60))
        let a = Recorder(), b = Recorder()
        let ra = await service.start(.init(root: root.url.path), client: client, token: token, notify: a.notify)
        let rb = await service.start(.init(root: root.url.path), client: client, token: token, notify: b.notify)
        try? await service.stop(.init(watchID: ra.watchID), token: token)
        #expect(await service.watchCount == 1)
        #expect(await service.sourceCount == 1)
        try touch(root, "after.txt")
        let p = real(root) + "/after.txt"
        #expect(await eventually { await b.watchPaths().contains(p) })
        #expect(await a.watch.isEmpty)
        try? await service.stop(.init(watchID: rb.watchID), token: token)
    }

    @Test func resumeDuringGraceDoesNotWaitOnADroppedOwnersSend() async throws {
        let tmp = TempDir("hs-dropped", resolveSymlinks: true)
        let root = real(tmp)
        let feed = AsyncStream<[String]>.makeStream()
        let service = WatchService(grace: .seconds(60)) { _ in feed.stream }
        let stale = Recorder()
        await stale.block()
        let oldToken: UInt64 = 10
        let r = await service.start(.init(root: root), client: client, token: oldToken, notify: stale.notify)
        feed.continuation.yield([root + "/one"])
        #expect(await eventually { await service.lockIsHeld(r.watchID) })
        await service.detach(client: client, token: oldToken)  // connection closed while its send hangs
        let fresh = Recorder()
        let result = try await within(5) {
            try await service.resume(.init(watchID: r.watchID, epoch: r.epoch, after: 0), client: client, token: UInt64.random(in: 2 ... UInt64.max), notify: fresh.notify)
        }
        #expect(result.resumed)
        #expect(await fresh.watch.map(\.paths) == [[root + "/one"]])
        await stale.unblock()
        try? await service.stop(.init(watchID: r.watchID), token: token)
    }

    @Test func blockedNotifierCoalescesThenCollapsesToRescan() async throws {
        let tmp = TempDir("hs-block", resolveSymlinks: true)
        let root = real(tmp)
        let feed = AsyncStream<[String]>.makeStream()
        let service = WatchService(grace: .seconds(60)) { _ in feed.stream }
        let rec = Recorder()
        await rec.block()
        let r = await service.start(.init(root: root), client: client, token: token, notify: rec.notify)
        feed.continuation.yield([root + "/a"])
        // The first batch is held inside the blocked notifier; everything after coalesces into one pending set.
        #expect(await eventually { await service.ringBytes(of: r.watchID).map { $0 > 0 } ?? false })
        let name = String(repeating: "p", count: 500)
        for i in 0 ..< 400 { feed.continuation.yield([root + "/\(name)\(i)"]) }  // ~200 KB > pendingByteCap
        feed.continuation.yield([root + "/b"])
        #expect(await eventually { await service.isRescanPending(r.watchID) })
        await rec.unblock()
        #expect(await eventually { await rec.watch.contains { $0.paths == [root + "/"] } })
        let batches = await rec.watch
        #expect(batches.first?.paths == [root + "/a"])
        #expect(batches.count == 2)
        try? await service.stop(.init(watchID: r.watchID), token: token)
    }

    // MARK: Deferred activation (the daemon holds batches back until the reply is queued)

    @Test func deferredStartRecordsNothingUntilActivated() async throws {
        let tmp = TempDir("hs-defer", resolveSymlinks: true)
        let root = real(tmp)
        let feed = AsyncStream<[String]>.makeStream()
        let service = WatchService(grace: .seconds(60)) { _ in feed.stream }
        let rec = Recorder()
        let r = await service.start(.init(root: root), client: client, token: token, notify: rec.notify, deferActivation: true)
        feed.continuation.yield([root + "/a"])
        try await Task.sleep(for: .milliseconds(150))  // absence cannot be awaited; give the pump ample time to misbehave
        #expect(await rec.watch.isEmpty)
        #expect(await service.ringBytes(of: r.watchID) == 0)
        await service.activate(watchID: r.watchID, token: token)
        #expect(await eventually { await rec.watchPaths().contains(root + "/a") })
        try? await service.stop(.init(watchID: r.watchID), token: token)
    }

    @Test func beginResumeSendsNothingBeforeAfterReply() async throws {
        let tmp = TempDir("hs-beginresume", resolveSymlinks: true)
        let root = real(tmp)
        let feed = AsyncStream<[String]>.makeStream()
        let service = WatchService(grace: .seconds(60)) { _ in feed.stream }
        let first = Recorder()
        let r = await service.start(.init(root: root), client: client, token: token, notify: first.notify)
        feed.continuation.yield([root + "/a"])
        #expect(await eventually { await first.watchPaths().contains(root + "/a") })
        let second = Recorder()
        let outcome = try await service.beginResume(.init(watchID: r.watchID, epoch: r.epoch, after: 0), client: client, token: 2,
                                                    notify: second.notify)
        #expect(outcome.result.resumed)
        feed.continuation.yield([root + "/b"])  // live batches wait for the new owner as well
        try await Task.sleep(for: .milliseconds(150))
        #expect(await second.watch.isEmpty)
        try await outcome.afterReply()
        #expect(await eventually { await second.watchPaths().isSuperset(of: [root + "/a", root + "/b"]) })
        #expect(await second.watch.map(\.seq) == [1, 2])
        try? await service.stop(.init(watchID: r.watchID), token: 2)
    }

    @Test func nonOwnerCannotAckOrStop() async throws {
        let tmp = TempDir("hs-owner", resolveSymlinks: true)
        let service = WatchService(grace: .seconds(60)) { _ in AsyncStream<[String]>.makeStream().stream }
        let r = await service.start(.init(root: real(tmp)), client: client, token: 5, notify: Recorder().notify)
        await #expect(throws: HostRPCError.notAttached) { try await service.ack(.init(watchID: r.watchID, through: 1), token: 6) }
        await #expect(throws: HostRPCError.notAttached) { try await service.stop(.init(watchID: r.watchID), token: 6) }
        #expect(await service.watchCount == 1)
        try await service.stop(.init(watchID: r.watchID), token: 5)
        #expect(await service.watchCount == 0)
        try await service.stop(.init(watchID: r.watchID), token: 6)  // unknown: ignored
    }

    // MARK: Search

    private func searchTree() throws -> TempDir {
        let root = TempDir("hs-search", resolveSymlinks: true)
        try touch(root, "a.txt", "needle one\n")
        try touch(root, "b.txt", "needle two\n")
        try touch(root, "skip.txt", "needle three\n")
        return root
    }

    private func params(_ root: TempDir, exclude: [String] = [], paths: [String] = ["a.txt", "b.txt", "skip.txt"]) -> HostRPC.SearchStartParams {
        .init(root: root.url.path, query: SearchQuery(text: "needle"), paths: .init(inline: paths), exclude: .init(inline: exclude),
              indexTruncated: false, maxResults: 100)
    }

    @Test func searchStreamsBatchesAndFinishes() async throws {
        let root = try searchTree()
        let service = SearchService.live()
        let rec = Recorder()
        let r = try await service.start(params(root), connection: searcher, blobs: BlobStore(), notify: rec.notify)
        #expect(await eventually { await rec.search.contains { $0.batch.finished != nil } })
        let got = await rec.search
        #expect(got.allSatisfy { $0.id == r.searchID })
        #expect(got.last?.batch.finished?.totalFiles == 3)
        #expect(got.flatMap(\.batch.files).map(\.path) == ["a.txt", "b.txt", "skip.txt"])
        #expect(await eventually { await service.activeCount == 0 })
    }

    @Test func searchExcludesGivenPaths() async throws {
        let root = try searchTree()
        let service = SearchService.live()
        let rec = Recorder()
        _ = try await service.start(params(root, exclude: ["skip.txt"]), connection: searcher, blobs: BlobStore(), notify: rec.notify)
        #expect(await eventually { await rec.search.contains { $0.batch.finished != nil } })
        #expect(await rec.search.flatMap(\.batch.files).map(\.path) == ["a.txt", "b.txt"])
    }

    @Test func searchReadsLargePathListingsFromABlob() async throws {
        let root = try searchTree()
        let pair = await BlobPair.make()
        let filler = (0 ..< 1500).map { "missing\($0).txt" }
        var p = params(root)
        p.paths = try await .encode(["a.txt"] + filler + ["b.txt"], blobs: pair.storeA, over: pair.blobA)
        p.exclude = try await .encode((0 ..< 1200).map { "none\($0)" } + ["b.txt"], blobs: pair.storeA, over: pair.blobA)
        #expect(p.paths.blob != nil && p.exclude.blob != nil)
        let service = SearchService.live()
        let rec = Recorder()
        _ = try await service.start(p, connection: searcher, blobs: pair.storeB, notify: rec.notify)
        #expect(await eventually { await rec.search.contains { $0.batch.finished != nil } })
        #expect(await rec.search.flatMap(\.batch.files).map(\.path) == ["a.txt"])
    }

    @Test func deferredSearchSendsNothingUntilBegin() async throws {
        let root = try searchTree()
        let service = SearchService.live()
        let rec = Recorder()
        let r = try await service.start(params(root), connection: searcher, blobs: BlobStore(), notify: rec.notify, deferBegin: true)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await rec.search.isEmpty)
        await service.begin(searchID: r.searchID)
        #expect(await eventually { await rec.search.contains { $0.batch.finished != nil } })
    }

    @Test func evictedSearchNoticeWaitsForItsOwnReply() async throws {
        let root = try searchTree()
        let service = SearchService.live()
        let rec = Recorder()
        var ids: [UInt64] = []
        for _ in 0 ..< 3 {  // pipelined starts: none of their replies has been queued yet
            ids.append(try await service.start(params(root), connection: searcher, blobs: BlobStore(), notify: rec.notify, deferBegin: true).searchID)
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(await rec.search.isEmpty)  // the first was evicted, but its reply is not out, so neither is its notice
        await service.begin(searchID: ids[0])
        let oldest = ids[0]
        #expect(await eventually { await rec.search.contains { $0.id == oldest && $0.batch.finished != nil } })
        for id in ids.dropFirst() { await service.begin(searchID: id) }
        #expect(await eventually { await service.activeCount == 0 })
    }

    @Test func nonOwnerCannotCancelASearch() async throws {
        let root = try searchTree()
        let service = SearchService.live()
        let r = try await service.start(params(root), connection: searcher, blobs: BlobStore(), notify: Recorder().notify, deferBegin: true)
        await #expect(throws: HostRPCError.notAttached) { try await service.cancel(.init(searchID: r.searchID), connection: searcher + 1) }
        #expect(await service.activeCount == 1)
        try await service.cancel(.init(searchID: r.searchID), connection: searcher)
        #expect(await service.activeCount == 0)
    }

    @Test func searchCancelStopsWork() async throws {
        let root = try searchTree()
        let scanning = Counter()
        let service = SearchService { url in
            let engine = SearchEngine(root: url, fs: LocalFileSystem())
            await engine.setScanGate { _ in
                scanning.enter(); defer { scanning.exit() }
                try? await Task.sleep(for: .seconds(60))  // parked until the search is cancelled
            }
            return engine
        }
        let rec = Recorder()
        let r = try await service.start(params(root), connection: searcher, blobs: BlobStore(), notify: rec.notify)
        #expect(await eventually { scanning.current > 0 })
        try await service.cancel(.init(searchID: r.searchID), connection: searcher)
        #expect(await eventually { scanning.current == 0 })
        #expect(await service.activeCount == 0)
        #expect(await rec.search.isEmpty)
    }

    @Test func startingAThirdSearchCancelsTheOldest() async throws {
        let root = try searchTree()
        let service = SearchService { url in
            let engine = SearchEngine(root: url, fs: LocalFileSystem())
            await engine.setScanGate { _ in try? await Task.sleep(for: .seconds(60)) }
            return engine
        }
        let rec = Recorder()
        var ids: [UInt64] = []
        for _ in 0 ..< 3 {
            ids.append(try await service.start(params(root), connection: searcher, blobs: BlobStore(), notify: rec.notify).searchID)
        }
        // The oldest one is told it ended; the other two keep running.
        let oldest = ids[0]
        #expect(await eventually { await rec.search.contains { $0.id == oldest && $0.batch.finished != nil } })
        #expect(await service.activeCount == 2)
        await service.detach(connection: searcher)
        #expect(await eventually { await service.activeCount == 0 })
    }
}

// MARK: - Through the built daemon

private func decoded<T: Decodable>(_ type: T.Type, _ value: JSONValue?) throws -> T {
    try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(value ?? .null))
}

private extension TestClient {
    func watchBatches() async throws -> [HostRPC.WatchBatch] {
        try await notifications("watch.batch", count: 0, seconds: 0).map { try decoded(HostRPC.WatchBatch.self, $0) }
    }

    func searchBatches() async throws -> [HostRPC.SearchBatchMessage] {
        try await notifications("search.batch", count: 0, seconds: 0).map { try decoded(HostRPC.SearchBatchMessage.self, $0) }
    }

    func waitForWatchPath(_ path: String) async -> Bool {
        await eventually { ((try? await self.watchBatches()) ?? []).contains { $0.paths.contains(path) } }
    }

    func waitForFinishedSearch() async -> Bool {
        await eventually { ((try? await self.searchBatches()) ?? []).contains { $0.batch.finished != nil } }
    }
}

private func realPath(_ dir: TempDir) -> String { FileWatchPaths.realPath(dir.url) }

private func cpuNanoseconds(_ pid: pid_t) -> UInt64? {
    #if !canImport(Darwin)
    // /proc/<pid>/stat: utime and stime (fields 14 and 15, in clock ticks) follow the ") " that ends the command name.
    guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let end = stat.lastIndex(of: ")") else { return nil }
    let fields = stat[stat.index(after: end)...].split(separator: " ")
    guard fields.count > 13, let user = UInt64(fields[11]), let system = UInt64(fields[12]) else { return nil }
    return (user + system) * 1_000_000_000 / UInt64(sysconf(Int32(_SC_CLK_TCK)))
    #else
    var usage = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return rc == 0 ? usage.ri_user_time + usage.ri_system_time : nil
    #endif
}

@Suite(.serialized) struct HostStreamsDaemonTests {
    private func write(_ dir: TempDir, _ name: String, _ text: String = "x") throws {
        try text.write(to: dir.file(name), atomically: true, encoding: .utf8)
    }

    @Test func watchStreamsBatchesForTouchedFiles() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsd-watch")
        let client = try await daemon.connect()
        let r: HostRPC.WatchStartResult = try await client.call(.watch, HostRPC.WatchStartParams(root: tree.url.path))
        #expect(r.root == realPath(tree))
        #expect(r.epoch < (1 << 53))
        try write(tree, "a.txt")
        #expect(await client.waitForWatchPath(r.root + "/a.txt"))
        let batches = try await client.watchBatches()
        #expect(batches.allSatisfy { $0.watchID == r.watchID })
        #expect(batches.map(\.seq) == Array(1 ... UInt64(batches.count)))
        let _: HostRPC.Empty = try await client.call(.watchStop, HostRPC.WatchStopParams(watchID: r.watchID))
        await client.close()
    }

    @Test func watchResumeReplaysAfterSeq() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsd-resume")
        let id = UUID()
        let first = try await daemon.connect(id: id)
        let r: HostRPC.WatchStartResult = try await first.call(.watch, HostRPC.WatchStartParams(root: tree.url.path))
        for i in 1 ... 3 {
            try write(tree, "f\(i).txt")
            #expect(await first.waitForWatchPath(r.root + "/f\(i).txt"))
        }
        let all = try await first.watchBatches()
        let last = try #require(all.last?.seq)
        #expect(last >= 3)
        // The same Mac reconnects (a second connection takes the watch over) and asks for what it missed.
        let second = try await daemon.connect(id: id)
        let result: HostRPC.WatchResumeResult = try await second.call(.watchResume, HostRPC.WatchResumeParams(watchID: r.watchID, epoch: r.epoch, after: 1))
        #expect(result == .init(watchID: r.watchID, epoch: r.epoch, resumed: true))
        #expect(await eventually { ((try? await second.watchBatches()) ?? []).count >= all.count - 1 })
        // A trailing FSEvents callback may add batches after the snapshot: compare the replayed prefix.
        #expect(Array(try await second.watchBatches().prefix(all.count - 1)) == Array(all.dropFirst()))
        // The new owner also gets live changes; the old connection does not.
        let before = try await first.watchBatches().count
        try write(tree, "later.txt")
        #expect(await second.waitForWatchPath(r.root + "/later.txt"))
        #expect(try await first.watchBatches().count == before)
        await first.close()
        await second.close()
    }

    @Test func watchGapBecomesRootRescan() async throws {
        // Test-only ring cap: 16 KiB, so a few dozen paths overflow it.
        let daemon = try DaemonHandle(extraEnv: ["ALLOY_HOST_WATCH_RING_CAP": "16384"])
        defer { daemon.shutdown() }
        let tree = TempDir("hsd-gap")
        let id = UUID()
        let first = try await daemon.connect(id: id)
        let r: HostRPC.WatchStartResult = try await first.call(.watch, HostRPC.WatchStartParams(root: tree.url.path))
        // One file at a time, each seen before the next, never acknowledged, until more than the ring holds has been seen.
        let name = String(repeating: "g", count: 200)
        var seenBytes = 0, i = 0
        while seenBytes <= 24 << 10 {
            let path = r.root + "/\(name)\(i)"
            FileManager.default.createFile(atPath: path, contents: nil)
            #expect(await first.waitForWatchPath(path))
            seenBytes += path.utf8.count
            i += 1
        }
        let last = try #require(try await first.watchBatches().last?.seq)
        let second = try await daemon.connect(id: id)
        let result: HostRPC.WatchResumeResult = try await second.call(.watchResume, HostRPC.WatchResumeParams(watchID: r.watchID, epoch: r.epoch, after: 0))
        #expect(result.resumed)
        #expect(await eventually { ((try? await second.watchBatches()) ?? []).count >= 1 })
        let got = try await second.watchBatches()
        #expect(got.map(\.paths) == [[r.root + "/"]])
        #expect(try #require(got.first).seq > last)
        await first.close()
        await second.close()
    }

    @Test func resumeAcrossDaemonRestartRescans() async throws {
        let first = try DaemonHandle()
        defer { first.shutdown() }
        let tree = TempDir("hsd-restart")
        let id = UUID()
        let old = try await first.connect(id: id)
        let r: HostRPC.WatchStartResult = try await old.call(.watch, HostRPC.WatchStartParams(root: tree.url.path))
        try write(tree, "a.txt")
        #expect(await old.waitForWatchPath(r.root + "/a.txt"))
        // A real restart: the daemon exits, a new one starts on the same home and hands out watch ids from 1 again.
        let _: HostRPC.Empty = try await old.call(.stop, HostRPC.Empty())
        #expect(first.waitExit() != nil)
        await old.close()
        let second = try DaemonHandle(sharing: first)
        defer { second.shutdown() }
        let client = try await second.connect(id: id)
        // The new daemon's first watch takes id 1 again: the old id now names someone else's watch with another epoch.
        let other = TempDir("hsd-restart-other")
        let occupant: HostRPC.WatchStartResult = try await client.call(.watch, HostRPC.WatchStartParams(root: other.url.path))
        #expect(occupant.watchID == r.watchID && occupant.epoch != r.epoch)
        let withoutRoot = await client.failure(.watchResume, HostRPC.WatchResumeParams(watchID: r.watchID, epoch: r.epoch, after: 1))
        #expect(withoutRoot?.code == HostRPC.ErrorCode.unknownWatch.rawValue)
        let result: HostRPC.WatchResumeResult = try await client.call(
            .watchResume, HostRPC.WatchResumeParams(watchID: r.watchID, epoch: r.epoch, after: 1, root: tree.url.path))
        #expect(!result.resumed)
        #expect(result.watchID != occupant.watchID)
        #expect(await eventually { ((try? await client.watchBatches()) ?? []).contains { $0.watchID == result.watchID } })
        let batch = try #require(try await client.watchBatches().first { $0.watchID == result.watchID })
        #expect(batch.seq == 1 && batch.paths == [r.root + "/"])
        #expect(try await client.watchBatches().allSatisfy { $0.paths != [FileWatchPaths.realPath(other.url) + "/"] })  // never the occupant's root
        // The fresh watch is live.
        try write(tree, "b.txt")
        #expect(await client.waitForWatchPath(r.root + "/b.txt"))
        await client.close()
    }

    @Test func resumeAheadOfLastSeqIsAGap() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = TempDir("hsd-ahead")
        let id = UUID()
        let first = try await daemon.connect(id: id)
        let r: HostRPC.WatchStartResult = try await first.call(.watch, HostRPC.WatchStartParams(root: tree.url.path))
        try write(tree, "a.txt")
        #expect(await first.waitForWatchPath(r.root + "/a.txt"))
        let last = try #require(try await first.watchBatches().last?.seq)
        let second = try await daemon.connect(id: id)
        let result: HostRPC.WatchResumeResult = try await second.call(.watchResume, HostRPC.WatchResumeParams(watchID: r.watchID, epoch: r.epoch, after: last + 10))
        #expect(result.resumed)
        #expect(await eventually { ((try? await second.watchBatches()) ?? []).count == 1 })
        let batch = try #require(try await second.watchBatches().first)
        #expect(batch.paths == [r.root + "/"] && batch.seq == last + 1)
        await first.close()
        await second.close()
    }

    /// `ALLOY_HOST_WATCH_GRACE` (seconds, test only) shortens the 60 s a watch outlives its last connection.
    @Test func watchStopsAfterDetachGrace() async throws {
        let daemon = try DaemonHandle(extraEnv: ["ALLOY_HOST_WATCH_GRACE": "0.4"])
        defer { daemon.shutdown() }
        let tree = TempDir("hsd-grace")
        let id = UUID()
        let first = try await daemon.connect(id: id)
        let r: HostRPC.WatchStartResult = try await first.call(.watch, HostRPC.WatchStartParams(root: tree.url.path))
        await first.close()
        // Inside the grace the watch is still there.
        let second = try await daemon.connect(id: id)
        let kept: HostRPC.WatchResumeResult = try await second.call(
            .watchResume, HostRPC.WatchResumeParams(watchID: r.watchID, epoch: r.epoch, after: 0, root: tree.url.path))
        #expect(kept.resumed)
        await second.close()
        try await Task.sleep(for: .seconds(1.5))
        // Past it, the watch is gone: a resume starts a fresh one.
        let third = try await daemon.connect(id: id)
        let gone: HostRPC.WatchResumeResult = try await third.call(
            .watchResume, HostRPC.WatchResumeParams(watchID: r.watchID, epoch: r.epoch, after: 0, root: tree.url.path))
        #expect(!gone.resumed)
        await third.close()
    }

    private func searchTree() throws -> TempDir {
        let tree = TempDir("hsd-search")
        try write(tree, "a.txt", "needle one\n")
        try write(tree, "b.txt", "needle two\n")
        try write(tree, "skip.txt", "needle three\n")
        return tree
    }

    private func searchParams(_ tree: TempDir, exclude: [String] = []) -> HostRPC.SearchStartParams {
        .init(root: tree.url.path, query: SearchQuery(text: "needle"), paths: .init(inline: ["a.txt", "b.txt", "skip.txt"]),
              exclude: .init(inline: exclude), indexTruncated: false, maxResults: 100)
    }

    @Test func searchStreamsBatchesAndFinishes() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = try searchTree()
        let client = try await daemon.connect()
        let r: HostRPC.SearchStartResult = try await client.call(.search, searchParams(tree))
        #expect(await client.waitForFinishedSearch())
        let got = try await client.searchBatches()
        #expect(got.allSatisfy { $0.searchID == r.searchID })
        #expect(got.flatMap(\.batch.files).map(\.path) == ["a.txt", "b.txt", "skip.txt"])
        #expect(got.last?.batch.finished?.totalFiles == 3)
        await client.close()
    }

    @Test func searchExcludesGivenPaths() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = try searchTree()
        let client = try await daemon.connect()
        let _: HostRPC.SearchStartResult = try await client.call(.search, searchParams(tree, exclude: ["skip.txt"]))
        #expect(await client.waitForFinishedSearch())
        #expect(try await client.searchBatches().flatMap(\.batch.files).map(\.path) == ["a.txt", "b.txt"])
        await client.close()
    }

    @Test func searchCancelStopsWork() async throws {
        // Test-only probe: the daemon writes how many scans are entered (and parked) into this file.
        let probeDir = TempDir("hsd-probe")
        let probe = probeDir.file("scans").path
        let daemon = try DaemonHandle(extraEnv: ["ALLOY_HOST_SEARCH_SCAN_PROBE": probe])
        defer { daemon.shutdown() }
        let tree = try searchTree()
        let client = try await daemon.connect()
        @Sendable func scans() -> Int { (try? String(contentsOfFile: probe, encoding: .utf8)).flatMap { Int($0) } ?? 0 }
        let r: HostRPC.SearchStartResult = try await client.call(.search, searchParams(tree))
        #expect(await eventually { scans() > 0 })
        let _: HostRPC.Empty = try await client.call(.searchCancel, HostRPC.SearchCancelParams(searchID: r.searchID))
        #expect(await eventually { scans() == 0 })
        #expect(FileManager.default.fileExists(atPath: probe))
        #expect(try await client.searchBatches().allSatisfy { $0.batch.finished == nil })
        await client.close()
    }

    @Test func startResponseArrivesBeforeFirstBatch() async throws {
        let daemon = try DaemonHandle()
        defer { daemon.shutdown() }
        let tree = try searchTree()
        // watch.resume of an unknown watch queues its rescan batch at once; search.start has results at once.
        let client = try await daemon.connect(tapWire: true)
        let w: HostRPC.WatchResumeResult = try await client.call(
            .watchResume, HostRPC.WatchResumeParams(watchID: 77, epoch: 1, after: 0, root: tree.url.path))
        #expect(!w.resumed)
        #expect(await eventually { ((try? await client.watchBatches()) ?? []).count == 1 })
        let _: HostRPC.SearchStartResult = try await client.call(.search, searchParams(tree))
        #expect(await client.waitForFinishedSearch())
        let wire = client.wire.withLock { $0 }
        let resumeReply = try #require(wire.range(of: "\"resumed\""))
        let firstBatch = try #require(wire.range(of: "\"method\":\"watch.batch\""))
        #expect(resumeReply.lowerBound < firstBatch.lowerBound)
        let searchReply = try #require(wire.range(of: "\"result\":{\"searchID\""))
        let firstSearchBatch = try #require(wire.range(of: "\"method\":\"search.batch\""))
        #expect(searchReply.lowerBound < firstSearchBatch.lowerBound)
        // A start response is also ahead of its watch's batches.
        let start: HostRPC.WatchStartResult = try await client.call(.watch, HostRPC.WatchStartParams(root: tree.url.path))
        try write(tree, "late.txt")
        #expect(await client.waitForWatchPath(start.root + "/late.txt"))
        let wire2 = client.wire.withLock { $0 }
        let startReply = try #require(wire2.range(of: "\"epoch\":\(start.epoch)"))
        let lateBatch = try #require(wire2.range(of: "late.txt"))
        #expect(startReply.lowerBound < lateBatch.lowerBound)
        await client.close()
    }
}
