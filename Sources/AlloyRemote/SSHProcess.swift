import AlloyCore
import Foundation

/// One `ssh` child process with stdin, stdout and stderr wired for the link and the installer. Follows `ServerProcess`'s
/// pipe and exit handling, with two differences: stdout is read through an `FDReader` (backpressure, so a slow consumer
/// never makes this side buffer without limit) and stderr keeps a bounded tail for classifying a failure.
///
/// Only the child this object started is ever signalled, and it is always reaped by its termination handler.
final class SSHProcess: @unchecked Sendable {
    static let stderrLimit = 16 * 1024
    /// How long to wait for stderr's EOF after the process ended (a grandchild may hold the pipe).
    private static let eofGrace: DispatchTimeInterval = .seconds(2)

    private let process = Process()
    private let stdinHandle: FileHandle
    private let outHandle: FileHandle
    let reader: FDReader
    private let writeQueue = DispatchQueue(label: "alloy.ssh.stdin")
    private let lock = NSLock()
    private var stderrBuffer = Data()
    private var stderrTotal = 0
    private var exitCode: Int32?
    private var subscribers: [UUID: AsyncStream<Int32>.Continuation] = [:]
    private var stdinClosed = false  // touched only on writeQueue
    private var ioFinished = false

    /// `environment` overrides entries of this process's environment for the child (nil removes one); tests use it so they
    /// never have to change the real environment.
    init(argv: [String], environment: [String: String?] = [:]) throws {
        precondition(!argv.isEmpty)
        if !environment.isEmpty { process.environment = SSHProcess.environment(applying: environment) }
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        stdinHandle = inPipe.fileHandleForWriting
        outHandle = outPipe.fileHandleForReading
        reader = FDReader(fd: outHandle.fileDescriptor)
        let errHandle = errPipe.fileHandleForReading

        let errEOF = DispatchGroup()
        errEOF.enter()
        errHandle.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                errEOF.leave()
            } else {
                self?.appendStderr(data)
            }
        }
        // Strong on purpose: the owner lives until the child has been reaped and its exit published.
        process.terminationHandler = { [self] proc in
            let code = proc.terminationReason == .uncaughtSignal ? 128 + proc.terminationStatus : proc.terminationStatus
            // Publish only after stderr drained (or the grace passed), so the last words are not lost.
            DispatchQueue.global().async { [self] in
                _ = errEOF.wait(timeout: .now() + Self.eofGrace)
                errHandle.readabilityHandler = nil
                try? errHandle.close()
                publishExit(code)
            }
        }
        do { try withDefaultSignalMask { try process.run() } } catch {
            errHandle.readabilityHandler = nil
            for h in [inPipe.fileHandleForReading, inPipe.fileHandleForWriting, outPipe.fileHandleForReading,
                      outPipe.fileHandleForWriting, errHandle, errPipe.fileHandleForWriting] {
                try? h.close()
            }
            process.terminationHandler = nil
            throw SSHError.exited(-1, "cannot start \(argv[0]): \(error.localizedDescription)")
        }
        #if canImport(Darwin)
        _ = fcntl(stdinHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif // Linux: Task 5 ignores SIGPIPE process-wide in the daemon
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
    }

    static func environment(applying overrides: [String: String?]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for (key, value) in overrides { env[key] = value }
        return env
    }

    private func appendStderr(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        stderrTotal += data.count
        stderrBuffer.append(data)
        if stderrBuffer.count > Self.stderrLimit { stderrBuffer = Data(stderrBuffer.suffix(Self.stderrLimit)) }
    }

    private func publishExit(_ code: Int32) {
        lock.lock()
        exitCode = code
        let subs = subscribers
        subscribers = [:]
        lock.unlock()
        for (_, c) in subs { c.yield(code); c.finish() }
    }

    var stderrTail: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: stderrBuffer, as: UTF8.self)
    }

    /// A position in the stderr stream; `stderrTail(since:)` then returns only what ssh wrote after it.
    var stderrMark: Int { lock.lock(); defer { lock.unlock() }; return stderrTotal }

    func stderrTail(since mark: Int) -> String {
        lock.lock(); defer { lock.unlock() }
        let fresh = min(max(stderrTotal - mark, 0), stderrBuffer.count)
        return String(decoding: stderrBuffer.suffix(fresh), as: UTF8.self)
    }

    /// Yields the exit status once the process has ended (128 + signal when killed), then finishes. A late subscriber still
    /// receives it.
    var exited: AsyncStream<Int32> {
        let (stream, cont) = AsyncStream<Int32>.makeStream()
        lock.lock()
        if let code = exitCode {
            lock.unlock()
            cont.yield(code); cont.finish()
        } else {
            subscribers[UUID()] = cont
            lock.unlock()
        }
        return stream
    }

    /// The exit status, waiting for it.
    func waitExit() async -> Int32 {
        for await code in exited { return code }
        return -1
    }

    var isRunning: Bool { process.isRunning }

    /// Writes to the child's stdin; returns once every byte is written.
    func send(_ data: Data) async throws {
        guard isRunning else { throw MuxError.closed }
        let handle = stdinHandle
        let queue = writeQueue
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            queue.async {
                if self.stdinClosed { c.resume(throwing: MuxError.closed); return }
                do { try fdWriteAll(handle.fileDescriptor, data); c.resume() } catch { c.resume(throwing: MuxError.closed) }
            }
        }
    }

    /// Closes the child's stdin (it sees EOF), waiting at most `limit`: a write stuck behind a child that stopped reading holds
    /// the write queue, and the close then happens only once that write fails (`terminate()` makes it fail). Returns whether
    /// the close was done in time.
    @discardableResult
    func closeInput(within limit: Duration = .seconds(2)) async -> Bool {
        let handle = stdinHandle
        let once = Once()
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            writeQueue.async {
                if !self.stdinClosed { self.stdinClosed = true; try? handle.close() }
                if once.take() { c.resume(returning: true) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(limit.nanoseconds)) {
                if once.take() { c.resume(returning: false) }
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false
        func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
    }

    func terminate() {
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGTERM)
    }

    /// Waits up to `grace` for the child to exit by itself (call `closeInput` first), then SIGTERM, then SIGKILL after 2 s.
    /// Returns once the child has ended (or could not be ended). Then releases the stdout descriptor.
    func stop(grace: Duration) async {
        if !(await waitEnded(grace)) {
            terminate()
            if !(await waitEnded(.seconds(2))) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                _ = await waitEnded(.seconds(2))
            }
        }
        finishIO()
    }

    private func waitEnded(_ limit: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limit)
        while isRunning, clock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return !isRunning
    }

    /// Ends the stdout reader and closes its descriptor once the reader thread has left (never while it may still `read`).
    func finishIO() {
        lock.lock()
        if ioFinished { lock.unlock(); return }
        ioFinished = true
        lock.unlock()
        reader.stop()
        let reader = reader, handle = outHandle
        Task.detached { await reader.waitUntilEnded(); try? handle.close() }
    }
}

/// The outcome of a one-shot ssh command.
struct SSHResult: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: String
}

extension Duration {
    var nanoseconds: Int { Int(components.seconds) * 1_000_000_000 + Int(components.attoseconds / 1_000_000_000) }
}

/// How long a one-shot ssh command may take.
enum SSHDeadline: Sendable {
    /// At most this long in all.
    case total(Duration)
    /// At most this long without progress (a chunk of input written, or of output read).
    case stall(Duration)
}

enum SSHCommand {
    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var last = ContinuousClock.now
        private var expired = false
        private var finalDue: ContinuousClock.Instant?
        func touch() { lock.withLock { last = .now } }
        /// Set when the last input byte is written: from then on the deadline is this instant, whatever the progress.
        var finalDeadline: ContinuousClock.Instant? { get { lock.withLock { finalDue } } set { lock.withLock { finalDue = newValue } } }
        var lastProgress: ContinuousClock.Instant { lock.withLock { last } }
        var timedOut: Bool { get { lock.withLock { expired } } set { lock.withLock { expired = newValue } } }
    }

    /// Runs `command` on the host (the command string comes only from fixed text and a validated version, see `HostInstaller`),
    /// optionally feeding `input` (a local file, its decompressed bytes when `gunzipInput`) to its stdin in chunks. Keeps at most `outputLimit` bytes of stdout. Past the
    /// deadline the ssh child is ended and `SSHError.timedOut` thrown.
    static func run(_ target: SSHTarget, command: String, input: URL? = nil, gunzipInput: Bool = false, outputLimit: Int = 64 * 1024,
                    deadline: SSHDeadline = .total(.seconds(30)), environment: [String: String?] = [:]) async throws -> SSHResult {
        let proc = try SSHProcess(argv: SSHLink.argv(target, remoteCommand: command, environment: environment), environment: environment)
        let progress = Progress()
        let start = ContinuousClock.now
        let watchdog = Task {
            let clock = ContinuousClock()
            while !Task.isCancelled {
                let due: ContinuousClock.Instant
                switch deadline {
                case .total(let limit): due = start.advanced(by: limit)
                case .stall(let limit): due = progress.finalDeadline ?? progress.lastProgress.advanced(by: limit)
                }
                if clock.now >= due {
                    progress.timedOut = true
                    await proc.stop(grace: .zero)
                    return
                }
                try? await Task.sleep(until: due, clock: clock)
            }
        }
        defer { watchdog.cancel() }
        return try await withTaskCancellationHandler {
            let stream = proc.reader.stream()
            let out = Task { () -> Data in
                var data = Data()
                for await chunk in stream {
                    progress.touch()
                    if data.count < outputLimit { data.append(chunk.prefix(outputLimit - data.count)) }
                }
                return data
            }
            if let input {
                do {
                    var written = 0
                    if gunzipInput {
                        try await GzipFile.forEachChunk(of: input) { chunk in
                            try await proc.send(chunk)
                            written += chunk.count
                            progress.touch()
                        }
                    } else {
                        let file = try FileHandle(forReadingFrom: input)
                        defer { try? file.close() }
                        while let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty {
                            try await proc.send(chunk)
                            written += chunk.count
                            progress.touch()
                        }
                    }
                    // Everything is on its way. What the host still has to take in (ssh and the pipes buffer some of it) is
                    // bounded by the data's size at a slow 64 KiB/s plus the stall limit, so a healthy slow upload is not killed.
                    if case .stall(let limit) = deadline {
                        progress.finalDeadline = ContinuousClock.now.advanced(by: limit + .seconds(written / (64 * 1024)))
                    }
                } catch {
                    // The child ended early (its status says why) or the local file could not be read.
                    if !(error is MuxError) { await proc.closeInput(); await proc.stop(grace: .seconds(1)); out.cancel(); throw error }
                }
            }
            await proc.closeInput()
            let status = await proc.waitExit()
            let stdout = await out.value
            proc.finishIO()
            if progress.timedOut { throw SSHError.timedOut(SSHError.tail(proc.stderrTail)) }
            return SSHResult(status: status, stdout: stdout, stderr: proc.stderrTail)
        } onCancel: {
            proc.terminate()
        }
    }
}
