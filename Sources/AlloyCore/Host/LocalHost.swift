import Foundation

/// This Mac: today's code behind the `ProjectHost` seam, with no extra hop, queue or copy.
public struct LocalHost: ProjectHost {
    public let fs: any HostFileSystem
    public let processes: any HostProcesses
    public var id: HostID { .local }

    public init() { fs = LocalFileSystem(); processes = LocalProcesses() }

    public func changes(root: URL) -> any FileChangeSource { FileChangeSources.make(root: root) }

    public func projectStore(root: URL, appSupport: URL) -> URL {
        ProjectLedger.storeURL(projectRoot: root, appSupport: appSupport).deletingLastPathComponent()
    }

    /// Today's `SearchEngine` over this Mac's disk, with its product limits and no overlays. The workspace's own local search
    /// (with open documents' overlays and its test hooks) runs the engine directly, exactly as before.
    public func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                       maxResults: Int) -> AsyncStream<SearchBatch> {
        let engine = SearchEngine(root: root, fs: fs)
        return AsyncStream { continuation in
            let task = Task {
                let stream = await engine.run(query, paths: paths, indexTruncated: indexTruncated, overlays: [:],
                                              extraExclude: exclude, maxResults: maxResults)
                for await batch in stream { continuation.yield(batch) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
