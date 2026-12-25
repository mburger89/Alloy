import AlloyCore
import AlloyRemote
import AlloyRPC
import Foundation

/// The `fs/read_text_file` and `fs/write_text_file` handler of an ACP agent that runs in the daemon.
///
/// Attached (a Mac owns the session's root): both go to that Mac as `acp.fs.read` and `acp.fs.write`, so they reach its buffers,
/// ledger, overlap check and approval cards exactly as a local agent's do. An error the Mac answers with (a refused path, a denied
/// approval) is the agent's error; it is never retried against the disk. A `clientBusy` answer (the Mac is at its limit of daemon
/// requests) is sent again with a short pause while that Mac is still the owner, up to the forward timeout (`ForwardRequest`); a Mac that
/// cannot serve now (reconnecting) answers `clientUnavailable`, which is served from the disk at once.
///
/// Detached (nobody owns the root), or when the request could not get an answer (no connection, closed, timed out, too many in
/// flight, no handler): the request is served once from this server's disk, never again:
///  - the path is resolved by `ACPPathPolicy(root:)`, so `..` and a symlink out of the root are refused;
///  - a read is capped at `Workspace.acpReadLimit` (16 MiB);
///  - a write to a protected path waits for the Mac's approval, a synthesized `acp-fs-h<n>` prompt that survives a detach;
///  - each write lands in the `WhileAwayLog` for the Mac to import.
/// A write the Mac applied before its answer was lost is therefore written twice with the same text, and logged; the Mac skips
/// the entry on import (`WhileAwayEntry.key`).
final class HostACPFiles: ACPFileHandling, @unchecked Sendable {
    struct Failure: Error, LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// How long a request to the Mac may take. A protected write waits on a person: past this it is served here, where the same
    /// approval is asked again.
    static let forwardTimeout: Duration = .seconds(30)
    /// The most of a written text an approval prompt shows.
    static let previewLimit = 2000

    private let sessionID: UUID
    private let root: String
    private let projects: Projects
    private let log: WhileAwayLog
    private let policy: ACPPathPolicy
    private let timeout: Duration
    private let now: @Sendable () -> Date

    /// A weak reference: the session owns the transport, which keeps its configuration and so this object, so a strong one would be a
    /// cycle that keeps every ACP session alive for the daemon's lifetime. The service holds the session for as long as it is wanted.
    private struct State {
        weak var session: HostAgentSession?
        var counter = 0
    }

    private let state = Locked(State())

    /// `root` is the project's real root path.
    init(sessionID: UUID, root: String, projects: Projects, log: WhileAwayLog,
         timeout: Duration = HostACPFiles.forwardTimeout, now: @escaping @Sendable () -> Date = Date.init) {
        self.sessionID = sessionID
        self.root = root
        self.projects = projects
        self.log = log
        self.timeout = timeout
        self.now = now
        policy = ACPPathPolicy(root: URL.hostPath(root, isDirectory: true))
    }

    /// The session whose prompts carry the approvals of detached protected writes (set once the session exists).
    func bind(session: HostAgentSession) { state.withLock { $0.session = session } }

    // MARK: ACPFileHandling

    func readTextFile(path: String, line: Int?, limit: Int?) async throws -> String {
        do {
            let outcome: ForwardRequest.Outcome<HostRPC.AcpFsReadResult> = try await ForwardRequest.send(
                .acpFsRead, HostRPC.AcpFsReadParams(sessionID: sessionID, path: path, line: line, limit: limit),
                owner: { [projects, root] in projects.ownerConnection(root: root) }, root: root, timeout: timeout, busyBudget: timeout)
            if case .value(let reply) = outcome { return reply.content }
        } catch let error as JSONRPCError {
            // A link failure is served from here; the Mac's own answer is the agent's.
            if !Self.isLinkFailure(error) { throw Failure(error.message) }
        }
        return try await readFromDisk(path: path, line: line, limit: limit)
    }

    func writeTextFile(path: String, content: String) async throws {
        // Past what the Mac reads back (`Workspace.acpReadLimit`) a write is refused: it would not fit the Mac's buffers and ledger, and
        // the prompt and the while-away entry that carry it would be larger than the link's frames.
        guard content.utf8.count <= Workspace.acpReadLimit else { throw Failure("The text to write is too large (over \(Workspace.acpReadLimit >> 20) MiB).") }
        var afterForward = false
        let earlier = Locked(false)  // a request a takeover cancelled mid-flight, which may have run
        do {
            let outcome: ForwardRequest.Outcome<HostRPC.Empty> = try await ForwardRequest.send(
                .acpFsWrite, HostRPC.AcpFsWriteParams(sessionID: sessionID, path: path, content: content),
                owner: { [projects, root] in projects.ownerConnection(root: root) }, root: root, timeout: timeout, busyBudget: timeout,
                mayHaveRun: { earlier.withLock { $0 = true } })
            switch outcome {
            case .value: return
            case .noOwner(let attempted): afterForward = attempted  // the Mac left while the request waited for room
            }
        } catch let error as JSONRPCError {
            if !Self.isLinkFailure(error) { throw Failure(error.message) }
            afterForward = earlier.withLock { $0 } || Self.mayHaveRun(error)
        }
        try await writeToDisk(path: path, content: content, afterForward: afterForward)
    }

    /// Whether a failed request says nothing of the file (the Mac was not reached, or never answered): the request is then
    /// served from this disk. An answer with any other error is the Mac's decision.
    static func isLinkFailure(_ error: JSONRPCError) -> Bool {
        error == .connectionClosed || error == .timedOut || error == .queueFull
            || error.code == HostRPC.ErrorCode.clientBusy.rawValue || error.code == HostRPC.ErrorCode.clientUnavailable.rawValue
            || error.code == JSONRPCError.methodNotFoundCode || error.code == JSONRPCError.requestCancelled
    }

    /// Whether a link failure leaves open that the Mac ran the request (its answer was lost, or the link dropped with it in flight): only
    /// then is the while-away entry of the daemon's own write marked `afterForward`, to be matched against a write the Mac applied. A Mac that
    /// answered busy or unavailable, an old one without the method, and a request that never left, did nothing.
    static func mayHaveRun(_ error: JSONRPCError) -> Bool {
        error == .timedOut || error == .connectionClosed || error.code == JSONRPCError.requestCancelled
    }

    // MARK: Detached

    private func resolve(_ path: String) throws -> URL {
        switch policy.resolve(path) {
        case .success(let url): return url
        case .failure(let error): throw Failure(error.localizedDescription)
        }
    }

    private func readFromDisk(path: String, line: Int?, limit: Int?) async throws -> String {
        let url = try resolve(path)
        let rel = policy.relative(url) ?? path
        let text: String = try await Daemon.workers.run {
            let fs = LocalFileSystem()
            guard let stamp = fs.stampBlocking(url) else { throw Failure("No such file: \(rel)") }
            guard stamp.size <= Workspace.acpReadLimit else { throw Failure("\(rel) is too large to read as text.") }
            guard let data = try? fs.readBlocking(url, limit: Workspace.acpReadLimit), let text = String(data: data, encoding: .utf8) else {
                throw Failure("\(rel) is not a UTF-8 text file.")
            }
            return text
        }
        return Workspace.slice(text, line: line, limit: limit).0
    }

    private func writeToDisk(path: String, content: String, afterForward: Bool) async throws {
        let url = try resolve(path)
        guard let rel = policy.relative(url) else { throw Failure(ACPPathError.outsideProject.localizedDescription) }
        let protected = policy.isProtected(url) || policy.isProtected(policy.lexicalURL(path))
        if protected {
            let approval = await askApproval(rel: rel, url: url, content: content)
            guard approval.allowed else { throw Failure(approval.refusal ?? "The user did not allow writing \(rel).") }
        }
        let policy = policy
        let entry: WhileAwayEntry = try await Daemon.workers.run { [sessionID, now] in
            // Resolved again right before the write: a path that now leads elsewhere (a symlink swapped in meanwhile) is refused.
            guard case .success(let again) = policy.resolve(path), again == url else { throw Failure("The path changed while it was written: \(rel)") }
            let fs = LocalFileSystem()
            var before: String?
            if fs.stampBlocking(url) != nil { before = (try? fs.readBlocking(url, limit: Workspace.acpReadLimit)).flatMap { String(data: $0, encoding: .utf8) } }
            try fs.createDirectoryBlocking(url.deletingLastPathComponent())
            _ = try fs.replaceAtomicallyBlocking(Data(content.utf8), at: url, unlessMovedFrom: nil)
            return WhileAwayEntry(sessionID: sessionID, path: rel, date: now(), beforeSHA256: before.map(WhileAwayEntry.hash),
                                  afterSHA256: WhileAwayEntry.hash(content), before: before, after: content,
                                  afterForward: afterForward ? true : nil)
        }
        do { try log.append(entry) } catch is WhileAwayLog.Full {
            Daemon.logger.error("while-away log is full: a write of \(rel, privacy: .private) is not recorded; the Mac's watcher will see the file change")
        } catch {
            Daemon.logger.error("while-away log: could not record a write of \(rel, privacy: .private): \(String(describing: error), privacy: .private)")
        }
    }

    private func askApproval(rel: String, url: URL, content: String) async -> (allowed: Bool, refusal: String?) {
        let (session, number) = state.withLock { s -> (HostAgentSession?, Int) in s.counter += 1; return (s.session, s.counter) }
        guard let session else { return (false, nil) }
        let input: JSONValue = .object(["file_path": .string(url.path), "content_preview": .string(String(content.prefix(Self.previewLimit)))])
        let request = ControlRequest(requestID: "acp-fs-h\(number)", kind: .canUseTool(
            toolName: "Write", input: input, description: "The agent wants to write the protected file \(rel)", toolUseID: nil, suggestions: []))
        return await session.askApprovalOutcome(request)
    }
}
