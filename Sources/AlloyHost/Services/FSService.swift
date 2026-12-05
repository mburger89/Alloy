import AlloyCore
import AlloyRemote
import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The `fs.*` methods: `LocalFileSystem` on the server, 1:1. The blocking I/O runs on the daemon's worker pool
/// (`Daemon.workers`), never on the cooperative pool.
///
/// Memory: a read first takes twice its expected size from the daemon-wide payload budget (`Daemon.payloadBudget`, 64 MiB; a read
/// larger than the budget runs alone), and gives it back once the result blob has gone to the mux. Reads are also clamped so one
/// answer can never pass the blob cap: a file (or limit) larger than the cap is read up to the cap plus one byte, and sending
/// that raises `blobTooLarge` instead of buffering a huge file.
///
/// Writes (`replaceAtomically`, `write`, `append`, `remove`, `move`, `createDirectory`) go in this order: claim the request's
/// blobs, get a worker, then on the worker `Projects.beginWrite` (ownership check and a lease under one lock), the syscall, end
/// the lease. See `Projects` for what that guarantees across a takeover.
struct FSService: HostService {
    let projects: Projects
    let fs = LocalFileSystem()

    /// Matches `BlobStore`'s default cap.
    static let blobCap = 64 << 20

    private func clamp(_ limit: Int?) -> Int { min(limit ?? Self.blobCap + 1, Self.blobCap + 1) }

    /// The bytes a read of `url` may hold in memory, for the budget. `stat` (it never blocks on a fifo) decides: a regular file
    /// is charged its size; a fifo or a socket nothing, since neither gives bytes (`LocalFileSystem` answers a fifo without
    /// reading it, and a socket cannot be opened); anything else (a character device such as /dev/zero) the limit itself, the
    /// most a read of it can give. The read always asks for the client's `limit`, so a file that grows after the check gives
    /// what `LocalFileSystem` gives on the final file.
    private func expectedBytes(_ url: URL, limit: Int) -> Int {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return 0 }
        switch st.st_mode & S_IFMT {
        case S_IFREG: return min(limit, Int(st.st_size))
        case S_IFIFO, S_IFSOCK: return 0
        default: return limit
        }
    }

    /// Test hook: runs between the size check and the read of a budgeted read (a test grows the file there).
    nonisolated(unsafe) static var testHookAfterPlan: (@Sendable (URL) -> Void)?

    /// Holds the payload budget for the expected size of a read of `url` around `body`, which ends once the result blob has
    /// been handed to the mux; the budget is given back right then. The frames still queued for the socket are bounded by the
    /// connection's writer queue (16 MiB), so the live bytes stay within the budget plus the queue. (What the allocator keeps
    /// after they are freed is another matter: see `ConnectionWriter`.)
    private func budgeted<T: Sendable>(_ url: URL, limit: Int, _ body: () async throws -> T) async throws -> T {
        let expected = try await Daemon.workers.run { expectedBytes(url, limit: limit) }
        // A read holds its bytes about twice while they are handed over (the read buffer and the `Data` that carries them).
        let granted = try await Daemon.payloadBudget.acquire(expected.multipliedReportingOverflow(by: 2).partialValue)
        defer { Daemon.payloadBudget.release(granted) }
        Self.testHookAfterPlan?(url)
        return try await body()
    }

    func register(on router: RPCRouter) {
        typealias R = HostRPC
        let fs = fs, projects = projects, pool = Daemon.workers

        router.register(.readForEditing) { (connection, p: R.ReadForEditingParams) -> R.ReadForEditingResult in
            let url = URL(fileURLWithPath: p.path), limit = clamp(p.limit)
            return try await budgeted(url, limit: limit) {
                let read = try await pool.run { fs.readForEditingBlocking(url, limit: limit) }
                return try await R.ReadForEditingResult.make(read, blobs: connection.blobs, over: connection.blobChannel)
            }
        }
        router.register(.read) { (connection, p: R.ReadParams) -> R.ReadResult in
            let url = URL(fileURLWithPath: p.path), limit = clamp(p.limit)
            return try await budgeted(url, limit: limit) {
                let data = try await pool.run { try fs.readBlocking(url, limit: limit) }
                return R.ReadResult(data: try await connection.blobs.send(data, over: connection.blobChannel))
            }
        }
        router.register(.readBytes) { (connection, p: R.ReadBytesParams) -> R.ReadBytesResult in
            let url = URL(fileURLWithPath: p.path), limit = clamp(p.limit)
            return try await budgeted(url, limit: limit) {
                guard let bytes = try await pool.run({ fs.readBytesBlocking(url, limit: limit) }) else { return R.ReadBytesResult(data: nil) }
                return R.ReadBytesResult(data: try await connection.blobs.send(Data(bytes), over: connection.blobChannel))
            }
        }
        router.register(.existingFiles) { (connection, p: R.ExistingFilesParams) -> R.ExistingFilesResult in
            let relative = try await p.relative.decode(blobs: connection.blobs)
            let found = try await pool.run { fs.existingFilesBlocking(relative, under: URL(fileURLWithPath: p.root)) }
            return R.ExistingFilesResult(paths: try await .encode(found, blobs: connection.blobs, over: connection.blobChannel))
        }
        router.register(.walkFiles) { (connection, p: R.WalkFilesParams) -> R.WalkFilesResult in
            let walked = try await pool.run {
                fs.walkFilesBlocking(under: URL(fileURLWithPath: p.root), skipping: Set(p.skipping), maxPaths: p.maxPaths)
            }
            return R.WalkFilesResult(paths: try await .encode(walked.paths, blobs: connection.blobs, over: connection.blobChannel),
                                     truncated: walked.truncated)
        }
        router.register(.stamp) { (_, p: R.PathParams) -> R.StampResult in
            R.StampResult(stamp: try await pool.run { fs.stampBlocking(URL(fileURLWithPath: p.path)) })
        }
        router.register(.lstamp) { (_, p: R.PathParams) -> R.StampResult in
            R.StampResult(stamp: try await pool.run { fs.lstampBlocking(URL(fileURLWithPath: p.path)) })
        }
        router.register(.replaceAtomically) { (connection, p: R.ReplaceAtomicallyParams) -> R.ReplaceAtomicallyResult in
            let data = try await connection.blobs.claim(p.data)
            let outcome = try await pool.run {
                let lease = try projects.beginWrite([p.path], forDelete: false, from: connection)
                defer { lease.end() }
                return try fs.replaceAtomicallyBlocking(data, at: URL(fileURLWithPath: p.path), unlessMovedFrom: p.unlessMovedFrom)
            }
            return R.ReplaceAtomicallyResult(outcome: outcome)
        }
        router.register(.write) { (connection, p: R.WriteParams) -> R.Empty in
            let data = try await connection.blobs.claim(p.data)
            try await pool.run {
                let lease = try projects.beginWrite([p.path], forDelete: false, from: connection)
                defer { lease.end() }
                try fs.writeBlocking(data, to: URL(fileURLWithPath: p.path), mode: p.mode)
            }
            return R.Empty()
        }
        router.register(.append) { (connection, p: R.AppendParams) -> R.Empty in
            let data = try await connection.blobs.claim(p.data)
            try await pool.run {
                let lease = try projects.beginWrite([p.path], forDelete: false, from: connection)
                defer { lease.end() }
                try fs.appendBlocking(data, to: URL(fileURLWithPath: p.path), mode: p.mode)
            }
            return R.Empty()
        }
        router.register(.list) { (connection, p: R.PathParams) -> R.ListResult in
            let entries = try await pool.run { try fs.listBlocking(URL(fileURLWithPath: p.path)) }
            return R.ListResult(entries: try await .encode(entries, blobs: connection.blobs, over: connection.blobChannel))
        }
        router.register(.kind) { (_, p: R.PathParams) -> R.KindResult in
            R.KindResult(kind: try await pool.run { fs.kindBlocking(URL(fileURLWithPath: p.path)) })
        }
        router.register(.isExecutable) { (_, p: R.PathParams) -> R.IsExecutableResult in
            R.IsExecutableResult(value: try await pool.run { fs.isExecutableBlocking(URL(fileURLWithPath: p.path)) })
        }
        router.register(.remove) { (connection, p: R.PathParams) -> R.Empty in
            try await pool.run {
                let lease = try projects.beginWrite([p.path], forDelete: true, from: connection)
                defer { lease.end() }
                try fs.removeBlocking(URL(fileURLWithPath: p.path))
            }
            return R.Empty()
        }
        router.register(.move) { (connection, p: R.MoveParams) -> R.Empty in
            try await pool.run {
                let lease = try projects.beginWrite([p.from, p.to], forDelete: true, from: connection)
                defer { lease.end() }
                try fs.moveBlocking(URL(fileURLWithPath: p.from), to: URL(fileURLWithPath: p.to))
            }
            return R.Empty()
        }
        router.register(.createDirectory) { (connection, p: R.PathParams) -> R.Empty in
            try await pool.run {
                let lease = try projects.beginWrite([p.path], forDelete: false, from: connection)
                defer { lease.end() }
                try fs.createDirectoryBlocking(URL(fileURLWithPath: p.path))
            }
            return R.Empty()
        }
        router.register(.realpath) { (_, p: R.PathParams) -> R.RealpathResult in
            R.RealpathResult(path: try await pool.run { fs.realpathBlocking(URL(fileURLWithPath: p.path)).path })
        }
    }
}
