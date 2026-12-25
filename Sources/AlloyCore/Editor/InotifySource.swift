#if os(Linux)
import Dispatch
import Foundation

/// The kernel calls the watcher makes, so a test can inject a full watch table, an exhausted instance limit, or a lost event.
/// A negative return is `-errno`.
struct InotifyKernel: Sendable {
    var initInstance: @Sendable () -> Int32
    var addWatch: @Sendable (_ fd: Int32, _ path: String, _ mask: UInt32) -> Int32
    var removeWatch: @Sendable (_ fd: Int32, _ wd: Int32) -> Void
    var read: @Sendable (_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ capacity: Int) -> Int

    static let real = InotifyKernel(
        initInstance: { inotifyInit() },
        addWatch: { inotifyAdd($0, $1, $2) },
        removeWatch: { inotifyRemove($0, $1) },
        read: { inotifyRead($0, $1, $2) })
}

// File-scope wrappers: inside `InotifyKernel` the names `read` and friends would find the closure properties first.
private func inotifyInit() -> Int32 {
    let fd = inotify_init1(Int32(InotifyABI.nonblock | InotifyABI.cloexec))
    return fd >= 0 ? fd : -errno
}
private func inotifyAdd(_ fd: Int32, _ path: String, _ mask: UInt32) -> Int32 {
    let wd = inotify_add_watch(fd, path, mask)
    return wd >= 0 ? wd : -errno
}
private func inotifyRemove(_ fd: Int32, _ wd: Int32) { _ = inotify_rm_watch(fd, wd) }
private func inotifyRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ capacity: Int) -> Int {
    let n = read(fd, buffer, capacity)
    return n >= 0 ? n : -Int(errno)
}

/// The Linux kernel's inotify ABI (`<sys/inotify.h>`), written out: glibc and musl import these macros with different Swift
/// types (some as enum cases), and the values are the same on every architecture the host runs on.
enum InotifyABI {
    static let modify: UInt32 = 0x2, attrib: UInt32 = 0x4, closeWrite: UInt32 = 0x8
    static let movedFrom: UInt32 = 0x40, movedTo: UInt32 = 0x80, create: UInt32 = 0x100, delete: UInt32 = 0x200
    static let deleteSelf: UInt32 = 0x400, moveSelf: UInt32 = 0x800
    static let unmount: UInt32 = 0x2000, queueOverflow: UInt32 = 0x4000, ignored: UInt32 = 0x8000
    static let onlyDir: UInt32 = 0x0100_0000, dontFollow: UInt32 = 0x0200_0000, isDir: UInt32 = 0x4000_0000
    static let nonblock: Int32 = 0o4000, cloexec: Int32 = 0o2000000
    /// What a directory is watched for; `onlyDir` and `dontFollow` keep a symlink (or a file that replaced the directory) out.
    static let directoryMask: UInt32 = create | delete | modify | closeWrite | movedFrom | movedTo | attrib | deleteSelf | moveSelf
        | onlyDir | dontFollow
    static let eventHeader = 16   // wd, mask, cookie, len (4 bytes each); the name follows, `len` bytes, NUL padded
}

/// inotify, with the contract of `FSEventsSource`: absolute paths in batches; files and symlinks by path; a directory only when
/// it is removed or renamed, with a trailing slash; `<root>/` when events may have been lost; `.git/` forwarded, build and
/// dependency directories dropped.
///
/// One inotify instance per stream. A watch exists on every watched directory (no recursion in the kernel), kept in a table of
/// name and parent per directory, so the table costs a few dozen bytes a directory and paths are built when an event arrives.
public final class InotifySource: FileChangeSource, @unchecked Sendable {
    let root: URL
    let latency: TimeInterval
    let firstWalkLimit: Int
    let kernel: InotifyKernel
    let log: @Sendable (String) -> Void

    /// `firstWalkLimit` is how many directories `changes()` watches before it returns; the rest is walked in the background.
    init(root: URL, latency: TimeInterval = FileWatchPaths.latency, firstWalkLimit: Int = 1000, kernel: InotifyKernel = .real,
         log: @escaping @Sendable (String) -> Void = InotifySource.defaultLog) {
        self.root = root; self.latency = latency; self.firstWalkLimit = firstWalkLimit; self.kernel = kernel; self.log = log
    }

    public convenience init(root: URL) {
        self.init(root: root, latency: FileWatchPaths.latency)
    }

    static let defaultLog: @Sendable (String) -> Void = { AlloyLog.logger(.host).error("\($0, privacy: .public)") }

    public func changes() -> AsyncStream<[String]> {
        // host-local: watches this process's own disk; a remote project watches through host.changes(root:)
        let root = FileWatchPaths.realPath(self.root)
        return AsyncStream { continuation in
            let engine = Engine(root: root, latency: latency, firstWalkLimit: firstWalkLimit, kernel: kernel, log: log,
                                continuation: continuation)
            engine.start()
            // Runs under the consumer task's status lock: no lock, no `sync`; the work hops to the queue.
            continuation.onTermination = { _ in engine.queue.async { engine.stop() } }
        }
    }

    // MARK: Engine

    private struct Node {
        var name: String        // the root's name is its full path
        var parent: Int32       // -1 for the root
    }
    private struct ChildKey: Hashable {
        var parent: Int32
        var name: String
    }
    private struct Pending {
        var path: String
        var parent: Int32
        var name: String
    }

    private final class Engine: @unchecked Sendable {
        let queue = DispatchQueue(label: "alloy.inotify")
        let root: String
        let latency: TimeInterval
        let firstWalkLimit: Int
        let kernel: InotifyKernel
        let log: @Sendable (String) -> Void
        let continuation: AsyncStream<[String]>.Continuation

        var fd: Int32 = -1
        var source: DispatchSourceRead?
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 16 * 1024, alignment: 8)
        var stopped = false
        /// True while `start()` runs the first walk on the caller's thread: until it ends, the queue does not touch the batch state.
        var starting = true

        var nodes: [Int32: Node] = [:]
        var children: [ChildKey: Int32] = [:]
        var rootWD: Int32 = -1
        var rootGone = false

        var pending: [String] = []
        var pendingSet: Set<String> = []
        var rescan = false
        var flushScheduled = false
        static let pendingCap = 10_000

        var backlog: [Pending] = []
        var walkEmits = false
        var walkGeneration = 0
        static let chunk = 500

        var loggedLimit = false, loggedAccess = false, loggedRoot = false

        init(root: String, latency: TimeInterval, firstWalkLimit: Int, kernel: InotifyKernel, log: @escaping @Sendable (String) -> Void,
             continuation: AsyncStream<[String]>.Continuation) {
            self.root = root; self.latency = latency; self.firstWalkLimit = firstWalkLimit; self.kernel = kernel; self.log = log
            self.continuation = continuation
        }

        deinit { buffer.deallocate() }

        // MARK: Start and stop

        /// Runs on the caller's thread, before `changes()` returns: nothing else touches the engine yet.
        func start() {
            let fd = kernel.initInstance()
            if fd < 0 {
                if fd == -Int32(EMFILE) || fd == -Int32(ENFILE) || fd == -Int32(ENOMEM) {
                    log("inotify: no instance left (fs.inotify.max_user_instances is \(Self.sysctl("max_user_instances"))); changes are reported as a rescan")
                } else {
                    log("inotify: cannot start (error \(-fd)); changes are reported as a rescan")
                }
                starting = false
                continuation.yield([root + "/"])
                return
            }
            self.fd = fd
            // The first walk runs here, so a change made right after `changes()` returns is seen.
            var frontier = [Pending(path: root, parent: -1, name: root)]
            var budget = firstWalkLimit
            drain(&frontier, emit: false, budget: &budget)
            if !frontier.isEmpty {
                backlog = frontier
                walkEmits = false
            }
            // From here on the queue owns the state; everything below reaches it through `queue.async`.
            starting = false
            let generation = walkGeneration
            let walkRemains = !frontier.isEmpty, flushNeeded = rescan
            queue.async { [self] in
                if walkRemains { continueWalk(generation) }
                if flushNeeded { scheduleFlush() }
            }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [self] in readEvents() }
            // The descriptor is closed here, once, after the last handler has returned.
            source.setCancelHandler { [fd] in _ = close(fd) }
            self.source = source
            source.resume()
        }

        /// On the queue.
        func stop() {
            guard !stopped else { return }
            stopped = true
            pending = []; pendingSet = []; backlog = []
            source?.cancel()
            source = nil
        }

        static func sysctl(_ name: String) -> String {
            // host-local: the kernel limit of this machine
            guard let text = try? String(contentsOfFile: "/proc/sys/fs/inotify/" + name, encoding: .utf8) else { return "unknown" }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // MARK: Walking

        /// Watches directories from `frontier` (depth first) until it is empty or `budget` directories were done. With `emit`, files
        /// found are queued as changes.
        func drain(_ frontier: inout [Pending], emit: Bool, budget: inout Int) {
            while budget > 0, let item = frontier.popLast() {
                budget -= 1
                scan(item, emit: emit, frontier: &frontier)
            }
        }

        /// Adds the watch first, then lists: whatever is created after the watch is an event, whatever was there before is listed.
        func scan(_ item: Pending, emit: Bool, frontier: inout [Pending]) {
            let wd = kernel.addWatch(fd, item.path, InotifyABI.directoryMask)
            if wd < 0 {
                addFailed(-wd, isRoot: item.parent < 0)
                return
            }
            if let old = nodes[wd], old.parent != item.parent || old.name != item.name {
                children[ChildKey(parent: old.parent, name: old.name)] = nil
            }
            nodes[wd] = Node(name: item.name, parent: item.parent)
            children[ChildKey(parent: item.parent, name: item.name)] = wd
            if item.parent < 0 { rootWD = wd }
            guard let dir = opendir(item.path) else { return }
            defer { closedir(dir) }
            while let entry = readdir(dir) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
                }
                if name == "." || name == ".." || FileWatchPaths.isIgnoredName(name) { continue }
                let path = item.path + "/" + name
                if Self.isDirectory(entry.pointee.d_type, path) {
                    frontier.append(Pending(path: path, parent: wd, name: name))
                } else if emit {
                    add(path)
                }
            }
        }

        /// `d_type` says so on nearly every file system; `lstat` (never following a link) when it does not.
        static func isDirectory(_ type: UInt8, _ path: String) -> Bool {
            if type == 4 { return true }       // DT_DIR
            if type != 0 { return false }      // DT_UNKNOWN is 0; anything else is a file, link, device...
            var st = stat()
            // host-local: the walk is of this process's own disk
            return lstat(path, &st) == 0 && st.st_mode & 0o170000 == 0o040000
        }

        func addFailed(_ error: Int32, isRoot: Bool) {
            switch error {
            case ENOSPC:
                if !loggedLimit {
                    loggedLimit = true
                    log("inotify: out of watches (fs.inotify.max_user_watches is \(Self.sysctl("max_user_watches"))); changes in some directories are reported as a rescan")
                }
                if !rootGone { rescan = true }
                scheduleFlush()
            case EACCES:
                if !loggedAccess {
                    loggedAccess = true
                    log("inotify: a directory cannot be watched (permission denied); changes in it are not reported")
                }
            case ENOENT where isRoot, ENOTDIR where isRoot:
                // The watched directory is not there: nothing will ever be reported, so say so once.
                if !loggedRoot {
                    loggedRoot = true
                    log("inotify: the watched directory does not exist or is not a directory; changes are reported as a rescan")
                }
                if !rootGone { rescan = true }
                scheduleFlush()
            default:
                break   // ENOENT, ENOTDIR below the root: it changed under the walk (an event follows); others: nothing to do
            }
        }

        /// A walk in the background, a chunk at a time so events are still read between chunks. At its end one rescan marker
        /// covers what happened in directories that had no watch yet.
        func continueWalk(_ generation: Int) {
            guard !stopped, !rootGone, generation == walkGeneration else { return }
            var frontier = backlog
            backlog = []
            var budget = Self.chunk
            drain(&frontier, emit: walkEmits, budget: &budget)
            if frontier.isEmpty {
                rescan = true
                scheduleFlush()
            } else {
                backlog = frontier
                queue.async { [self] in continueWalk(generation) }
            }
        }

        // MARK: Events

        func readEvents() {
            guard !stopped else { return }
            for _ in 0..<64 {
                let n = kernel.read(fd, buffer, 16 * 1024)
                if n <= 0 { break }
                handle(n)
                if stopped { return }
            }
        }

        func handle(_ count: Int) {
            var offset = 0
            while offset + InotifyABI.eventHeader <= count, !rootGone {
                let wd = buffer.loadUnaligned(fromByteOffset: offset, as: Int32.self)
                let mask = buffer.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)
                let length = Int(buffer.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self))
                var name: String?
                if length > 0, offset + InotifyABI.eventHeader + length <= count {
                    name = String(cString: (buffer + offset + InotifyABI.eventHeader).assumingMemoryBound(to: CChar.self))
                }
                offset += InotifyABI.eventHeader + length
                process(wd: wd, mask: mask, name: name)
            }
        }

        func process(wd: Int32, mask: UInt32, name: String?) {
            if mask & InotifyABI.queueOverflow != 0 { overflowed(); return }
            guard let node = nodes[wd] else { return }
            if mask & InotifyABI.ignored != 0 {
                forget(wd, node)
                if wd == rootWD { lostRoot() }
                return
            }
            if mask & (InotifyABI.deleteSelf | InotifyABI.moveSelf | InotifyABI.unmount) != 0 {
                if wd == rootWD { lostRoot() }
                return      // below the root the parent's event reports it
            }
            guard let name, !FileWatchPaths.isIgnoredName(name) else { return }
            let full = path(of: wd, node) + "/" + name
            guard mask & InotifyABI.isDir != 0 else {
                add(full)
                return
            }
            if mask & (InotifyABI.delete | InotifyABI.movedFrom) != 0 {
                add(full + "/")
                if let child = children[ChildKey(parent: wd, name: name)] {
                    // A move takes its subtree's watches with it; a delete's children are already gone.
                    if mask & InotifyABI.movedFrom != 0 { dropSubtree(child) } else { remove(child) }
                }
            } else if mask & (InotifyABI.create | InotifyABI.movedTo) != 0 {
                if mask & InotifyABI.movedTo != 0 { add(full + "/") }
                // Watch first, then list: an entry made in between is an event or in the listing.
                var frontier = [Pending(path: full, parent: wd, name: name)]
                var budget = Int.max
                drain(&frontier, emit: true, budget: &budget)
            }
        }

        func path(of wd: Int32, _ node: Node) -> String {
            var parts: [String] = []
            var current = node
            while current.parent >= 0, let up = nodes[current.parent] {
                parts.append(current.name)
                current = up
            }
            if current.parent >= 0 { return root + "/" + parts.reversed().joined(separator: "/") }   // orphaned: best effort
            if parts.isEmpty { return current.name }
            return current.name + "/" + parts.reversed().joined(separator: "/")
        }

        func forget(_ wd: Int32, _ node: Node) {
            nodes[wd] = nil
            if children[ChildKey(parent: node.parent, name: node.name)] == wd {
                children[ChildKey(parent: node.parent, name: node.name)] = nil
            }
        }

        func remove(_ wd: Int32) {
            guard let node = nodes[wd] else { return }
            kernel.removeWatch(fd, wd)
            forget(wd, node)
        }

        /// Drops `top` and every watch below it: after a move, events from those would carry a path that no longer exists.
        func dropSubtree(_ top: Int32) {
            var doomed: Set<Int32> = [top]
            for (wd, node) in nodes where wd != top {
                var up = node.parent
                var hops = 0
                while up >= 0, hops < 4096 {
                    if doomed.contains(up) { doomed.insert(wd); break }
                    up = nodes[up]?.parent ?? -1
                    hops += 1
                }
            }
            for wd in doomed { remove(wd) }
        }

        func overflowed() {
            // Walk again: a directory whose create event was lost has no watch, and would stay unwatched for good. The marker
            // goes out when the walk ends.
            walkGeneration += 1
            backlog = [Pending(path: root, parent: -1, name: root)]
            walkEmits = false
            let generation = walkGeneration
            queue.async { [self] in continueWalk(generation) }
        }

        func lostRoot() {
            guard !rootGone else { return }
            rootGone = true
            rescan = true
            scheduleFlush()
        }

        // MARK: Batching

        func add(_ path: String) {
            if pendingSet.insert(path).inserted {
                pending.append(path)
                if pending.count > Self.pendingCap {   // a burst this size is a rescan
                    pending = []; pendingSet = []
                    rescan = true
                }
            }
            scheduleFlush()
        }

        func scheduleFlush() {
            guard !flushScheduled, !stopped, !starting else { return }
            flushScheduled = true
            queue.asyncAfter(deadline: .now() + latency) { [self] in flush() }
        }

        func flush() {
            flushScheduled = false
            guard !stopped else { return }
            var out = pending
            if rescan { out.append(root + "/") }
            pending = []; pendingSet = []; rescan = false
            // Not under any lock of ours; the stream's termination only hops back to this queue.
            if !out.isEmpty { continuation.yield(out) }
        }
    }
}
#endif
