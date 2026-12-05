import Darwin
import Foundation

/// Every process below this test process, read from the kernel (kqueue, libproc and sysctl) and never from Alloy's own
/// spawn seams, so a spawn that bypasses them is still seen.
///
/// A thread blocks in `kevent` on `EVFILT_PROC`/`NOTE_FORK` for this process, with a 2 ms timeout: each fork wakes it and
/// the direct children (`proc_listchildpids`) and the server roots' children are scanned at once, and again at every
/// timeout. The whole tree (each pid's parent from `PROC_PIDTBSDINFO`) is scanned every 20 ms and at each `sample`.
/// - A process is recorded once (pid and start time), with its argv (`KERN_PROCARGS2`); the argv is read again while it is
///   empty and whenever the image (`proc_pidpath`) changes, so an exec is seen.
/// - A child that `proc_listchildpids` lists but whose info is gone (it exited, not yet reaped) is recorded with this
///   process as its parent, as "exited before inspection".
/// - More forks than recorded direct children means a child came and went between scans: each one missing is an
///   "unattributed fork" (pid 0). Coalesced fork events can only undercount, never invent one.
/// What already ran below this process when the watch started (an earlier test's) is not counted.
final class ChildProcessWatch: @unchecked Sendable {
    struct Key: Hashable, Sendable { let pid: pid_t; let start: UInt64 }

    struct Seen: Sendable, CustomStringConvertible {
        let pid: pid_t, parent: pid_t, start: UInt64
        var path: String?, argv: [String]
        /// Every image the process ran, first to last.
        var images: [String]
        let moment: String
        /// Found below a server root (the daemon, once its bridge is gone) rather than below this process.
        let onServer: Bool
        /// Listed as a child whose info was already gone (exited before it could be read).
        var exitedBeforeInspection = false
        /// A fork no scan attributed to a child.
        var unattributedFork = false
        var key: Key { Key(pid: pid, start: start) }
        var isGit: Bool {
            argv.first.map { URL(fileURLWithPath: $0).lastPathComponent == "git" } == true || images.contains { $0.hasSuffix("/git") }
        }
        var description: String {
            if unattributedFork { return "a fork of this process (during \"\(moment)\") that exited before any scan saw it" }
            if exitedBeforeInspection { return "pid \(pid) (child, during \"\(moment)\"): exited before inspection" }
            let line = argv.isEmpty ? (path ?? "<argv unreadable>") : argv.map { String($0.prefix(160)) }.joined(separator: " ")
            let execs = images.count > 1 ? " [images: \(images.joined(separator: " -> "))]" : ""
            return "pid \(pid) (parent \(parent), \(onServer ? "server" : "this Mac"), during \"\(moment)\"): \(line)\(execs)"
        }
    }

    private let me = getpid()
    private let lock = NSLock()
    private let serverRoots: @Sendable () -> [pid_t]
    private var roots: [pid_t] = []
    private var seen: [Key: Seen] = [:]
    private var order: [Key] = []
    private var baseline: Set<Key> = []
    private var baselinePIDs: Set<pid_t> = []
    /// The latest key of each direct child pid recorded (so its zombie is not recorded twice).
    private var directKeys: [pid_t: Key] = [:]
    private var directRecorded = 0
    private var forks = 0
    private var forkMoment = "start"
    private var moment = "start"
    private var running = true
    private var samples = 0
    private var lastFull = ContinuousClock.now
    private let finished = DispatchSemaphore(value: 0)

    init(serverRoots: @escaping @Sendable () -> [pid_t]) {
        self.serverRoots = serverRoots
        tick(full: true)
        lock.withLock {
            baseline = Set(seen.keys)
            baselinePIDs = Set(seen.values.map(\.pid))
            seen = [:]
            order = []
            directKeys = [:]
            directRecorded = 0
        }
        let kq = kqueue()
        var add = kevent(ident: UInt(me), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_CLEAR),
                         fflags: UInt32(NOTE_FORK), data: 0, udata: nil)
        let registered = kq >= 0 && kevent(kq, &add, 1, nil, 0, nil) == 0
        precondition(registered, "EVFILT_PROC NOTE_FORK on this process could not be registered")
        let thread = Thread { [self] in
            while lock.withLock({ running }) {
                var event = kevent()
                var timeout = timespec(tv_sec: 0, tv_nsec: 2_000_000)
                let n = kevent(kq, nil, 0, &event, 1, &timeout)
                if n > 0, event.fflags & UInt32(NOTE_FORK) != 0 {
                    lock.withLock {
                        forks += 1
                        forkMoment = moment
                    }
                }
                let full = lock.withLock { ContinuousClock.now - lastFull >= .milliseconds(20) }
                tick(full: full)
            }
            close(kq)
            finished.signal()
        }
        thread.start()
    }

    var sampleCount: Int { lock.withLock { samples } }
    var forkCount: Int { lock.withLock { forks } }

    /// Everything seen since the watch started, in order.
    var observed: [Seen] { lock.withLock { order.compactMap { seen[$0] } } }

    /// Names what runs next (it labels what is seen) and takes a full sample now.
    func sample(_ label: String) {
        lock.withLock { moment = label }
        tick(full: true)
    }

    func stop() {
        guard lock.withLock({ () -> Bool in defer { running = false }; return running }) else { return }
        finished.wait()
        tick(full: true)
    }

    /// The processes below this one whose branch does not start at one of `allowed` (direct children of this process;
    /// their descendants are theirs), and every unattributed fork. A branch that can't be traced counts as a stray.
    func strays(allowedRoots allowed: Set<pid_t>) -> [Seen] {
        lock.withLock {
            var byPID: [pid_t: Seen] = [:]
            for s in seen.values where !baseline.contains(s.key) { byPID[s.pid] = s }
            var out = order.compactMap { key -> Seen? in
                guard let s = seen[key], !s.onServer else { return nil }
                var top = s
                for _ in 0..<64 where top.parent != me {
                    guard let up = byPID[top.parent] else { break }
                    if up.onServer { return nil }
                    top = up
                }
                if baseline.contains(top.key) { return nil }
                guard top.parent == me else { return s }
                return allowed.contains(top.pid) ? nil : s
            }
            // A wrapper (an ssh stand-in) the test knows by pid but no scan ever recorded forked and ended between two scans: its fork
            // is accounted for by that pid, so only forks beyond the known-but-unrecorded wrappers count as unattributed.
            let unrecordedWrappers = allowed.filter { pid in directKeys[pid] == nil }.count
            for _ in 0..<max(0, forks - directRecorded - unrecordedWrappers) {
                out.append(Seen(pid: 0, parent: me, start: 0, path: nil, argv: [], images: [], moment: forkMoment, onServer: false,
                                unattributedFork: true))
            }
            return out
        }
    }

    /// The pids a wrapper wrote, one per line.
    static func pids(in file: URL) -> Set<pid_t> {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return Set(text.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) })
    }

    /// SIGKILL to each of `seen` still alive as the same process (same start time): only what the test itself started.
    static func killAlive(_ seen: [Seen]) {
        for s in seen where s.pid > 0 && s.start > 0 && info(s.pid)?.start == s.start { kill(s.pid, SIGKILL) }
    }

    private func tick(full: Bool) {
        let rootsNow = full ? serverRoots() : nil
        lock.lock()
        defer { lock.unlock() }
        samples += 1
        if let rootsNow { roots = rootsNow }
        for pid in Self.children(of: me) { record(pid, onServer: false, listedAsChild: true) }
        for root in roots { for pid in Self.children(of: root) { record(pid, onServer: true) } }
        guard full else { return }
        lastFull = ContinuousClock.now
        var kids: [pid_t: [pid_t]] = [:]
        for pid in Self.allPIDs() { if let i = Self.info(pid) { kids[i.parent, default: []].append(pid) } }
        func walk(_ from: pid_t, onServer: Bool) {
            var stack = kids[from] ?? []
            while let pid = stack.popLast() {
                record(pid, onServer: onServer)
                stack += kids[pid] ?? []
            }
        }
        walk(me, onServer: false)
        for root in roots { walk(root, onServer: true) }
    }

    private func record(_ pid: pid_t, onServer: Bool, listedAsChild: Bool = false) {
        guard let i = Self.info(pid) else {
            // Listed as a child but already gone: a zombie this process has not reaped. Recorded once, unless it is the
            // exit of a child already seen alive.
            guard listedAsChild, directKeys[pid] == nil, !baselinePIDs.contains(pid) else { return }
            let key = Key(pid: pid, start: 0)
            guard seen[key] == nil else { return }
            seen[key] = Seen(pid: pid, parent: me, start: 0, path: nil, argv: [], images: [], moment: moment, onServer: false,
                             exitedBeforeInspection: true)
            order.append(key)
            directKeys[pid] = key
            directRecorded += 1
            return
        }
        let key = Key(pid: pid, start: i.start)
        guard !baseline.contains(key) else { return }
        if var known = seen[key] {
            // An exec changes the image; an argv read too early (mid-exec) comes back empty: read it again.
            let path = Self.imagePath(pid)
            guard known.argv.isEmpty || (path != nil && path != known.images.last) else { return }
            let (p, argv) = Self.arguments(pid)
            if !argv.isEmpty { known.argv = argv }
            if let p { known.path = p }
            if let path, path != known.images.last { known.images.append(path) }
            seen[key] = known
            return
        }
        let (path, argv) = Self.arguments(pid)
        let image = Self.imagePath(pid) ?? path
        var entry = Seen(pid: pid, parent: i.parent, start: i.start, path: path, argv: argv, images: image.map { [$0] } ?? [],
                         moment: moment, onServer: onServer)
        if i.parent == me && !onServer {
            // First listed while its info could not be read, now read live: the same child, counted once.
            if let early = directKeys[pid], early.start == 0, let old = seen[early], old.exitedBeforeInspection {
                seen[early] = nil
                order.removeAll { $0 == early }
                entry = Seen(pid: pid, parent: i.parent, start: i.start, path: path, argv: argv, images: entry.images,
                             moment: old.moment, onServer: false)
            } else {
                directRecorded += 1
            }
            directKeys[pid] = key
        }
        seen[key] = entry
        order.append(key)
    }

    static func info(_ pid: pid_t) -> (parent: pid_t, start: UInt64)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return (pid_t(info.pbi_ppid), info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec)
    }

    static func imagePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return n > 0 ? String(decoding: buffer.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil
    }

    static func children(of pid: pid_t) -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 512)
        let n = buffer.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
        return n > 0 ? buffer.prefix(min(Int(n), buffer.count)).filter { $0 > 0 } : []
    }

    static func allPIDs() -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 16_384)
        let n = buffer.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return n > 0 ? buffer.prefix(min(Int(n), buffer.count)).filter { $0 > 0 } : []
    }

    /// The executable path and argv of `pid` (`KERN_PROCARGS2`: argc, the path, padding, then argc strings).
    static func arguments(_ pid: pid_t) -> (path: String?, argv: [String]) {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return (nil, []) }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return (nil, []) }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var i = MemoryLayout<Int32>.size
        func next() -> String {
            let s = i
            while i < size, buffer[i] != 0 { i += 1 }
            defer { i += 1 }
            return String(decoding: buffer[s..<min(i, size)], as: UTF8.self)
        }
        let path = next()
        while i < size, buffer[i] == 0 { i += 1 }
        var argv: [String] = []
        while argv.count < argc, i < size { argv.append(next()) }
        return (path, argv)
    }
}
