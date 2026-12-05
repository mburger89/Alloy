import Foundation
import MetalUICodeBuffer

/// The merge behind `Workspace.remoteSearch`.
enum RemoteSearchMerge {
    /// Applies the result caps to the merged results, as `SearchEngine` applies them to its own.
    private struct Caps {
        let maxResults: Int
        let maxFiles: Int
        var totalMatches = 0
        var totalFiles = 0
        var cappedMatches = false
        var cappedFiles = false
        var stopped = false

        /// `file` as it may still be shown (its matches cut to the room left), or nil when nothing of it is.
        mutating func admit(_ file: SearchFileResult) -> SearchFileResult? {
            guard !stopped, !file.matches.isEmpty else { return nil }
            if totalFiles >= maxFiles { cappedFiles = true; stopped = true; return nil }
            var file = file
            let room = maxResults - totalMatches
            if file.matches.count > room {
                file.matches = Array(file.matches.prefix(max(0, room)))
                cappedMatches = true; stopped = true
            }
            guard !file.matches.isEmpty else { return nil }
            totalMatches += file.matches.count
            totalFiles += 1
            if !stopped, totalMatches >= maxResults { cappedMatches = true; stopped = true }
            return file
        }
    }

    static func run(_ query: SearchQuery, paths: [String], indexTruncated: Bool, overlays: [String: CodeSnapshot],
                    limits: SearchLimits, scanGate: (@Sendable (String) async -> Void)?, host: any ProjectHost, root: URL,
                    excludes: [String], maxResults: Int, continuation: AsyncStream<SearchBatch>.Continuation) async {
        // Where each path stands among those the query's filter lets through: a local search's result index.
        let filter = GlobFilter(include: query.include, exclude: query.exclude, extraExclude: excludes)
        var position: [String: Int] = [:]
        for path in paths where filter.allows(path) { position[path] = position.count }
        let open = paths.filter { overlays[$0] != nil }
        let closed = paths.filter { overlays[$0] == nil }

        // The open documents first: they are in memory, so this is quick, and their results wait to be merged.
        var local: [SearchFileResult] = []
        var localFacts = SearchSummaryFacts()
        if !open.isEmpty {
            let engine = SearchEngine(root: root, fs: host.fs, limits: limits)
            await engine.setScanGate(scanGate)
            var finished = false
            for await batch in await engine.run(query, paths: open, indexTruncated: indexTruncated, overlays: overlays,
                                                extraExclude: excludes, maxResults: maxResults) {
                local += batch.files
                if let facts = batch.finished { localFacts = facts; finished = true }
            }
            guard finished, !Task.isCancelled else { return }
        }

        var caps = Caps(maxResults: maxResults, maxFiles: limits.maxFiles)
        var next = 0  // the next local result to merge
        func placed(_ file: SearchFileResult) -> SearchFileResult? {
            guard let index = position[file.path] else { return nil }
            var file = file
            file.index = index
            return caps.admit(file)
        }
        func localBefore(_ index: Int?, into out: inout [SearchFileResult]) {
            while next < local.count, !caps.stopped {
                let candidate = local[next]
                if let index, let at = position[candidate.path], at >= index { return }
                next += 1
                if let file = placed(candidate) { out.append(file) }
            }
        }

        var remoteFacts: SearchSummaryFacts?
        if closed.isEmpty {
            var none = SearchSummaryFacts()
            none.indexTruncated = indexTruncated
            remoteFacts = none
        } else {
            let stream = host.search(root: root, query: query, paths: closed, exclude: excludes, indexTruncated: indexTruncated,
                                     maxResults: maxResults)
            for await batch in stream {
                if Task.isCancelled { return }
                var out: [SearchFileResult] = []
                for file in batch.files where !caps.stopped {
                    localBefore(position[file.path], into: &out)
                    if let file = placed(file) { out.append(file) }
                }
                if let facts = batch.finished { remoteFacts = facts }
                if !out.isEmpty, remoteFacts == nil, !caps.stopped { continuation.yield(SearchBatch(files: out)); out = [] }
                if caps.stopped || remoteFacts != nil {
                    if !out.isEmpty { continuation.yield(SearchBatch(files: out)) }
                    break
                }
            }
        }
        if Task.isCancelled { return }

        var rest: [SearchFileResult] = []
        localBefore(nil, into: &rest)
        // The host's search ended without its last batch (the link went down): what was found shows as stopped.
        guard remoteFacts != nil || caps.stopped else {
            if !rest.isEmpty { continuation.yield(SearchBatch(files: rest)) }
            return
        }
        var facts = SearchSummaryFacts()
        facts.totalMatches = caps.totalMatches
        facts.totalFiles = caps.totalFiles
        facts.cappedMatches = caps.cappedMatches || localFacts.cappedMatches || remoteFacts?.cappedMatches == true
        facts.cappedFiles = caps.cappedFiles || localFacts.cappedFiles || remoteFacts?.cappedFiles == true
        facts.skipped = localFacts.skipped + (remoteFacts?.skipped ?? 0)
        facts.indexTruncated = indexTruncated
        facts.onlyEmptyMatches = facts.totalMatches == 0 && (localFacts.onlyEmptyMatches || remoteFacts?.onlyEmptyMatches == true)
        continuation.yield(SearchBatch(files: rest, finished: facts))
    }
}
