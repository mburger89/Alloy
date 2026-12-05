#if !os(Windows)

import AlloyCore
import AlloyRemote
import AlloyTerminal
import Dispatch
import Foundation
import MetalUITerminal

/// What a remote window's spawner knows between the terminal store and its handles: the pane being spawned, the ptys the daemon
/// listed for this project (a pane found there attaches to its stream instead of starting a shell), and the last request.
public final class RemotePtyTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var pane: UUID?
    private var known: [UUID: HostRPC.PtyInfo] = [:]
    private var request: PtySpawnRequest?
    private var kills: Set<UUID> = []
    /// Told (streamID, pending) when a shell's hang-up starts being tried (`pending`) and when it got through (not). The store
    /// keeps the set in the window's saved state, so a kill that never got through is done the next time.
    private var killObserver: (@Sendable (UUID, Bool) -> Void)?

    public init() {}

    /// Told when a handle of this window dropped input over its cap (once per burst: not again until the handle's queue has emptied).
    private var inputDroppedObserver: (@Sendable () -> Void)?
    public func observeDroppedInput(_ observer: (@Sendable () -> Void)?) { lock.withLock { inputDroppedObserver = observer } }
    func noteInputDropped() { lock.withLock { inputDroppedObserver }?() }

    /// Sees every change of the pending-kill set (set once, by the owning store).
    public func observeKills(_ observer: (@Sendable (UUID, Bool) -> Void)?) { lock.withLock { killObserver = observer } }

    /// A kill-type signal for `stream` is about to be tried: until it is answered, the shell must not be adopted as a tab.
    func beginKill(_ stream: UUID) {
        let notify = lock.withLock { () -> (@Sendable (UUID, Bool) -> Void)? in kills.insert(stream).inserted ? killObserver : nil }
        notify?(stream, true)
    }

    /// The daemon answered the kill (or no longer has the shell).
    func completeKill(_ stream: UUID) {
        let notify = lock.withLock { () -> (@Sendable (UUID, Bool) -> Void)? in kills.remove(stream) != nil ? killObserver : nil }
        notify?(stream, false)
    }

    var pendingKills: Set<UUID> { lock.withLock { kills } }

    /// The pane the manager is spawning now (set just before `spawn`).
    public var currentPane: UUID? {
        get { lock.withLock { pane } }
        set { lock.withLock { pane = newValue } }
    }

    /// The last request a handle was made for (tests).
    public var lastRequest: PtySpawnRequest? { lock.withLock { request } }

    func noteRequest(_ r: PtySpawnRequest) { lock.withLock { request = r } }

    /// The daemon's ptys for this project, keyed by pane. A pane is attached to once: `take` removes it.
    public func record(_ infos: [HostRPC.PtyInfo]) {
        lock.withLock { for info in infos { known[info.paneID] = info } }
    }

    func take(_ pane: UUID) -> HostRPC.PtyInfo? { lock.withLock { known.removeValue(forKey: pane) } }

    /// Forgets `panes` the user closed before their shell was ever attached; the ones that were known.
    func forget(notIn live: Set<UUID>) -> [HostRPC.PtyInfo] {
        lock.withLock {
            let gone = known.filter { !live.contains($0.key) }
            for key in gone.keys { known[key] = nil }
            return Array(gone.values)
        }
    }

    public var knownPanes: Set<UUID> { lock.withLock { Set(known.keys) } }
}

/// Starts the shells of a remote window on the server: each spawn hands back a handle at once, which asks the daemon for a pty
/// (`pty.start`) or, for a pane the daemon already has one for (a window that detached, or another Mac's), attaches to it.
/// Host-routed: nothing here ever starts a process on this Mac.
public struct RemotePtySpawner: HostRoutedPtySpawning {
    public let host: RemoteHost
    public let root: URL
    public let tracker: RemotePtyTracker
    private let paneID: (@Sendable () -> UUID)?
    private let scrollbackLines: @Sendable () -> Int
    /// What the daemon can do; "pty" must be listed. The host's hello unless a test says otherwise.
    private let featuresProvider: (@Sendable () -> [String])?
    public var features: [String] { featuresProvider?() ?? host.features }

    /// `paneID` names the pane of the shell being spawned; without it the tracker's current pane (the terminal manager sets it
    /// before each spawn) is used.
    public init(host: RemoteHost, root: URL, paneID: (@Sendable () -> UUID)? = nil, scrollbackLines: @escaping @Sendable () -> Int,
                tracker: RemotePtyTracker = RemotePtyTracker(), features: (@Sendable () -> [String])? = nil) {
        self.featuresProvider = features
        self.host = host
        self.root = root
        self.paneID = paneID
        self.scrollbackLines = scrollbackLines
        self.tracker = tracker
    }

    public func spawn(_ request: PtySpawnRequest) throws(PseudoTerminalError) -> any PtyHandle {
        let pane = paneID?() ?? tracker.currentPane ?? UUID()
        tracker.noteRequest(request)
        return RemotePtyHandle(host: host, root: root, paneID: pane, request: request, scrollbackLines: scrollbackLines(),
                               existing: tracker.take(pane), tracker: tracker)
    }
}

/// The note a stream puts where the ring no longer reaches back, as the terminal shows it.
let remotePtyTrimmedNote = "\u{1b}[2m[earlier output trimmed]\u{1b}[0m\r\n"

/// A pty of the daemon, as `PtyHandle` sees it. Pull model on this side: the stream's items are buffered here, at most
/// `bufferCap` bytes; past that the handle stops taking items (the stream, then the link, wait) until `read` drains it. Nothing
/// is dropped. Input, resizes and signals go out in order on one task. `close()` only detaches; the shell keeps running.
final class RemotePtyHandle: PtyHandle, @unchecked Sendable {
    static let bufferCap = 4 << 20
    /// Input waiting to be sent; past it further input is dropped (a paste into a link that is down).
    static let inputCap = 1 << 20
    static let signalRetries = 20
    #if DEBUG
    /// TEST ONLY: the pause between a signal's attempts.
    nonisolated(unsafe) static var signalPause: Duration = .milliseconds(500)
    #else
    static let signalPause: Duration = .milliseconds(500)
    #endif

    #if DEBUG
    /// TEST ONLY: how many kill-type signals ended with the retries exhausted (the link stayed down); a test waits on it in place of a sleep. Process-global, so a test reads it only under `--no-parallel` (as the suite runs).
    private static let exhaustedLock = NSLock()
    nonisolated(unsafe) private static var exhausted = 0
    static var exhaustedSignals: Int { exhaustedLock.withLock { exhausted } }
    fileprivate static func noteExhausted() { exhaustedLock.withLock { exhausted += 1 } }
    #endif

    private enum Op { case input([UInt8], hasCompletion: Bool), resize, signal(HostRPC.PtySignalName) }

    private let host: RemoteHost
    private let root: URL
    private let tracker: RemotePtyTracker?
    private let lock = NSLock()
    private var buffer: [UInt8] = []
    private var head = 0
    private var ended = false
    private var exit: PseudoTerminal.ExitStatus?
    private var exitWaiters: [CheckedContinuation<PseudoTerminal.ExitStatus, Never>] = []
    private var handler: (queue: DispatchQueue, run: @Sendable () -> Void)?
    private var pid: Int32 = 0
    private var closed = false
    private var space: (need: Int, waiter: CheckedContinuation<Bool, Never>)?
    private var pendingInput = 0
    /// Input was dropped over the cap and the window has been told; reset when the queue empties.
    private var droppedNoticed = false
    private var pendingSize: (cols: Int, rows: Int)?
    /// The signals queued and not yet taken by the sender: one of each kind at most (a repeat of one waiting is the same request), so the
    /// op stream's depth is bounded by input's cap, one resize and these four.
    private var pendingSignals: Set<HostRPC.PtySignalName> = []
    private var streamID: UUID?
    private var stream: RemoteStream?
    private let ops: AsyncStream<Op>.Continuation
    private let opStream: AsyncStream<Op>
    private var runTask: Task<Void, Never>?
    /// Completions of `write(_:completion:)` not yet run, in write order. Each is run exactly once, in order, on
    /// `completionQueue`: after its bytes were sent, or (everything left) when the handle closes, the shell ends, the sender
    /// stops or the ops stream is over. Pushed to the queue with `lock` held, so the order of the queue is the order of the lock.
    private var completions: [@Sendable () -> Void] = []
    private let completionQueue = DispatchQueue(label: "alloy.remote.pty.completions")

    init(host: RemoteHost, root: URL, paneID: UUID, request: PtySpawnRequest, scrollbackLines: Int, existing: HostRPC.PtyInfo?,
         tracker: RemotePtyTracker? = nil) {
        self.host = host
        self.root = root
        self.tracker = tracker
        (opStream, ops) = AsyncStream.makeStream(of: Op.self, bufferingPolicy: .unbounded)
        if let existing { pid = existing.processID; streamID = existing.streamID }
        runTask = Task { [self] in await run(paneID: paneID, request: request, scrollbackLines: scrollbackLines, existing: existing) }
    }

    deinit { runTask?.cancel() }

    // MARK: PtyHandle

    var processID: Int32 { lock.withLock { pid } }

    /// Bytes waiting for `read` (tests).
    var bufferedBytes: Int { lock.withLock { buffer.count - head } }

    func onReadable(queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) {
        let ready = lock.withLock { () -> Bool in
            self.handler = (queue, handler)
            return buffer.count > head || ended
        }
        if ready { queue.async(execute: handler) }
    }

    func read(into: UnsafeMutableRawBufferPointer) -> Int {
        guard !into.isEmpty, let destination = into.baseAddress else { return 0 }
        let (count, wake) = lock.withLock { () -> (Int, CheckedContinuation<Bool, Never>?) in
            let available = buffer.count - head
            if available == 0 { return (ended ? -1 : 0, nil) }
            let n = min(available, into.count)
            buffer.withUnsafeBytes { source in
                if let base = source.baseAddress { destination.copyMemory(from: base + head, byteCount: n) }
            }
            head += n
            if head == buffer.count {
                buffer.removeAll(keepingCapacity: buffer.capacity <= Self.bufferCap)
                head = 0
            } else if head >= 1 << 20 {
                buffer.removeFirst(head)
                head = 0
            }
            if let space, buffer.count - head + space.need <= Self.bufferCap || buffer.count == head {
                self.space = nil
                return (n, space.waiter)
            }
            return (n, nil)
        }
        wake?.resume(returning: true)
        return count
    }

    func write(_ bytes: [UInt8]) { enqueueInput(bytes, completion: nil) }

    /// `write` that completes, once and in write order, after the bytes were sent to the daemon, or when they are dropped
    /// (closed, ended, over `inputCap`, sender gone). Never inside this call.
    func write(_ bytes: [UInt8], completion: @escaping @Sendable () -> Void) { enqueueInput(bytes, completion: completion) }

    /// The one place input is admitted. Closed or ended: the completion is queued behind everything already queued. Over the
    /// cap: the bytes are dropped but a completion still goes through the ops in order, so it cannot overtake an earlier one.
    private func enqueueInput(_ bytes: [UInt8], completion: (@Sendable () -> Void)?) {
        lock.withLock {
            if closed || ended {
                if let completion { completionQueue.async(execute: completion) }
                return
            }
            let fits = !bytes.isEmpty && pendingInput + bytes.count <= Self.inputCap
            // One write that cannot fit at all (a paste) is always told; while a backlog is dropping a flood of small ones, once.
            if !fits, !bytes.isEmpty, pendingInput == 0 || !droppedNoticed {
                droppedNoticed = true
                tracker?.noteInputDropped()
            }
            guard fits || completion != nil else { return }
            if fits { pendingInput += bytes.count }
            if let completion { completions.append(completion) }
            // `yield` inside the lock keeps the ops in the order of `completions`.
            if case .terminated = ops.yield(.input(fits ? bytes : [], hasCompletion: completion != nil)) { drainCompletionsLocked() }
        }
    }

    /// Queues every completion still waiting, in order. With `lock` held.
    private func drainCompletionsLocked() {
        let all = completions
        completions = []
        for completion in all { completionQueue.async(execute: completion) }
    }

    private func drainCompletions() { lock.withLock { drainCompletionsLocked() } }

    /// The oldest waiting completion's bytes were sent.
    private func completeNext() {
        lock.withLock {
            guard !completions.isEmpty else { return }
            completionQueue.async(execute: completions.removeFirst())
        }
    }

    func resize(cols: Int, rows: Int) {
        let schedule = lock.withLock { () -> Bool in
            guard !closed, !ended else { return false }
            let had = pendingSize != nil
            pendingSize = (cols, rows)
            return !had
        }
        if schedule { ops.yield(.resize) }
    }

    func signalGroup(_ signal: PseudoTerminal.Signal) {
        let name: HostRPC.PtySignalName
        switch signal {
        case .hangup: name = .hangup
        case .interrupt: name = .interrupt
        case .terminate: name = .terminate
        case .kill: name = .kill
        }
        let schedule = lock.withLock { () -> Bool in
            guard pendingSignals.insert(name).inserted else { return false }
            #if DEBUG
            signalOpsQueued += 1
            #endif
            return true
        }
        if schedule { ops.yield(.signal(name)) }
    }

    #if DEBUG
    /// TEST ONLY: signal ops in the sender's queue (yielded, not yet taken).
    private var signalOpsQueued = 0
    var queuedSignals: Int { lock.withLock { signalOpsQueued } }
    #endif

    /// The daemon's pty has no foreground group to ask synchronously; the session falls back to its last-output time.
    func foregroundProcessGroup() -> Int32? { nil }

    var exitStatus: PseudoTerminal.ExitStatus {
        get async {
            await withCheckedContinuation { c in
                let known = lock.withLock { () -> PseudoTerminal.ExitStatus? in
                    if let exit { return exit }
                    // Detached: nothing will ever resolve a waiter now, so none is parked (the same answer `close()` gives those waiting).
                    if closed { return .signaled(1) }
                    exitWaiters.append(c)
                    return nil
                }
                if let known { c.resume(returning: known) }
            }
        }
    }

    /// Detaches: the stream is closed, the shell keeps running on the server. Pending exit waiters are released (nothing is known).
    func close() {
        let (stream, waiter, waiters) = lock.withLock { () -> (RemoteStream?, CheckedContinuation<Bool, Never>?, [CheckedContinuation<PseudoTerminal.ExitStatus, Never>]) in
            closed = true
            let waiters = exitWaiters
            exitWaiters = []
            let w = space?.waiter
            space = nil
            ops.finish()
            drainCompletionsLocked()
            return (self.stream, w, waiters)
        }
        runTask?.cancel()
        waiter?.resume(returning: false)
        // Nothing is known of the shell's end (it runs on). The waiters are the session's own end-watch, whose answer `detach()` has already
        // told it to ignore; `signaled(SIGHUP)` is what detaching is for the shell's terminal, not a made-up clean exit.
        for w in waiters { w.resume(returning: .signaled(1)) }
        stream?.close()
    }

    // MARK: Running

    private static func plain(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private func run(paneID: UUID, request: PtySpawnRequest, scrollbackLines: Int, existing: HostRPC.PtyInfo?) async {
        let id: UUID, epoch: UInt64
        do {
            if let existing {
                id = existing.streamID; epoch = existing.epoch
            } else {
                let started = try await host.ptyStart(HostRPC.PtyStartParams(
                    root: Self.plain(root.path), paneID: paneID, executable: request.executable, argv: request.argv, cwd: request.cwd,
                    envOverrides: request.env, cols: request.size.cols, rows: request.size.rows, scrollbackLines: scrollbackLines))
                id = started.streamID; epoch = started.epoch
                lock.withLock { pid = started.processID; streamID = started.streamID }
            }
        } catch {
            fail("could not start the shell: \(error.localizedDescription)")
            return
        }
        let stream: RemoteStream
        do {
            // The whole ring: a fresh pty loses nothing it printed before the attach, a reattached one replays once.
            stream = try await host.attachStream(id: id, epoch: epoch, kind: .pty, root: root, after: 0)
        } catch {
            fail("could not attach to the shell: \(error.localizedDescription)")
            return
        }
        let live = lock.withLock { () -> Bool in
            if closed { return false }
            self.stream = stream
            return true
        }
        guard live else { stream.close(); return }
        let sender = Task { [self] in await sendOps(stream: stream, id: id) }
        defer { sender.cancel() }
        var items = stream.items.makeAsyncIterator()
        while let item = await items.next() {
            guard await accept(item) else { break }
            if lock.withLock({ closed }) { break }
        }
        // The stream finished without an end item (and the handle was not closed): the shell is gone as far as anyone can tell.
        if !lock.withLock({ closed }) { finish(.exited(-1)) }
    }

    /// Takes one stream item into the buffer. False when the handle closed meanwhile.
    private func accept(_ item: StreamItem) async -> Bool {
        switch item.kind {
        case StreamItem.dataKind:
            return await append(Array(item.payload))
        case StreamItem.noteKind:
            return await append(Array(remotePtyTrimmedNote.utf8))
        case StreamItem.endKind:
            let end = item.end
            if let end, end.status == -1, !end.detail.isEmpty {
                _ = await append(Array("\r\n\u{1b}[2m[\(end.detail)]\u{1b}[0m\r\n".utf8))
            }
            finish(.exited(end?.status ?? 0))
            return false
        default:
            return true
        }
    }

    /// Waits until `bytes` fit under the cap (an empty buffer takes any item), then appends and wakes the reader.
    private func append(_ bytes: [UInt8]) async -> Bool {
        let fits = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if closed { lock.unlock(); c.resume(returning: false); return }
            if buffer.count == head || buffer.count - head + bytes.count <= Self.bufferCap {
                lock.unlock(); c.resume(returning: true); return
            }
            space = (bytes.count, c)
            lock.unlock()
        }
        guard fits else { return false }
        let notify = lock.withLock { () -> (queue: DispatchQueue, run: @Sendable () -> Void)? in
            guard !closed else { return nil }
            buffer.append(contentsOf: bytes)
            return handler
        }
        if let notify { notify.queue.async(execute: notify.run) }
        return true
    }

    /// The shell is over: exit status known, end of file after the buffered bytes.
    private func finish(_ status: PseudoTerminal.ExitStatus) {
        let (waiters, notify) = lock.withLock { () -> ([CheckedContinuation<PseudoTerminal.ExitStatus, Never>], (queue: DispatchQueue, run: @Sendable () -> Void)?) in
            guard exit == nil else { return ([], nil) }
            exit = status
            ended = true
            let w = exitWaiters
            exitWaiters = []
            drainCompletionsLocked()
            return (w, handler)
        }
        for w in waiters { w.resume(returning: status) }
        if let notify { notify.queue.async(execute: notify.run) }
    }

    /// The shell could not be started (or reached): the pane shows why and ends with 127. Not for a handle that was closed meanwhile: that
    /// one was let go, nobody is looking, and a made-up 127 must not stand in for the hang-up its waiters were given.
    func fail(_ message: String) {
        let isClosed = lock.withLock { () -> Bool in
            if !closed { buffer.append(contentsOf: Array("\u{1b}[2m[\(message)]\u{1b}[0m\r\n".utf8)) }
            return closed
        }
        guard !isClosed else { return }
        finish(.exited(127))
    }

    // MARK: Sending

    /// How a signal's delivery ended.
    enum SignalOutcome { case delivered, gone, undelivered, abandoned }

    /// `pty.signal`, retried (every `signalPause`, `signalRetries` times) while the link is down, until `stop` says there is no point.
    /// `gone`: the daemon no longer has the shell (nothing to signal). `undelivered`: every attempt failed. `abandoned`: `stop`.
    @discardableResult
    static func signal(host: RemoteHost, streamID: UUID, _ name: HostRPC.PtySignalName, stop: @Sendable () -> Bool = { false }) async -> SignalOutcome {
        for attempt in 0..<signalRetries {
            do {
                try await host.ptySignal(streamID: streamID, signal: name)
                return .delivered
            } catch let error as NSError where error.domain == "AlloyRemote" && error.code == HostRPC.ErrorCode.unknownStream.rawValue {
                return .gone
            } catch {}
            if stop() { return .abandoned }
            if attempt == signalRetries - 1 { return .undelivered }
            try? await Task.sleep(for: signalPause)
        }
        return .undelivered
    }

    private func sendOps(stream: RemoteStream, id: UUID) async {
        // However this ends (cancelled with ops still buffered, or the stream over), no completion is left behind.
        defer { drainCompletions() }
        var unsent: (cols: Int, rows: Int)?
        for await op in opStream {
            switch op {
            case .input(let bytes, let hasCompletion):
                defer { if hasCompletion { completeNext() } }
                if let size = unsent, (try? await host.ptyResize(streamID: id, cols: size.cols, rows: size.rows)) != nil { unsent = nil }
                try? await stream.send(Data(bytes))
                lock.withLock { pendingInput -= bytes.count; if pendingInput == 0 { droppedNoticed = false } }
            case .resize:
                guard let size = lock.withLock({ () -> (cols: Int, rows: Int)? in defer { pendingSize = nil }; return pendingSize }) else { continue }
                if (try? await host.ptyResize(streamID: id, cols: size.cols, rows: size.rows)) == nil { unsent = size } else { unsent = nil }
            case .signal(let name):
                lock.withLock {
                    pendingSignals.remove(name)
                    #if DEBUG
                    signalOpsQueued -= 1
                    #endif
                }
                // A signal is how a pane is closed: keep trying while the link comes back, unless the shell is over. A hang-up,
                // terminate or kill is recorded as pending until the daemon answers, so a close that outlives the link (or the
                // window) is finished the next time instead of leaving the shell to be adopted as a tab.
                let kills = name != .interrupt
                if kills { tracker?.beginKill(id) }
                let outcome = await Self.signal(host: host, streamID: id, name) { [self] in lock.withLock { closed || ended } }
                switch outcome {
                case .delivered, .gone:
                    if kills { tracker?.completeKill(id) }
                case .undelivered where kills:
                    // The link stayed down for the whole retry: the close must not wait on a shell it cannot reach. The pane ends
                    // here (its exit status was the only thing the session still waited for); the kill stays pending.
                    #if DEBUG
                    Self.noteExhausted()
                    #endif
                    finish(.exited(-1))
                case .undelivered, .abandoned:
                    break
                }
            }
        }
    }
}

#endif
