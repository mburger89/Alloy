import CryptoKit
import Foundation

public struct ChangedFile: Equatable, Sendable {
    public var path: String
    /// Distinct authors, in order of their first live edit.
    public var authors: [Author]
    public init(path: String, authors: [Author]) { self.path = path; self.authors = authors }
}

/// The file ledgers of one project, keyed by project-relative path.
public struct ProjectLedger: Codable, Sendable, Equatable {
    public let projectRoot: URL
    public var files: [String: FileLedger] = [:] {
        // Any change to the files makes the tool-use index stale. Only a counter moves (no allocation on the local edit path); the index
        // is rebuilt when next asked, and `record` (the one place that adds edits with a tool use) reseeds it.
        didSet { generation = ToolIndex.nextGeneration() }
    }

    /// Where an edit made by a tool use is (its path and id). `edits(ofToolUse:)` answers from it without scanning the files.
    public struct ToolEditRef: Sendable, Equatable {
        public var path: String
        public var id: UUID
    }

    /// The edits by tool-use id and the generation of `files` they were built for. One box per ledger, shared by its copies: a copy
    /// whose `files` changed has another (globally unique) generation, so it never reads, or leaves, an index that is not its own.
    private final class ToolIndex: @unchecked Sendable {
        private static let counter = NSLock()
        nonisolated(unsafe) private static var last: UInt64 = 0
        static func nextGeneration() -> UInt64 { counter.withLock { last &+= 1; return last } }

        private let lock = NSLock()
        private var generation: UInt64 = 0
        private var built: [String: [ToolEditRef]]?

        func get(generation wanted: UInt64, from files: [String: FileLedger]) -> [String: [ToolEditRef]] {
            lock.withLock {
                if generation == wanted, let built { return built }
                var index: [String: [ToolEditRef]] = [:]
                for file in files.values {
                    for edit in file.edits { if let tool = edit.toolUseID { index[tool, default: []].append(ToolEditRef(path: edit.path, id: edit.id)) } }
                }
                generation = wanted
                built = index
                return index
            }
        }
        func current(generation wanted: UInt64) -> [String: [ToolEditRef]]? { lock.withLock { generation == wanted ? built : nil } }
        func seed(_ index: [String: [ToolEditRef]], generation wanted: UInt64) { lock.withLock { generation = wanted; built = index } }
    }

    private var generation = ToolIndex.nextGeneration()
    private let toolIndex = ToolIndex()

    /// The edits made by tool use `id`, in no particular order.
    public func edits(ofToolUse id: String) -> [ToolEditRef] { toolIndex.get(generation: generation, from: files)[id] ?? [] }

    /// Whether `result` of tool use `id` is already in the ledger: an edit of that tool use for the file the result names. (One tool use can
    /// change several files, one result each, so the tool use alone does not say.) A result that names no file counts when the tool use has
    /// any edit.
    public func hasEdit(ofToolUse id: String, for result: ToolUseResult) -> Bool {
        let refs = edits(ofToolUse: id)
        guard !refs.isEmpty else { return false }
        switch result {
        case .edit(let filePath, _, _), .write(let filePath, _, _, _, _):
            guard let rel = relativePath(filePath) else { return false }
            return refs.contains { $0.path == rel }
        case .message, .other, .none:
            return true
        }
    }

    /// Whether any edit was made by tool use `id`.
    public func hasEdit(ofToolUse id: String) -> Bool { !edits(ofToolUse: id).isEmpty }
    /// Whether this Mac's disk can answer for the project's paths (symlinks, file text). False for a project on another
    /// host, where only the lexical forms apply. Not persisted: the owning workspace sets it from its host.
    public var resolvesOnDisk: Bool
    /// Other spellings of the project root that name the same files, for a project on another host (where nothing is resolved on
    /// this Mac): the host's real root when the project is reached through a symlink, which is what a process the host launched
    /// reports. Not persisted: the owning workspace sets it once the host has answered `realpath`.
    public var realRoots: [String] = []

    public init(projectRoot: URL, resolvesOnDisk: Bool) {
        self.projectRoot = projectRoot
        self.resolvesOnDisk = resolvesOnDisk
    }

    private enum CodingKeys: String, CodingKey { case projectRoot, files }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectRoot = try c.decode(URL.self, forKey: .projectRoot)
        files = try c.decode([String: FileLedger].self, forKey: .files)
        // The owning workspace sets this from its host right after decoding; nothing reads it before. Until then it
        // fails safe: no lookup touches this Mac's disk.
        resolvesOnDisk = false
    }

    public static func == (a: ProjectLedger, b: ProjectLedger) -> Bool { a.projectRoot == b.projectRoot && a.files == b.files }

    /// Records a tool result. Ignores paths outside the project root and results that carry no file change.
    @discardableResult
    public mutating func record(_ result: ToolUseResult, author: Author, toolUseID: String?, date: Date) -> [EditRecord] {
        let known = toolIndex.current(generation: generation)  // the index as it was: reseeded with what this adds, so a run of results never rebuilds it
        let recs = recordUnindexed(result, author: author, toolUseID: toolUseID, date: date)
        if var known {
            for rec in recs { if let tool = rec.toolUseID { known[tool, default: []].append(ToolEditRef(path: rec.path, id: rec.id)) } }
            toolIndex.seed(known, generation: generation)
        }
        return recs
    }

    private mutating func recordUnindexed(_ result: ToolUseResult, author: Author, toolUseID: String?, date: Date) -> [EditRecord] {
        switch result {
        case .edit(let filePath, let originalFile, let hunks):
            guard let rel = relativePath(filePath) else { return [] }
            // The CLI has already written the file, so the pre-edit text is `originalFile`, not what is on disk.
            var ledger = files[rel] ?? FileLedger(path: rel, baseline: originalFile ?? readDisk(filePath) ?? "")
            let recs: [EditRecord]
            if let original = originalFile, ledger.canAdopt(originalFile: original),
               let produced = Self.patched(original, hunks),
               let adopted = ledger.adoptOutside(as: author, originalFile: original, newText: produced, toolUseID: toolUseID) {
                recs = [adopted]
            } else if let applied = ledger.applyPatchChecked(author: author, originalFile: originalFile, hunks: hunks,
                                                      toolUseID: toolUseID, date: date) {
                recs = applied
            } else if let disk = readDisk(filePath) {
                recs = ledger.applyFullText(author: author, newText: disk, toolUseID: toolUseID, date: date).map { [$0] } ?? []
            } else {
                recs = []
            }
            files[rel] = ledger
            return recs
        case .write(let filePath, let isCreate, let content, let originalFile, let hunks):
            guard let rel = relativePath(filePath) else { return [] }
            var ledger = files[rel] ?? FileLedger(path: rel, baseline: isCreate ? "" : (originalFile ?? ""))
            var recs: [EditRecord] = []
            var trial = ledger
            if !isCreate, let original = originalFile, ledger.canAdopt(originalFile: original),
               let adopted = ledger.adoptOutside(as: author, originalFile: original, newText: content, toolUseID: toolUseID) {
                files[rel] = ledger
                return [adopted]
            }
            if !isCreate, originalFile != nil,
               let applied = trial.applyPatchChecked(author: author, originalFile: originalFile, hunks: hunks,
                                                     toolUseID: toolUseID, date: date),
               TextDiff.same(trial.text.text, content) {
                ledger = trial
                recs = applied
            } else {
                recs = ledger.applyFullText(author: author, newText: content, toolUseID: toolUseID, date: date).map { [$0] } ?? []
            }
            files[rel] = ledger
            return recs
        case .message, .other, .none:
            return []
        }
    }

    /// Files with at least one live edit, sorted by path.
    public func changedFiles() -> [ChangedFile] {
        files.keys.sorted().compactMap { path in
            var authors: [Author] = []
            guard let edits = files[path]?.edits else { return nil }
            for e in edits where e.state == .live && !authors.contains(e.author) { authors.append(e.author) }
            return authors.isEmpty ? nil : ChangedFile(path: path, authors: authors)
        }
    }

    /// `original` with `hunks` applied, or nil when they do not apply.
    private static func patched(_ original: String, _ hunks: [PatchHunk]) -> String? {
        var tl = TextLines(original)
        guard let lines = try? Patch.apply(hunks, to: tl.lines) else { return nil }
        if tl.lines.isEmpty { tl.hasTrailingNewline = true }
        tl.lines = lines
        return tl.text
    }

    // MARK: Paths

    private func readDisk(_ path: String) -> String? {
        // host-local: a project on another host has no file on this Mac's disk to fall back to.
        resolvesOnDisk ? (try? String(contentsOfFile: path, encoding: .utf8)) : nil
    }

    private func relativePath(_ path: String) -> String? { Self.relativePath(path, root: projectRoot, resolvesOnDisk: resolvesOnDisk, realRoots: realRoots) }

    /// The project-relative form of `path` (standardised, symlinks resolved on both sides), or nil outside `root`.
    /// Does file system lookups, so call it off the main actor when many paths are involved.
    /// `resolvesOnDisk` false (a project on another host) compares the lexical forms only.
    static func relativePath(_ path: String, root: URL, resolvesOnDisk: Bool, realRoots: [String] = []) -> String? {
        let url = URL.hostPath(path)
        // host-local: this Mac's standardisation, only for a project resolved on this Mac's disk.
        var roots = [resolvesOnDisk ? root.standardizedFileURL.path : root.standardized.path]
        // host-local: this Mac's standardisation and link resolution, only when resolvesOnDisk (a local project)
        var candidates = [resolvesOnDisk ? url.standardizedFileURL.path : url.standardized.path]
        // A host's own real root (lexical, as the host spelled it): `root` itself is the only spelling this side knows otherwise.
        if !resolvesOnDisk { roots += realRoots.map { URL.hostPath($0).standardized.path } }
        if resolvesOnDisk {
            // host-local: link resolution on this Mac's disk, only for a local project.
            roots.append(root.resolvingSymlinksInPath().path)
            // host-local: this Mac's standardisation and link resolution, only when resolvesOnDisk (a local project)
            candidates.append(url.resolvingSymlinksInPath().path)
        }
        for root in roots {
            let prefix = root.hasSuffix("/") ? root : root + "/"
            for c in candidates where c.hasPrefix(prefix) && c.count > prefix.count {
                return String(c.dropFirst(prefix.count))
            }
        }
        return nil
    }

    // MARK: Persistence

    /// `<appSupport>/Alloy/Projects/<first 16 hex of sha256(root path)>/ledger.json`
    public static func storeURL(projectRoot: URL, appSupport: URL) -> URL {
        let digest = SHA256.hash(data: Data(projectRoot.path.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined().prefix(16)
        // host-local: the ledger copy lives in this Mac's app-support folder
        return appSupport.appendingPathComponent("Alloy/Projects/\(hex)/ledger.json")
    }

    /// This Mac's own folder for the project at `projectRoot` on `host`: `<appSupport>/Alloy/Projects/<16 hex>/`. A local
    /// project's hash is of its path alone, byte for byte as `storeURL` names it, so existing folders are found. A remote
    /// project's hash covers the host as well (`remote:<alias>`, a newline, the path), so it never meets the folder of a
    /// local project, or of another host's, at the same path.
    public static func localStoreDirectory(projectRoot: URL, host: HostID, appSupport: URL) -> URL {
        guard case .remote(let alias) = host else {
            return storeURL(projectRoot: projectRoot, appSupport: appSupport).deletingLastPathComponent()
        }
        let digest = SHA256.hash(data: Data("remote:\(alias)\n\(projectRoot.path)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined().prefix(16)
        // host-local: app-local state lives in this Mac's app-support folder, whichever host the project is on
        return appSupport.appendingPathComponent("Alloy/Projects/\(hex)", isDirectory: true)
    }
}
