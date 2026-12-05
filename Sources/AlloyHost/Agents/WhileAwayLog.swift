import AlloyCore
import AlloyRemote
import Foundation

/// The writes agents made on this server while no Mac was attached: one JSON line per write, in `<project store>/while-away.jsonl`
/// (mode 0600). The Mac reads them (`agent.whileAway`) when it attaches, imports them, then clears what it imported
/// (`agent.whileAwayClear`).
///
/// Bounded: the file never grows past `cap` (64 MiB). An entry that would not fit with its texts is kept as its hashes alone, so
/// the Mac still learns that the file changed and to what; the last eighth of the cap (`reserve`) is for those alone. If even that does not fit the log is full: the entry is refused
/// (`Full`), never an older one dropped, because the Mac clears what it read by position. The write itself is on the disk
/// all the same, and the Mac's watcher sees the file change.
/// A log is a handle on a file: any number of `WhileAwayLog`s over one directory share one lock, so appends, reads and clears are
/// serialized.
struct WhileAwayLog: Sendable {
    static let defaultCap = 64 * 1024 * 1024
    static let fileName = "while-away.jsonl"
    /// The most of one text (`before` or `after`) an entry keeps; a larger one is left to its hash and the disk.
    static let textLimit = 4 * 1024 * 1024
    /// The most `entries` returns in one answer; the Mac clears what it took and asks again for the rest.
    static let batchBytes = 8 * 1024 * 1024

    /// The log has no room even for an entry's hashes.
    struct Full: Error {}

    let directory: URL
    let cap: Int
    /// The part of `cap` only hash-only entries may use, so a log full of texts still has room to say what changed.
    let reserve: Int

    init(directory: URL, cap: Int = WhileAwayLog.defaultCap, reserve: Int? = nil) {
        self.directory = directory
        self.cap = cap
        self.reserve = reserve ?? cap / 8
    }

    var file: URL { directory.appendingHostPath(Self.fileName, isDirectory: false) }

    /// One lock for every log of this process (appends are rare and short).
    private static let lock = NSLock()

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    /// Appends `entry` (texts dropped when they would take the file past the cap); throws `Full` when even the hashes do not fit.
    func append(_ entry: WhileAwayEntry) throws {
        try Self.lock.withLock {
            let encoder = Self.encoder()
            let big = (entry.before?.utf8.count ?? 0) > Self.textLimit || (entry.after?.utf8.count ?? 0) > Self.textLimit
            var line = try encoder.encode(big ? entry.withoutTexts : entry) + [0x0A]
            let size = Self.size(of: file)
            if size + line.count > cap - reserve {
                line = try encoder.encode(entry.withoutTexts) + [0x0A]
                guard size + line.count <= cap else { throw Full() }
            }
            try Self.append(line, to: file)
        }
    }

    /// What a line must hold to count as an entry: the fields an entry needs, none of its texts. The cursor skips (`entries(after:)`) and
    /// `clear(through:)` count with this alone, so passing over the entries a caller already took does not build their texts (a pass over
    /// a log in pages would otherwise decode the skipped part of it again for every page). A line a page returns is decoded in full.
    private struct Shape: Decodable {
        var sessionID: UUID
        var path: String
        var date: Date
        var afterSHA256: String
        var beforeSHA256: String?
        var afterForward: Bool?
        var toolUseID: String?
        var before: Anything?
        var after: Anything?
        /// Accepts any value and keeps nothing.
        struct Anything: Decodable { init(from decoder: any Decoder) throws {} }
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    /// The entries from the oldest past the first `after` (those the caller already took and has not cleared), as many as fit
    /// `maxBytes` of log (always at least one). A line that does not decode (a torn write) is skipped, and `after` and
    /// `clear(through:)` count entries the same way.
    func entries(after: Int = 0, maxBytes: Int = WhileAwayLog.batchBytes) -> [WhileAwayEntry] {
        Self.lock.withLock {
            let decoder = Self.decoder()
            var skipped = 0, taken = 0
            var result: [WhileAwayEntry] = []
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return [] }
            Self.forEachLine(in: data) { line in
                if skipped < after {
                    if (try? decoder.decode(Shape.self, from: line)) != nil { skipped += 1 }
                    return true
                }
                // At least one entry: a torn line alone must not make a page that reads as the end of the log.
                if !result.isEmpty, taken + line.count > maxBytes { return false }
                taken += line.count + 1
                if let entry = try? decoder.decode(WhileAwayEntry.self, from: line) { result.append(entry) }
                return true
            }
            return result
        }
    }

    /// Drops the first `count` entries (and any torn line before the last of them); the rest stay.
    func clear(through count: Int) throws {
        try Self.lock.withLock {
            guard count > 0 else { return }
            let decoder = Self.decoder()
            let lines = try Self.lines(of: file)
            var dropped = 0, end = 0
            while end < lines.count, dropped < count {
                if (try? decoder.decode(Shape.self, from: lines[end])) != nil { dropped += 1 }
                end += 1
            }
            try Self.write(Array(lines.dropFirst(end)), to: file)
        }
    }

    // MARK: File access

    private static func size(of file: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
    }

    private static func lines(of file: URL) throws -> [Data] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        var lines: [Data] = []
        forEachLine(in: try Data(contentsOf: file, options: .mappedIfSafe)) { lines.append($0); return true }
        return lines
    }

    /// Calls `body` with each non-empty line of `data` (the log, mapped rather than read into the heap), oldest first, until it returns
    /// false. A line is a slice of `data`: the log is read under the lock and nothing keeps a line past it; newlines are found with
    /// `memchr`, not byte by byte.
    private static func forEachLine(in data: Data, _ body: (Data) -> Bool) {
        let base = data.startIndex
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let start = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let rest = raw.count - offset
                let hit = memchr(start + offset, 0x0A, rest)
                let length = hit.map { start.distance(to: UnsafeRawPointer($0)) - offset } ?? rest
                if length > 0, !body(data[base + offset ..< base + offset + length]) { return }
                offset += length + 1
            }
        }
    }

    private static func write(_ lines: [Data], to file: URL) throws {
        let body = lines.reduce(into: Data()) { $0.append($1); $0.append(0x0A) }
        let temp = file.deletingLastPathComponent().appendingHostPath(".while-away.\(UUID().uuidString).tmp", isDirectory: false)
        guard FileManager.default.createFile(atPath: temp.path, contents: body, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            guard rename(temp.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch { try? FileManager.default.removeItem(at: temp); throw error }
    }

    private static func append(_ line: Data, to file: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: file.path) {
            guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        var out = line
        if end > 0 {
            // A line torn by a crash must not fuse with this one.
            try handle.seek(toOffset: end - 1)
            if try handle.read(upToCount: 1)?.first != 0x0A { out.insert(0x0A, at: 0) }
            try handle.seekToEnd()
        }
        try handle.write(contentsOf: out)
    }
}

extension Projects {
    /// The while-away log of the project whose real root is `root`: in its store directory, beside its other state.
    func whileAwayLog(root: String) -> WhileAwayLog {
        WhileAwayLog(directory: URL.hostPath(storeRoot, isDirectory: true).appendingHostPath(ProjectStoreKey.of(root: root), isDirectory: true))
    }
}
