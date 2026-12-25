import Foundation

extension AlloySettings {
    /// Writes what `self` changed since `base` (this process's last read or write) over the file as it is now, and returns the
    /// result. Each window is its own process with its own copy of the settings: a whole-copy save would undo the others'.
    /// Where both changed one value, `self` wins; objects merge key by key. A missing file gets `self`; one that does not
    /// decode is moved aside first, as a load would. One that cannot be read, or cannot be moved aside, fails the save:
    /// writing over it would reset or undo every value this process did not change.
    public func saveMerging(base: AlloySettings, appSupport: URL) throws -> AlloySettings {
        var result = self
        if let theirs = try Self.onDisk(appSupport: appSupport) {
            let merged = Self.merge(base: try Self.json(base), mine: try Self.json(self), theirs: try Self.json(theirs))
            result = try JSONDecoder().decode(AlloySettings.self, from: JSONEncoder().encode(merged ?? .object([:])))
            // The two lists every window adds to: an addition or removal of each side stands.
            if recentProjects != base.recentProjects, theirs.recentProjects != base.recentProjects {
                result.recentProjects = Self.mergeRecents(base: base.recentProjects, mine: recentProjects, theirs: theirs.recentProjects)
            }
            if lingerDeclinedHosts != base.lingerDeclinedHosts {
                let removed = Set(base.lingerDeclinedHosts).subtracting(lingerDeclinedHosts)
                var hosts = theirs.lingerDeclinedHosts.filter { !removed.contains($0) }
                for host in lingerDeclinedHosts where !base.lingerDeclinedHosts.contains(host) && !hosts.contains(host) { hosts.append(host) }
                result.lingerDeclinedHosts = hosts
            }
        }
        try result.save(appSupport: appSupport)
        return result
    }

    /// The file as it is now; nil when there is none (or it was just moved aside).
    private static func onDisk(appSupport: URL) throws -> AlloySettings? {
        let file = url(appSupport: appSupport)
        // host-local: the app's own settings file in this Mac's app-support folder
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let data = try Data(contentsOf: file) // host-local: same settings file, read for the merge
        if let settings = try? JSONDecoder().decode(AlloySettings.self, from: data) { return settings }
        guard loadReportingCorruption(appSupport: appSupport).movedAside != nil else { throw CocoaError(.fileReadCorruptFile) }
        return nil
    }

    private static func json(_ s: AlloySettings) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(s))
    }

    /// Three-way merge; nil is an absent key.
    private static func merge(base: JSONValue?, mine: JSONValue?, theirs: JSONValue?) -> JSONValue? {
        if mine == base { return theirs }
        if theirs == base || theirs == mine { return mine }
        guard case .object(let m)? = mine, case .object(let t)? = theirs else { return mine }
        let b: [String: JSONValue] = if case .object(let object)? = base { object } else { [:] }
        var out: [String: JSONValue] = [:]
        for key in Set(m.keys).union(t.keys) { out[key] = merge(base: b[key], mine: m[key], theirs: t[key]) }
        return .object(out)
    }

    private static func mergeRecents(base: [RecentProject], mine: [RecentProject], theirs: [RecentProject]) -> [RecentProject] {
        func same(_ a: RecentProject, _ b: RecentProject) -> Bool { a.local == b.local && a.remote == b.remote }
        var out = theirs.filter { entry in
            // Dropped by this process (it had it, and no longer does).
            !(base.contains { same($0, entry) } && !mine.contains { same($0, entry) })
        }
        for entry in mine where !base.contains(entry) {
            out.removeAll { same($0, entry) }
            out.append(entry)
        }
        return Array(out.sorted { $0.opened > $1.opened }.prefix(maxRecentProjects))
    }
}
