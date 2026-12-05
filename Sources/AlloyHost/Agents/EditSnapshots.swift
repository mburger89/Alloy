import AlloyCore
import AlloyRemote
import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Attributes the edits a Claude session makes on this server while no Mac is attached.
///
/// Claude's own edit tools (Edit, Write, MultiEdit, NotebookEdit) write the file themselves, so the daemon never sees the change the
/// way it sees an ACP agent's `fs/write_text_file`. It does see the session's PreToolUse and PostToolUse hooks (`alloy-host hook`):
/// at PreToolUse of an edit tool the file the tool names is snapshotted (SHA-256, plus its content when at most `contentLimit`), and at
/// the PostToolUse of the same `tool_use_id` the file is read again. When either hook ran while no Mac owned the project's root, and the
/// file changed, a `WhileAwayEntry` (with the tool use's id) goes into the project's while-away log, exactly as an ACP write's does; the
/// Mac imports it on its next attach and records the edit as the session's, not as an outside change.
///
/// Where a snapshot lives: a 0600 file in the session's launch directory (`HostLaunchFiles`, 0700), named by the SHA-256 of the tool use's
/// id, never in memory. A header line (JSON) is followed by the content, if it was kept. The directory goes when the session ends and at
/// daemon start, which removes any snapshot whose PostToolUse never came. At most `maxPerSession` snapshots exist for one session: past
/// that the oldest goes.
///
/// Only a file under the session's project root is looked at (the path is resolved by `ACPPathPolicy`: `..` and a symlink out of the root
/// are refused, and nothing is snapshotted). A file over `contentLimit` is recorded by its hashes alone (the Mac then learns that it
/// changed, and its watcher sees the change); one over `hashLimit` is not snapshotted at all (hashing it would outlast the hook).
struct EditSnapshots: Sendable {
    /// The most of a file a snapshot keeps as text: what the while-away log keeps of an entry's text (`WhileAwayLog.textLimit`); a larger
    /// file is recorded by its hashes alone (the log would drop the text anyway, and a copy of it would only slow the hook).
    static let contentLimit = WhileAwayLog.textLimit
    /// The largest file that is hashed at all.
    static let hashLimit = 256 << 20
    /// Snapshots one session keeps at once; past it the oldest is dropped.
    static let maxPerSession = 64
    static let tools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]
    static let filePrefix = "edit-"

    let launchFiles: HostLaunchFiles
    let log: @Sendable (_ root: String) -> WhileAwayLog
    var now: @Sendable () -> Date = Date.init

    /// The file an edit-tool hook names, resolved and checked to lie under `root`.
    struct Target: Sendable, Equatable {
        var rel: String
        var url: URL
    }

    /// Whether `body` is an edit tool's hook with a `tool_use_id` (no file I/O: the path is resolved later, on a worker).
    static func editToolUse(in body: JSONValue) -> String? {
        guard let tool = body["tool_name"]?.stringValue, tools.contains(tool),
              let id = body["tool_use_id"]?.stringValue, !id.isEmpty else { return nil }
        return id
    }

    /// Deletes the snapshot of `toolUseID` (PostToolUse whose path no longer resolves, or any other end of the tool use).
    func discard(session: UUID, toolUseID: String) { unlink(file(session, toolUseID: toolUseID).path) }

    /// What the hook body names, or nil: not an edit tool, no `tool_use_id`, no path, or a path outside `root`.
    static func target(of body: JSONValue, root: String) -> (toolUseID: String, target: Target)? {
        guard let tool = body["tool_name"]?.stringValue, tools.contains(tool),
              let toolUseID = body["tool_use_id"]?.stringValue, !toolUseID.isEmpty,
              let input = body["tool_input"], case .object = input,
              let named = input["file_path"]?.stringValue ?? input["notebook_path"]?.stringValue, !named.isEmpty else { return nil }
        let policy = ACPPathPolicy(root: URL.hostPath(root, isDirectory: true))
        // A relative path is the session's own (its working directory, which the hook reports), not the project root's.
        let base = body["cwd"]?.stringValue.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? root
        let absolute = named.hasPrefix("/") ? named : base + "/" + named
        guard case .success(let url) = policy.resolve(absolute), let rel = policy.relative(url), !rel.isEmpty else { return nil }
        return (toolUseID, Target(rel: rel, url: url))
    }

    // MARK: Snapshot files

    private struct Header: Codable {
        var path: String
        var absent: Bool
        var sha256: String?
        /// A Mac owned the root when the PreToolUse hook ran.
        var owned: Bool
        /// Bytes of content after the header line (0: the hash alone).
        var contentBytes: Int
    }

    private func directory(_ session: UUID) -> URL { launchFiles.directory(for: session) }

    private func file(_ session: UUID, toolUseID: String) -> URL {
        let name = SHA256.hash(data: Data(toolUseID.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory(session).appendingPathComponent(Self.filePrefix + name)
    }

    /// The file's state, nil when it cannot be read as a regular file of at most `hashLimit` bytes (then nothing is recorded for it).
    struct Reading: Sendable {
        var absent: Bool
        var sha256: String?
        var content: Data?
    }

    static func state(of url: URL) -> Reading? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 { return errno == ENOENT ? Reading(absent: true, sha256: nil, content: nil) : nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let size = Int(info.st_size)
        guard size <= hashLimit else { return nil }
        var hasher = SHA256()
        var kept = Data()
        let keep = size <= contentLimit
        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        var total = 0
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            total += n
            if total > hashLimit { return nil }
            hasher.update(data: chunk[0 ..< n])
            if keep { kept.append(contentsOf: chunk[0 ..< n]) }
        }
        let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        // A file that grew past the limit while it was read keeps its hash alone.
        return Reading(absent: false, sha256: sha, content: keep && kept.count <= contentLimit ? kept : nil)
    }

    /// PreToolUse: snapshots `target` for `toolUseID`. `owned`: a Mac owns the session's root now. Nothing happens when the session's
    /// launch directory is gone (it ended) or the file cannot be read.
    func before(session: UUID, toolUseID: String, target: Target, owned: Bool) {
        guard FileManager.default.fileExists(atPath: directory(session).path), let reading = Self.state(of: target.url) else { return }
        let header = Header(path: target.rel, absent: reading.absent, sha256: reading.sha256, owned: owned, contentBytes: reading.content?.count ?? 0)
        guard var head = try? JSONEncoder().encode(header) else { return }
        head.append(0x0A)
        prune(session)
        let url = file(session, toolUseID: toolUseID)
        unlink(url.path)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        // The header, then the content, each written from where it is (no second copy of a large file is made to join them).
        guard Self.writeAll(fd, head), reading.content.map({ Self.writeAll(fd, $0) }) ?? true else { unlink(url.path); return }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < raw.count {
                let n = write(fd, base + written, raw.count - written)
                if n < 0 { if errno == EINTR { continue }; return false }
                written += n
            }
            return true
        }
    }

    /// PostToolUse: reads the file again and, when it changed and a Mac did not own the root at both hooks, appends the session's entry.
    /// The snapshot is deleted either way. Returns the entry appended (tests read it).
    @discardableResult
    func after(session: UUID, toolUseID: String, root: String, owned: Bool) -> WhileAwayEntry? {
        let url = file(session, toolUseID: toolUseID)
        defer { unlink(url.path) }
        // The header first: a fully attached edit (a Mac at both hooks) needs nothing else, so its content is never read.
        guard let header = Self.loadHeader(url), header.owned == false || owned == false, let snapshot = Self.load(url) else { return nil }
        // Resolved again: a symlink swapped in since the snapshot must not lead out of the project.
        let policy = ACPPathPolicy(root: URL.hostPath(root, isDirectory: true))
        guard case .success(let target) = policy.resolve(snapshot.header.path), policy.relative(target) == snapshot.header.path else { return nil }
        guard let reading = Self.state(of: target), !reading.absent, let afterSHA = reading.sha256 else { return nil }
        if !snapshot.header.absent, snapshot.header.sha256 == afterSHA { return nil }  // nothing changed
        let entry = WhileAwayEntry(
            sessionID: session, path: snapshot.header.path, date: now(),
            beforeSHA256: snapshot.header.absent ? nil : snapshot.header.sha256, afterSHA256: afterSHA,
            before: snapshot.content.flatMap { Self.text($0) }, after: reading.content.flatMap { Self.text($0) }, toolUseID: toolUseID)
        do { try log(root).append(entry) } catch is WhileAwayLog.Full {
            Daemon.logger.error("while-away log is full: an edit of \(snapshot.header.path, privacy: .private) is not recorded; the Mac's watcher will see the file change")
            return nil
        } catch {
            Daemon.logger.error("while-away log: could not record an edit of \(snapshot.header.path, privacy: .private): \(String(describing: error), privacy: .public)")
            return nil
        }
        return entry
    }

    /// The text of `data`, nil when it is not UTF-8 or past what the log keeps as text (`WhileAwayLog.textLimit`: it would drop it anyway).
    private static func text(_ data: Data) -> String? {
        data.count <= WhileAwayLog.textLimit ? String(data: data, encoding: .utf8) : nil
    }

    /// Just the header line of a snapshot file (at most 64 KiB read).
    private static func loadHeader(_ url: URL) -> Header? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 64 << 10), let newline = head.firstIndex(of: 0x0A) else { return nil }
        return try? JSONDecoder().decode(Header.self, from: head[head.startIndex ..< newline])
    }

    private static func load(_ url: URL) -> (header: Header, content: Data?)? {
        guard let data = try? Data(contentsOf: url), let newline = data.firstIndex(of: 0x0A),
              let header = try? JSONDecoder().decode(Header.self, from: data[data.startIndex ..< newline]) else { return nil }
        let rest = data[data.index(after: newline)...]
        return (header, header.contentBytes > 0 && rest.count == header.contentBytes ? Data(rest) : nil)
    }

    /// Snapshot files of `session` now, oldest first.
    func snapshotFiles(_ session: UUID) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory(session), includingPropertiesForKeys: [.contentModificationDateKey], options: [])) ?? []
        return entries.filter { $0.lastPathComponent.hasPrefix(Self.filePrefix) }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a == b ? $0.lastPathComponent < $1.lastPathComponent : a < b
        }
    }

    /// Makes room for one more: the oldest snapshots go until fewer than `maxPerSession` remain.
    private func prune(_ session: UUID) {
        let all = snapshotFiles(session)
        guard all.count >= Self.maxPerSession else { return }
        for old in all.prefix(all.count - Self.maxPerSession + 1) { unlink(old.path) }
    }
}
