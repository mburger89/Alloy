#if os(Linux)
import AlloyTestSupport
import Foundation
import Testing
@testable import AlloyCore

/// The inotify file watcher on a real disk. Limits and overflow are injected through `InotifyKernel`; no sysctl is touched.
@Suite(.serialized) struct InotifySourceTests {
    /// Consumes a source's stream on a task and keeps every batch.
    final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var batches: [[String]] = []
        private var done = false
        private var task: Task<Void, Never>?
        init(_ stream: AsyncStream<[String]>) {
            task = Task { [self] in
                for await batch in stream { append(batch) }
                finish()
            }
        }
        private func append(_ b: [String]) { lock.lock(); batches.append(b); lock.unlock() }
        private func finish() { lock.lock(); done = true; lock.unlock() }
        var all: [[String]] { lock.lock(); defer { lock.unlock() }; return batches }
        var paths: [String] { all.flatMap { $0 } }
        var finished: Bool { lock.lock(); defer { lock.unlock() }; return done }
        func count(of path: String) -> Int { paths.filter { $0 == path }.count }
        func cancel() { task?.cancel() }
        /// True once `path` has been reported, polling up to `seconds`.
        func waitFor(_ path: String, seconds: Double = 5) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if paths.contains(path) { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return paths.contains(path)
        }
        func mark() -> Int { all.count }
        func batchesSince(_ mark: Int) -> [[String]] { Array(all.dropFirst(mark)) }
    }

    /// A temp dir holding `root` (the watched directory); the real path, since that is what a watcher reports.
    struct Fixture {
        let base = TempDir("inotify")
        let root: String
        init() throws {
            let r = base.url.appendingPathComponent("root")
            try FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
            root = FileWatchPaths.realPath(r)
        }
        func path(_ rel: String) -> String { root + "/" + rel }
        func mkdir(_ rel: String) throws { try FileManager.default.createDirectory(atPath: path(rel), withIntermediateDirectories: true) }
        func write(_ rel: String, _ text: String = "x") throws { try text.write(toFile: path(rel), atomically: false, encoding: .utf8) }
        var url: URL { URL(fileURLWithPath: root) }
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }


    @Test(.timeLimit(.minutes(1))) func reportsFileWriteInNestedDir() async throws {
        let f = try Fixture()
        try f.mkdir("a/b")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try f.write("a/b/x.txt")
        #expect(await c.waitFor(f.path("a/b/x.txt")))
    }

    @Test(.timeLimit(.minutes(1))) func newDirFilledImmediatelyIsReported() async throws {
        let f = try Fixture()
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "mkdir -p a/b && touch a/b/c"]
        p.currentDirectoryURL = f.url
        try p.run(); p.waitUntilExit()
        #expect(await c.waitFor(f.path("a/b/c")))
    }

    @Test(.timeLimit(.minutes(1))) func renameReportsBothPaths() async throws {
        let f = try Fixture()
        try f.write("old.txt")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try FileManager.default.moveItem(atPath: f.path("old.txt"), toPath: f.path("new.txt"))
        #expect(await c.waitFor(f.path("old.txt")))
        #expect(await c.waitFor(f.path("new.txt")))
    }

    @Test(.timeLimit(.minutes(1))) func ignoredDirsAreSilent() async throws {
        let f = try Fixture()
        try f.mkdir("node_modules/x"); try f.mkdir(".build/y"); try f.mkdir(".swiftpm/z")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try f.write("node_modules/x/a.js"); try f.write(".build/y/a.o"); try f.write(".swiftpm/z/a")
        // A directory created later under an ignored name is not watched either.
        try f.mkdir("sub/node_modules"); try f.write("sub/node_modules/b.js")
        try await Task.sleep(for: .milliseconds(400))
        #expect(!c.paths.contains { $0.contains("node_modules/x") || $0.contains(".build") || $0.contains(".swiftpm") || $0.hasSuffix("b.js") })
    }

    @Test(.timeLimit(.minutes(1))) func gitDirIsForwarded() async throws {
        let f = try Fixture()
        try f.mkdir(".git")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try f.write(".git/HEAD")
        #expect(await c.waitFor(f.path(".git/HEAD")))
    }

    @Test(.timeLimit(.minutes(1))) func projectUnderNodeModulesStillReports() async throws {
        let base = TempDir("inotify-nm")
        let dir = base.url.appendingPathComponent("node_modules/proj")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let real = FileWatchPaths.realPath(dir)
        let c = Collector(InotifySource(root: dir).changes()); defer { c.cancel() }
        try "x".write(toFile: real + "/a.txt", atomically: false, encoding: .utf8)
        #expect(await c.waitFor(real + "/a.txt"))
    }

    @Test(.timeLimit(.minutes(1))) func directoriesAreReportedOnlyWhenRemovedOrRenamed() async throws {
        let f = try Fixture()
        try f.mkdir("keep"); try f.mkdir("gone")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try f.mkdir("fresh")                      // creation: not reported
        try FileManager.default.removeItem(atPath: f.path("gone"))
        #expect(await c.waitFor(f.path("gone") + "/"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(!c.paths.contains(f.path("fresh")) && !c.paths.contains(f.path("fresh") + "/"))
    }

    @Test(.timeLimit(.minutes(1))) func writeInAnExistingSubdirRightAfterStartIsReported() async throws {
        let f = try Fixture()
        try f.mkdir("a/b/c")
        let source = InotifySource(root: f.url)
        let c = Collector(source.changes()); defer { c.cancel() }
        try f.write("a/b/c/now.txt")              // no wait between changes() returning and the write
        #expect(await c.waitFor(f.path("a/b/c/now.txt")))
    }

    @Test(.timeLimit(.minutes(2))) func largeTreeStartsWithOneMarkerAndIsLive() async throws {
        let f = try Fixture()
        for i in 0..<1100 { try f.mkdir("d\(i)/leaf") }   // 2,201 directories with the root: more than the first walk's 1,000
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        #expect(await c.waitFor(f.root + "/", seconds: 30))
        try await Task.sleep(for: .milliseconds(300))
        #expect(c.count(of: f.root + "/") == 1)
        try f.write("d1099/leaf/late.txt")
        #expect(await c.waitFor(f.path("d1099/leaf/late.txt")))
        try f.write("d0/leaf/early.txt")
        #expect(await c.waitFor(f.path("d0/leaf/early.txt")))
        #expect(c.count(of: f.root + "/") == 1)
    }

    @Test(.timeLimit(.minutes(1))) func smallTreeStartsWithoutAMarker() async throws {
        let f = try Fixture()
        try f.mkdir("a/b")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try await Task.sleep(for: .milliseconds(400))
        #expect(c.paths.isEmpty)
    }

    /// Wraps the real kernel, with switches the test flips.
    final class Switches: @unchecked Sendable {
        private let lock = NSLock()
        private var _injectOverflow = false, _swallow = false
        var injectOverflow: Bool { get { lock.lock(); defer { lock.unlock() }; return _injectOverflow } set { lock.lock(); _injectOverflow = newValue; lock.unlock() } }
        var swallow: Bool { get { lock.lock(); defer { lock.unlock() }; return _swallow } set { lock.lock(); _swallow = newValue; lock.unlock() } }
        /// The real kernel, except that `read` can yield one IN_Q_OVERFLOW or drop what it reads.
        var kernel: InotifyKernel {
            var k = InotifyKernel.real
            let real = k.read
            k.read = { [self] fd, buf, cap in
                if injectOverflow {
                    injectOverflow = false
                    // struct inotify_event { int wd = -1; uint32 mask = IN_Q_OVERFLOW; uint32 cookie = 0; uint32 len = 0 }
                    let words: [UInt32] = [UInt32(bitPattern: -1), 0x4000, 0, 0]
                    words.withUnsafeBytes { buf.copyMemory(from: $0.baseAddress!, byteCount: 16) }
                    return 16
                }
                let n = real(fd, buf, cap)
                if swallow && n > 0 { return -Int(EAGAIN) }
                return n
            }
            return k
        }
    }

    @Test(.timeLimit(.minutes(1))) func overflowBecomesRescan() async throws {
        let f = try Fixture()
        let sw = Switches()
        let c = Collector(InotifySource(root: f.url, kernel: sw.kernel).changes()); defer { c.cancel() }
        sw.injectOverflow = true
        try f.write("trigger.txt")
        #expect(await c.waitFor(f.root + "/"))
    }

    @Test(.timeLimit(.minutes(1))) func overflowRewatchesDirectoriesWhoseCreateEventWasLost() async throws {
        let f = try Fixture()
        let sw = Switches()
        let c = Collector(InotifySource(root: f.url, kernel: sw.kernel).changes()); defer { c.cancel() }
        sw.swallow = true
        try f.mkdir("lost/deep")                  // its create events are dropped, so nothing watches it
        try await Task.sleep(for: .milliseconds(300))
        sw.swallow = false
        sw.injectOverflow = true
        try f.write("trigger.txt")
        #expect(await c.waitFor(f.root + "/"))
        try f.write("lost/deep/after.txt")
        #expect(await c.waitFor(f.path("lost/deep/after.txt")))
    }

    @Test(.timeLimit(.minutes(1))) func watchLimitBecomesRescan() async throws {
        let f = try Fixture()
        for i in 0..<5 { try f.mkdir("d\(i)") }
        let lines = Lines()
        var k = InotifyKernel.real
        let real = k.addWatch
        let count = Counter()
        k.addWatch = { fd, path, mask in count.next() < 3 ? real(fd, path, mask) : -Int32(ENOSPC) }
        let c = Collector(InotifySource(root: f.url, kernel: k, log: { lines.add($0) }).changes()); defer { c.cancel() }
        #expect(await c.waitFor(f.root + "/"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(c.count(of: f.root + "/") == 1)
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.contains("max_user_watches") == true)
        // The watches that exist keep working.
        try f.write("ok.txt")   // the root's watch was the first one added
        #expect(await c.waitFor(f.path("ok.txt")))
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n - 1 }
    }

    @Test(.timeLimit(.minutes(1))) func instanceLimitBecomesRescan() async throws {
        let f = try Fixture()
        let lines = Lines()
        var k = InotifyKernel.real
        k.initInstance = { -Int32(EMFILE) }
        let c = Collector(InotifySource(root: f.url, kernel: k, log: { lines.add($0) }).changes()); defer { c.cancel() }
        #expect(await c.waitFor(f.root + "/"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(c.count(of: f.root + "/") == 1)
        #expect(!c.finished)
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.contains("max_user_instances") == true)
    }

    @Test(.timeLimit(.minutes(1))) func renamedDirectoryReportsNewPathsAfterwards() async throws {
        let f = try Fixture()
        try f.mkdir("a/sub"); try f.write("a/sub/held.txt")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try FileManager.default.moveItem(atPath: f.path("a"), toPath: f.path("b"))
        #expect(await c.waitFor(f.path("b/sub/held.txt")))   // the entries it already holds
        #expect(await c.waitFor(f.path("a") + "/"))
        #expect(await c.waitFor(f.path("b") + "/"))
        let m = c.mark()
        try f.write("b/sub/new.txt")
        #expect(await c.waitFor(f.path("b/sub/new.txt")))
        #expect(!c.batchesSince(m).flatMap { $0 }.contains { $0.hasPrefix(f.path("a")) })
    }

    @Test(.timeLimit(.minutes(1))) func movedOutDirectoryStopsReporting() async throws {
        let f = try Fixture()
        try f.mkdir("d/inner")
        let outside = f.base.url.appendingPathComponent("outside").path
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try FileManager.default.moveItem(atPath: f.path("d"), toPath: outside)
        #expect(await c.waitFor(f.path("d") + "/"))
        try await Task.sleep(for: .milliseconds(200))
        let m = c.mark()
        try "x".write(toFile: outside + "/inner/f.txt", atomically: false, encoding: .utf8)
        try await Task.sleep(for: .milliseconds(400))
        #expect(c.batchesSince(m).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func directoryMovedFromIgnoredNameStartsReporting() async throws {
        let f = try Fixture()
        try f.mkdir("node_modules/pkg"); try f.write("node_modules/pkg/in.js")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try FileManager.default.moveItem(atPath: f.path("node_modules/pkg"), toPath: f.path("pkg"))
        #expect(await c.waitFor(f.path("pkg/in.js")))
        try f.write("pkg/more.js")
        #expect(await c.waitFor(f.path("pkg/more.js")))
    }

    @Test(.timeLimit(.minutes(1))) func symlinkCycleDoesNotLoop() async throws {
        let f = try Fixture()
        try f.mkdir("a")
        try FileManager.default.createSymbolicLink(atPath: f.path("a/loop"), withDestinationPath: f.root)
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try f.write("a/f.txt")
        #expect(await c.waitFor(f.path("a/f.txt")))
        try FileManager.default.createSymbolicLink(atPath: f.path("a/l2"), withDestinationPath: f.path("a"))
        #expect(await c.waitFor(f.path("a/l2")))
        // Nothing below the link is watched or reported.
        #expect(!c.paths.contains { $0.contains("/loop/") })
    }

    @Test(.timeLimit(.minutes(1))) func rootDeletedSendsOneMarker() async throws {
        let f = try Fixture()
        try f.mkdir("a")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try FileManager.default.removeItem(atPath: f.root)
        #expect(await c.waitFor(f.root + "/"))
        try await Task.sleep(for: .milliseconds(500))
        #expect(c.count(of: f.root + "/") == 1)
        #expect(!c.finished)
    }

    @Test(.timeLimit(.minutes(2))) func cancellingWhileEventsArriveDoesNotDeadlock() async throws {
        let f = try Fixture()
        try f.mkdir("a")
        for round in 0..<20 {
            let source = InotifySource(root: f.url)
            let stop = StopFlag()
            let writer = Thread {
                var i = 0
                while !stop.value { try? "x\(i)".write(toFile: f.path("a/f\(i % 5).txt"), atomically: false, encoding: .utf8); i += 1 }
            }
            writer.start()
            var seen = 0
            for await _ in source.changes() { seen += 1; if seen >= 2 { break } }   // leaving the loop terminates the stream
            stop.value = true
            #expect(seen >= 1, "round \(round)")
        }
    }

    final class StopFlag: @unchecked Sendable {
        private let lock = NSLock(); private var v = false
        var value: Bool { get { lock.lock(); defer { lock.unlock() }; return v } set { lock.lock(); v = newValue; lock.unlock() } }
    }

    @Test(.timeLimit(.minutes(1))) func childDoesNotInheritTheInotifyDescriptor() async throws {
        let f = try Fixture()
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/ls")
        p.arguments = ["-l", "/proc/self/fd"]
        p.standardOutput = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        #expect(!text.isEmpty && !text.contains("inotify"), Comment(rawValue: text))
    }

    @Test(.timeLimit(.minutes(1))) func stoppingClosesTheDescriptorOnce() async throws {
        let f = try Fixture()
        let opened = Counter()
        var k = InotifyKernel.real
        let realInit = k.initInstance
        k.initInstance = { _ = opened.next(); return realInit() }
        for _ in 0..<100 where inotifyDescriptors() > 0 { try await Task.sleep(for: .milliseconds(50)) }   // earlier tests' streams
        let before = inotifyDescriptors()
        do {
            let c = Collector(InotifySource(root: f.url, kernel: k).changes())
            try await Task.sleep(for: .milliseconds(100))
            #expect(inotifyDescriptors() == before + 1)
            c.cancel()
            _ = await c.waitFor("/never", seconds: 0.5)
        }
        for _ in 0..<50 where inotifyDescriptors() > before { try await Task.sleep(for: .milliseconds(50)) }
        #expect(inotifyDescriptors() == before)
        #expect(opened.next() == 1)   // one instance was made
    }

    /// The inotify instances this process holds open.
    func inotifyDescriptors() -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? []
        return names.filter { (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/" + $0))?.contains("inotify") == true }.count
    }

    /// Not a pass/fail guard on the exact figure: it prints the private memory one watch costs on 20,000 directories, with the
    /// kernel's part (not in our process) replaced by a fake `addWatch`, and fails above a generous ceiling.
    @Test(.timeLimit(.minutes(5))) func watchTableMemoryFor20000Directories() async throws {
        let f = try Fixture()
        for i in 0..<200 { for j in 0..<100 { try f.mkdir("project-directory-\(i)/subdirectory-\(j)") } }
        var k = InotifyKernel.real
        let next = Counter()
        k.addWatch = { _, _, _ in Int32(next.next() + 1) }
        let before = privateKB()
        let source = InotifySource(root: f.url, firstWalkLimit: 100_000, kernel: k)
        let stream = source.changes()
        let after = privateKB()
        let figure = "inotify watch table, 20,201 directories: private memory +\(after - before) kB (\((after - before) * 1024 / 20_201) bytes per directory)"
        if ProcessInfo.processInfo.environment["ALLOY_PRINT_MEMORY"] != nil { print(figure) }   // opt-in: the suite's output stays clean
        #expect(after - before < 6_000, Comment(rawValue: figure))
        withExtendedLifetime(stream) {}
    }

    // MARK: Ordering, cap, split moves, replacement, permissions, start races (fix round 1)

    /// The real kernel, with a hook around `addWatch` for one path: `before` runs just before the real call, `after` just after.
    final class AddHook: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        let path: String
        let before: @Sendable () -> Void, after: @Sendable () -> Void
        init(path: String, before: @escaping @Sendable () -> Void = {}, after: @escaping @Sendable () -> Void = {}) {
            self.path = path; self.before = before; self.after = after
        }
        private func firstTime() -> Bool { lock.lock(); defer { lock.unlock() }; let first = !fired; fired = true; return first }
        var kernel: InotifyKernel {
            var k = InotifyKernel.real
            let real = k.addWatch
            k.addWatch = { [self] fd, p, mask in
                guard p == path, firstTime() else { return real(fd, p, mask) }
                before()
                let wd = real(fd, p, mask)
                after()
                return wd
            }
            return k
        }
    }

    static func touch(_ path: String) { FileManager.default.createFile(atPath: path, contents: nil) }

    /// Contract: a new directory is watched first and listed second, so a file made before the watch exists is in the listing, and
    /// a directory made before the watch exists is listed and watched too.
    @Test(.timeLimit(.minutes(1))) func newDirectoryFilledBeforeItsWatchIsListed() async throws {
        let f = try Fixture()
        let dir = f.path("a")
        let hook = AddHook(path: dir, before: {
            Self.touch(dir + "/early.txt")
            try? FileManager.default.createDirectory(atPath: dir + "/inner", withIntermediateDirectories: true)
        })
        let c = Collector(InotifySource(root: f.url, kernel: hook.kernel).changes()); defer { c.cancel() }
        try f.mkdir("a")
        #expect(await c.waitFor(dir + "/early.txt"))
        try f.write("a/inner/f.txt")        // the directory made before the watch is watched as well
        #expect(await c.waitFor(dir + "/inner/f.txt"))
    }

    /// A file made right after the watch was added is reported, whether as an event or as a listing entry.
    @Test(.timeLimit(.minutes(1))) func newDirectoryFilledRightAfterItsWatchIsReported() async throws {
        let f = try Fixture()
        let dir = f.path("a")
        let hook = AddHook(path: dir, after: { Self.touch(dir + "/late.txt") })
        let c = Collector(InotifySource(root: f.url, kernel: hook.kernel).changes()); defer { c.cancel() }
        try f.mkdir("a")
        #expect(await c.waitFor(dir + "/late.txt"))
    }

    /// First walk: a directory made in a subdirectory before that subdirectory's watch exists is found by the listing that follows
    /// the watch, so a later write in it is reported. (What was made before `changes()` returned is not reported: it is not a change.)
    @Test(.timeLimit(.minutes(1))) func firstWalkWatchesBeforeItLists() async throws {
        let f = try Fixture()
        try f.mkdir("sub")
        let sub = f.path("sub")
        let hook = AddHook(path: sub, before: { try? FileManager.default.createDirectory(atPath: sub + "/made", withIntermediateDirectories: true) })
        let c = Collector(InotifySource(root: f.url, kernel: hook.kernel).changes()); defer { c.cancel() }
        try f.write("sub/made/f.txt")
        #expect(await c.waitFor(sub + "/made/f.txt"))
    }

    /// First walk: a file made right after a directory's watch was added is reported (the watch exists, so it counts).
    @Test(.timeLimit(.minutes(1))) func firstWalkFileRightAfterWatchIsReported() async throws {
        let f = try Fixture()
        try f.mkdir("sub")
        let sub = f.path("sub")
        let hook = AddHook(path: sub, after: { Self.touch(sub + "/late.txt") })
        let c = Collector(InotifySource(root: f.url, kernel: hook.kernel).changes()); defer { c.cancel() }
        #expect(await c.waitFor(sub + "/late.txt"))
    }

    @Test(.timeLimit(.minutes(2))) func moreThanTenThousandPathsInOneBatchBecomeARescan() async throws {
        let f = try Fixture()
        try f.mkdir("many")
        // A long latency keeps the whole burst in one batch.
        let c = Collector(InotifySource(root: f.url, latency: 4).changes()); defer { c.cancel() }
        for i in 0..<10_001 { Self.touch(f.path("many/f\(i)")) }
        #expect(await c.waitFor(f.root + "/", seconds: 20))
        #expect(c.all.allSatisfy { $0.count <= 10_001 })     // the paths were dropped, not all kept beside the marker
        #expect(!c.finished)
        Self.touch(f.path("many/after.txt"))                  // the stream lives on
        #expect(await c.waitFor(f.path("many/after.txt"), seconds: 20))
    }

    /// Reads that hold back every MOVED_TO record (and what follows it) while `enabled`, and hand it over in a later read.
    final class SplitReads: @unchecked Sendable {
        private let lock = NSLock()
        private var stash: [UInt8] = []
        private var _enabled = false
        var enabled: Bool { get { lock.lock(); defer { lock.unlock() }; return _enabled } set { lock.lock(); _enabled = newValue; lock.unlock() } }
        var kernel: InotifyKernel {
            var k = InotifyKernel.real
            let real = k.read
            k.read = { [self] fd, buf, cap in
                lock.lock(); defer { lock.unlock() }
                if !stash.isEmpty {
                    guard !_enabled else { return -Int(EAGAIN) }
                    let n = stash.count
                    stash.withUnsafeBytes { buf.copyMemory(from: $0.baseAddress!, byteCount: n) }
                    stash = []
                    return n
                }
                let n = real(fd, buf, cap)
                guard _enabled, n > 0 else { return n }
                var offset = 0
                while offset < n {
                    if buf.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self) & 0x80 != 0 { break }   // IN_MOVED_TO
                    offset += 16 + Int(buf.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self))
                }
                guard offset < n else { return n }
                stash = Array(UnsafeRawBufferPointer(start: buf + offset, count: n - offset))
                return offset == 0 ? -Int(EAGAIN) : offset
            }
            return k
        }
    }

    @Test(.timeLimit(.minutes(1))) func movedFromAndMovedToInSeparateReads() async throws {
        let f = try Fixture()
        try f.mkdir("a/sub"); try f.write("a/sub/held.txt")
        let split = SplitReads()
        let c = Collector(InotifySource(root: f.url, kernel: split.kernel).changes()); defer { c.cancel() }
        split.enabled = true
        try FileManager.default.moveItem(atPath: f.path("a"), toPath: f.path("b"))
        #expect(await c.waitFor(f.path("a") + "/"))                      // the first half alone
        try await Task.sleep(for: .milliseconds(300))
        #expect(!c.paths.contains(f.path("b") + "/"))
        split.enabled = false
        try f.write("trigger.txt")                                       // wakes the reader, which then gets the second half
        #expect(await c.waitFor(f.path("b") + "/"))
        #expect(await c.waitFor(f.path("b/sub/held.txt")))
        try f.write("b/sub/new.txt")
        #expect(await c.waitFor(f.path("b/sub/new.txt")))
    }

    @Test(.timeLimit(.minutes(1))) func directoryRenamedOverAnEmptyOneKeepsReporting() async throws {
        let f = try Fixture()
        try f.mkdir("d"); try f.mkdir("other/inner"); try f.write("other/x.txt")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try FileManager.default.removeItem(atPath: f.path("d"))          // rename(2) over an empty directory, as `mv -T` does
        _ = rename(f.path("other"), f.path("d"))
        #expect(await c.waitFor(f.path("d/x.txt")))
        try await Task.sleep(for: .milliseconds(200))
        let m = c.mark()
        try f.write("d/y.txt"); try f.write("d/inner/z.txt")
        #expect(await c.waitFor(f.path("d/y.txt")))
        #expect(await c.waitFor(f.path("d/inner/z.txt")))
        #expect(!c.batchesSince(m).flatMap { $0 }.contains { $0.hasPrefix(f.path("other")) })
    }

    @Test(.timeLimit(.minutes(1))) func directoryRenamedDirectlyOverAnEmptyOne() async throws {
        let f = try Fixture()
        try f.mkdir("d"); try f.mkdir("other"); try f.write("other/x.txt")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        #expect(rename(f.path("other"), f.path("d")) == 0)               // d (empty) is replaced in one step
        #expect(await c.waitFor(f.path("d/x.txt")))
        try f.write("d/y.txt")
        #expect(await c.waitFor(f.path("d/y.txt")))
    }

    @Test(.timeLimit(.minutes(1))) func directoryRemovedAndRecreatedAtOnceIsWatched() async throws {
        let f = try Fixture()
        try f.mkdir("d/inner")
        let c = Collector(InotifySource(root: f.url).changes()); defer { c.cancel() }
        try FileManager.default.removeItem(atPath: f.path("d"))
        try f.mkdir("d")
        try f.write("d/first.txt")
        #expect(await c.waitFor(f.path("d/first.txt")))
        try await Task.sleep(for: .milliseconds(200))
        try f.write("d/second.txt")
        #expect(await c.waitFor(f.path("d/second.txt")))
    }

    @Test(.timeLimit(.minutes(1))) func unreadableDirectoryLogsOnceAndTheRestIsLive() async throws {
        let f = try Fixture()
        try f.mkdir("locked1"); try f.mkdir("locked2"); try f.mkdir("open")
        for d in ["locked1", "locked2"] { chmod(f.path(d), 0o000) }
        defer { for d in ["locked1", "locked2"] { chmod(f.path(d), 0o755) } }
        try #require(access(f.path("locked1"), R_OK) != 0, "the test must not run as root")
        let lines = Lines()
        let c = Collector(InotifySource(root: f.url, log: { lines.add($0) }).changes()); defer { c.cancel() }
        try f.write("open/ok.txt")
        #expect(await c.waitFor(f.path("open/ok.txt")))
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.contains("permission denied") == true)
    }

    /// The first walk runs on the caller's thread while the flush timer may fire: a slow walk that hits the limit must still give
    /// exactly one marker, and none of the batch state may be touched from two threads.
    @Test(.timeLimit(.minutes(1))) func slowFirstWalkHittingTheLimitGivesOneMarker() async throws {
        let f = try Fixture()
        for i in 0..<4 { try f.mkdir("d\(i)") }
        let lines = Lines()
        let count = Counter()
        var k = InotifyKernel.real
        let real = k.addWatch
        k.addWatch = { fd, path, mask in
            if count.next() == 0 { return real(fd, path, mask) }     // the root
            Thread.sleep(forTimeInterval: 0.15)                       // longer than the 0.1 s flush delay
            return -Int32(ENOSPC)
        }
        let source = InotifySource(root: f.url, kernel: k, log: { lines.add($0) })
        let c = Collector(source.changes()); defer { c.cancel() }
        #expect(await c.waitFor(f.root + "/"))
        try await Task.sleep(for: .milliseconds(500))
        #expect(c.count(of: f.root + "/") == 1)
        #expect(lines.all.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func missingRootGivesOneMarkerAndOneLogLine() async throws {
        let f = try Fixture()
        let missing = URL(fileURLWithPath: f.root + "/not-there")
        let lines = Lines()
        let c = Collector(InotifySource(root: missing, log: { lines.add($0) }).changes()); defer { c.cancel() }
        #expect(await c.waitFor(f.root + "/not-there/"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(c.count(of: f.root + "/not-there/") == 1)
        #expect(lines.all.count == 1)
        #expect(!c.finished)
    }

    @Test(.timeLimit(.minutes(1))) func rootLostDuringABackgroundWalkGivesOneMarker() async throws {
        let f = try Fixture()
        for i in 0..<30 { try f.mkdir("d\(i)/e") }
        let gate = Counter()
        var k = InotifyKernel.real
        let real = k.addWatch
        // Slows every watch after the first walk's 5, so the background walk is still going when the root goes.
        k.addWatch = { fd, path, mask in
            if gate.next() >= 5 { Thread.sleep(forTimeInterval: 0.02) }
            return real(fd, path, mask)
        }
        let c = Collector(InotifySource(root: f.url, firstWalkLimit: 5, kernel: k).changes()); defer { c.cancel() }
        try FileManager.default.removeItem(atPath: f.root)
        #expect(await c.waitFor(f.root + "/"))
        try await Task.sleep(for: .milliseconds(800))
        #expect(c.count(of: f.root + "/") == 1)
    }

    func privateKB() -> Int {
        guard let text = try? String(contentsOfFile: "/proc/self/smaps_rollup", encoding: .utf8) else { return 0 }
        var total = 0
        for line in text.split(separator: "\n") where line.hasPrefix("Private_Clean:") || line.hasPrefix("Private_Dirty:") {
            total += Int(line.split(separator: " ").dropFirst().first ?? "0") ?? 0
        }
        return total
    }
}
#endif
