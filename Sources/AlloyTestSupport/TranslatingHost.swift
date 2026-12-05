import AlloyCore
import Foundation

/// A `ProjectHost` that stands in for a remote host (its id is `.remote(alias: "tripwire")`, so nothing takes a local
/// fast path). It wraps `LocalHost` but shows the project at a path that never exists on disk. Every URL or path going
/// in is mapped from the virtual root to the real one, and every URL or path coming out (listings, stamps' targets,
/// `realpath`, watcher batches, the project store) back again, by prefix replacement. A call site that forgets to go
/// through the host touches a path that is not there, and fails loudly.
public final class TranslatingHost: ProjectHost, Sendable {
    public let virtualRoot: URL
    public let realRoot: URL
    fileprivate let local = LocalHost()
    /// (virtual, real) prefix pairs: the project root and its sibling store. Real prefixes also match in their
    /// symlink-resolved form (`/private/var/...`), which is how FSEvents and `realpath` report them.
    private let pairs: [(virtual: String, real: String)]
    private let realForms: [(real: String, virtual: String)]

    public init(virtualRoot: URL, realRoot: URL) {
        self.virtualRoot = virtualRoot; self.realRoot = realRoot
        let store = (virtual: virtualRoot.deletingLastPathComponent().appendingPathComponent("store").path,
                     real: realRoot.deletingLastPathComponent().appendingPathComponent("store").path)
        pairs = [(virtualRoot.path, realRoot.path), store]
        var back: [(String, String)] = []
        for p in pairs {
            back.append((p.real, p.virtual))
            // The store folder may not exist yet, so resolve its parent and append the name.
            let url = URL(fileURLWithPath: p.real)
            let resolved = URL(fileURLWithPath: FSEventsSource.realPath(url.deletingLastPathComponent()))
                .appendingPathComponent(url.lastPathComponent).path
            if resolved != p.real { back.append((resolved, p.virtual)) }
        }
        // Longest first: `/var/x` is a substring of `/private/var/x`.
        back.sort { $0.0.count > $1.0.count }
        realForms = back
    }

    /// A fresh virtual root (`/alloy-remote-test/<uuid>/proj`, never on disk) over a real folder in `$TMPDIR`. The real
    /// root sits in its own container so the store beside it (`../store`) is private to this host and cleaned with it.
    public static func make() -> (host: TranslatingHost, virtualRoot: URL, realRoot: URL) {
        let virtualRoot = URL(fileURLWithPath: "/alloy-remote-test/\(UUID().uuidString)/proj")
        let base = TempFiles.directory("alloy-tripwire")
        let realRoot = base.appendingPathComponent("proj")
        try? FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
        return (TranslatingHost(virtualRoot: virtualRoot, realRoot: realRoot), virtualRoot, realRoot)
    }

    // MARK: Translation

    private static func replacing(_ path: String, prefix: String, with other: String) -> String? {
        if path == prefix { return other }
        if path.hasPrefix(prefix + "/") { return other + path.dropFirst(prefix.count) }
        return nil
    }
    fileprivate func toReal(_ path: String) -> String {
        for p in pairs { if let r = Self.replacing(path, prefix: p.virtual, with: p.real) { return r } }
        return path
    }
    fileprivate func toVirtual(_ path: String) -> String {
        for p in realForms { if let r = Self.replacing(path, prefix: p.real, with: p.virtual) { return r } }
        return path
    }
    /// Every occurrence of a virtual prefix inside `text` (an `--opt=/path` argument, an environment value).
    fileprivate func textToReal(_ text: String) -> String {
        var out = text
        for p in pairs { out = out.replacingOccurrences(of: p.virtual, with: p.real) }
        return out
    }
    /// Every occurrence of a real prefix inside process output.
    fileprivate func textToVirtual(_ data: Data) -> Data {
        var out = String(decoding: data, as: UTF8.self)
        guard out.contains("/") else { return data }
        for p in realForms { out = out.replacingOccurrences(of: p.real, with: p.virtual) }
        return Data(out.utf8)
    }
    fileprivate func toReal(_ url: URL) -> URL { URL(fileURLWithPath: toReal(url.path)) }
    fileprivate func toVirtual(_ url: URL) -> URL { URL(fileURLWithPath: toVirtual(url.path)) }

    // MARK: ProjectHost

    public var id: HostID { .remote(alias: "tripwire") }
    public var fs: any HostFileSystem { TranslatingFileSystem(host: self) }
    public var processes: any HostProcesses { TranslatingProcesses(host: self) }

    public func changes(root: URL) -> any FileChangeSource {
        TranslatingChanges(inner: local.changes(root: toReal(root)), host: self)
    }

    public func projectStore(root: URL, appSupport: URL) -> URL {
        toVirtual(local.projectStore(root: toReal(root), appSupport: toReal(appSupport)))
    }

    /// Results carry paths relative to the root, so only the root is translated.
    public func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                       maxResults: Int) -> AsyncStream<SearchBatch> {
        local.search(root: toReal(root), query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated,
                     maxResults: maxResults)
    }
}

private struct TranslatingChanges: FileChangeSource {
    let inner: any FileChangeSource
    let host: TranslatingHost
    func changes() -> AsyncStream<[String]> {
        let source = inner.changes()
        return AsyncStream { continuation in
            let task = Task {
                for await batch in source { continuation.yield(batch.map { host.toVirtual($0) }) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private struct TranslatingFileSystem: HostFileSystem {
    let host: TranslatingHost
    private var inner: any HostFileSystem { host.local.fs }

    /// A translated host stands in for a remote one.
    var isLocal: Bool { false }

    func readForEditing(_ url: URL, limit: Int) async -> EditorFileRead { await inner.readForEditing(host.toReal(url), limit: limit) }
    func read(_ url: URL, limit: Int?) async throws -> Data { try await inner.read(host.toReal(url), limit: limit) }
    func readBytes(_ url: URL, limit: Int) async throws -> [UInt8]? { try await inner.readBytes(host.toReal(url), limit: limit) }
    func existingFiles(_ relative: [String], under root: URL) async -> [String] {
        await inner.existingFiles(relative, under: host.toReal(root))
    }
    func walkFiles(under root: URL, skipping: Set<String>, maxPaths: Int) async -> (paths: [String], truncated: Bool) {
        await inner.walkFiles(under: host.toReal(root), skipping: skipping, maxPaths: maxPaths)
    }
    func stamp(_ url: URL) async -> FileStamp? { await inner.stamp(host.toReal(url)) }
    func lstamp(_ url: URL) async -> FileStamp? { await inner.lstamp(host.toReal(url)) }
    func replaceAtomically(_ data: Data, at url: URL, unlessMovedFrom expected: FileStamp?) async throws -> ReplaceOutcome {
        try await inner.replaceAtomically(data, at: host.toReal(url), unlessMovedFrom: expected)
    }
    func write(_ data: Data, to url: URL, mode: Int?) async throws { try await inner.write(data, to: host.toReal(url), mode: mode) }
    func append(_ data: Data, to url: URL, mode: Int) async throws { try await inner.append(data, to: host.toReal(url), mode: mode) }
    func list(_ dir: URL) async throws -> [HostDirEntry] { try await inner.list(host.toReal(dir)) }
    func kind(_ url: URL) async -> HostPathKind { await inner.kind(host.toReal(url)) }
    func isExecutable(_ url: URL) async -> Bool { await inner.isExecutable(host.toReal(url)) }
    func remove(_ url: URL) async throws { try await inner.remove(host.toReal(url)) }
    func move(_ from: URL, to: URL) async throws { try await inner.move(host.toReal(from), to: host.toReal(to)) }
    func createDirectory(_ url: URL) async throws { try await inner.createDirectory(host.toReal(url)) }
    func realpath(_ url: URL) async -> URL { host.toVirtual(await inner.realpath(host.toReal(url))) }
}

private struct TranslatingProcesses: HostProcesses {
    let host: TranslatingHost
    private var inner: any HostProcesses { host.local.processes }

    var isLocal: Bool { false }

    var home: URL { host.toVirtual(inner.home) }
    func loginPATH() async -> String? { await inner.loginPATH() }
    func locate(_ name: String, override: String?, extraDirectories: [URL]) async -> URL? {
        await inner.locate(name, override: override.map(host.toReal), extraDirectories: extraDirectories.map(host.toReal))
            .map(host.toVirtual)
    }
    func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
             terminateAfter: Double, killAfter: Double) async -> HostRun {
        host.translated(await inner.run(host.toReal(executable), args.map(host.textToReal), cwd: host.toReal(cwd), stdin: stdin,
                                        environment: environment?.mapValues(host.textToReal),
                                        terminateAfter: terminateAfter, killAfter: killAfter))
    }
    func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool,
             terminateAfter: Double, killAfter: Double) async -> HostRun {
        host.translated(await inner.git(args.map(host.textToReal), in: host.toReal(root), stdin: stdin, readOnly: readOnly,
                                        terminateAfter: terminateAfter, killAfter: killAfter))
    }
}

fileprivate extension TranslatingHost {
    func translated(_ r: HostRun) -> HostRun {
        HostRun(status: r.status, stdout: textToVirtual(r.stdout), stderr: textToVirtual(r.stderr), timedOut: r.timedOut)
    }
}
