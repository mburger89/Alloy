@testable import AlloyCore
import Foundation

/// Tests build ledgers and scopes for a project on this Mac's own disk, unless they say otherwise.
extension ProjectLedger {
    init(projectRoot: URL) { self.init(projectRoot: projectRoot, resolvesOnDisk: true) }
}

extension KnowledgeScope {
    init(ownRoot: String) { self.init(ownRoot: ownRoot, resolvesOnDisk: true) }
    init(ownRoot: String, known: [KnownProject]) { self.init(ownRoot: ownRoot, known: known, resolvesOnDisk: true) }
}
