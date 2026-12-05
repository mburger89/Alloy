import AlloyCore
import Foundation

/// `HostFileSystem` of a `RemoteHost`: each method is one `fs.*` call.
public struct RemoteFileSystem: HostFileSystem {
    let host: RemoteHost
    typealias R = HostRPC

    public var isLocal: Bool { false }

    public func readForEditing(_ url: URL, limit: Int) async -> EditorFileRead {
        (try? await host.withConnection { c in
            let result: R.ReadForEditingResult = try await HostRPC.call(.readForEditing, R.ReadForEditingParams(path: url.path, limit: limit),
                                                                        on: c.link.rpc, timeout: RemoteHost.dataTimeout)
            return try await result.editorFileRead(blobs: c.link.blobs)
        }) ?? .unreadable
    }

    public func read(_ url: URL, limit: Int?) async throws -> Data {
        try await host.withConnection { c in
            let result: R.ReadResult = try await HostRPC.call(.read, R.ReadParams(path: url.path, limit: limit), on: c.link.rpc,
                                                              timeout: RemoteHost.dataTimeout)
            return try await c.link.blobs.claim(result.data)
        }
    }

    public func readBytes(_ url: URL, limit: Int) async throws -> [UInt8]? {
        try await host.withConnection { c in
            let result: R.ReadBytesResult = try await HostRPC.call(.readBytes, R.ReadBytesParams(path: url.path, limit: limit),
                                                                   on: c.link.rpc, timeout: RemoteHost.dataTimeout)
            guard let ref = result.data else { return nil }
            return [UInt8](try await c.link.blobs.claim(ref))
        }
    }

    public func existingFiles(_ relative: [String], under root: URL) async -> [String] {
        do {
            let found = try await host.withConnection { c in
                let params = R.ExistingFilesParams(relative: try await RemoteHost.listing(relative, on: c), root: root.path)
                let result: R.ExistingFilesResult = try await HostRPC.call(.existingFiles, params, on: c.link.rpc,
                                                                           timeout: RemoteHost.listingTimeout)
                return try await result.paths.decode(blobs: c.link.blobs)
            }
            host.noteExistingFiles(failed: false)
            return found
        } catch {
            // A caller that went away is not a failure of the host.
            if !(error is CancellationError) { host.noteExistingFiles(failed: true) }
            return []
        }
    }

    public func walkFiles(under root: URL, skipping: Set<String>, maxPaths: Int) async -> (paths: [String], truncated: Bool) {
        (try? await host.withConnection { c in
            let params = R.WalkFilesParams(root: root.path, skipping: skipping.sorted(), maxPaths: maxPaths)
            let result: R.WalkFilesResult = try await HostRPC.call(.walkFiles, params, on: c.link.rpc, timeout: RemoteHost.listingTimeout)
            return (try await result.paths.decode(blobs: c.link.blobs), result.truncated)
        }) ?? ([], true)
    }

    public func stamp(_ url: URL) async -> FileStamp? {
        let result: R.StampResult? = try? await host.call(.stamp, R.PathParams(path: url.path))
        return result?.stamp
    }

    public func lstamp(_ url: URL) async -> FileStamp? {
        let result: R.StampResult? = try? await host.call(.lstamp, R.PathParams(path: url.path))
        return result?.stamp
    }

    public func replaceAtomically(_ data: Data, at url: URL, unlessMovedFrom expected: FileStamp?) async throws -> ReplaceOutcome {
        #if DEBUG
        if host.takeReplaceFault() { throw HostUnavailable() }
        #endif
        return try await host.withConnection { c in
            let params = R.ReplaceAtomicallyParams(path: url.path, data: try await RemoteHost.blob(data, on: c), unlessMovedFrom: expected)
            let result: R.ReplaceAtomicallyResult = try await HostRPC.call(.replaceAtomically, params, on: c.link.rpc,
                                                                           timeout: RemoteHost.dataTimeout)
            return result.outcome
        }
    }

    public func write(_ data: Data, to url: URL, mode: Int?) async throws {
        try await host.withConnection { c in
            let params = R.WriteParams(path: url.path, data: try await RemoteHost.blob(data, on: c), mode: mode)
            let _: R.Empty = try await HostRPC.call(.write, params, on: c.link.rpc, timeout: RemoteHost.dataTimeout)
        }
    }

    public func append(_ data: Data, to url: URL, mode: Int) async throws {
        try await host.withConnection { c in
            let params = R.AppendParams(path: url.path, data: try await RemoteHost.blob(data, on: c), mode: mode)
            let _: R.Empty = try await HostRPC.call(.append, params, on: c.link.rpc, timeout: RemoteHost.dataTimeout)
        }
    }

    public func list(_ dir: URL) async throws -> [HostDirEntry] {
        try await host.withConnection { c in
            let result: R.ListResult = try await HostRPC.call(.list, R.PathParams(path: dir.path), on: c.link.rpc,
                                                              timeout: RemoteHost.listingTimeout)
            return try await result.entries.decode(blobs: c.link.blobs)
        }
    }

    public func kind(_ url: URL) async -> HostPathKind {
        // Unknown is `.other`, never `.missing`: a caller must not take an unreachable file for a deleted one.
        let result: R.KindResult? = try? await host.call(.kind, R.PathParams(path: url.path))
        return result?.kind ?? .other
    }

    public func isExecutable(_ url: URL) async -> Bool {
        let result: R.IsExecutableResult? = try? await host.call(.isExecutable, R.PathParams(path: url.path))
        return result?.value ?? false
    }

    public func remove(_ url: URL) async throws {
        let _: R.Empty = try await host.call(.remove, R.PathParams(path: url.path), timeout: RemoteHost.treeTimeout)
    }

    public func move(_ from: URL, to: URL) async throws {
        let _: R.Empty = try await host.call(.move, R.MoveParams(from: from.path, to: to.path), timeout: RemoteHost.treeTimeout)
    }

    public func createDirectory(_ url: URL) async throws {
        let _: R.Empty = try await host.call(.createDirectory, R.PathParams(path: url.path), timeout: RemoteHost.treeTimeout)
    }

    public func realpath(_ url: URL) async -> URL {
        guard let result: R.RealpathResult = try? await host.call(.realpath, R.PathParams(path: url.path)) else { return url }
        return URL.hostPath(result.path)
    }
}

/// `HostProcesses` of a `RemoteHost`: each method is one `proc.*` call.
public struct RemoteProcesses: HostProcesses {
    let host: RemoteHost
    typealias R = HostRPC

    public var isLocal: Bool { false }

    /// The server user's home directory, as `host.hello` reported it on the current link (an older daemon sends only its own folder).
    public var home: URL { URL.hostPath(host.currentHello.userHome ?? host.currentHello.home, isDirectory: true) }

    public func loginPATH() async -> String? {
        let result: R.LoginPATHResult? = try? await host.call(.loginPATH, R.Empty(), timeout: RemoteHost.shellTimeout)
        return result?.path
    }

    public func locate(_ name: String, override: String?, extraDirectories: [URL]) async -> URL? {
        let params = R.LocateParams(name: name, override: override, extraDirectories: extraDirectories.map(\.path))
        let result: R.LocateResult? = try? await host.call(.locate, params, timeout: RemoteHost.shellTimeout)
        return result?.path.map { URL.hostPath($0) }
    }

    /// Args travel inline up to 1,000 and stdin as a blob; the schema keeps them apart, so a run with more args has two blobs.
    public func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
                    terminateAfter: Double, killAfter: Double) async -> HostRun {
        do { return try await host.withConnection { c in
            let params = R.RunParams(executable: executable.path, args: try await RemoteHost.listing(args, on: c), cwd: cwd.path,
                                     stdin: try await stdin.asyncMap { try await RemoteHost.blob($0, on: c) }, environment: environment,
                                     terminateAfter: terminateAfter, killAfter: killAfter)
            let result: R.RunResult = try await HostRPC.call(.run, params, on: c.link.rpc, timeout: HostRPC.timeout(for: params))
            return try await result.hostRun(blobs: c.link.blobs)
        } } catch { return Self.failedRun(error) }
    }

    public func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool,
                    terminateAfter: Double, killAfter: Double) async -> HostRun {
        do { return try await host.withConnection { c in
            let params = R.GitParams(args: try await RemoteHost.listing(args, on: c), root: root.path,
                                     stdin: try await stdin.asyncMap { try await RemoteHost.blob($0, on: c) }, readOnly: readOnly,
                                     terminateAfter: terminateAfter, killAfter: killAfter)
            let result: R.GitResult = try await HostRPC.call(.git, params, on: c.link.rpc, timeout: HostRPC.timeout(for: params))
            return try await result.hostRun(blobs: c.link.blobs)
        } } catch { return Self.failedRun(error) }
    }

    /// A run that could not be made: status -1, `unreachable` when the link itself is down, `refusal` when another Mac has the
    /// project.
    static func failedRun(_ error: any Error) -> HostRun {
        var run = HostRun(status: -1)
        run.unreachable = error is HostUnavailable
        if let access = error as? HostAccessError, case .takenOver = access { run.refusal = access }
        return run
    }
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        if let value = self { return try await transform(value) }
        return nil
    }
}
