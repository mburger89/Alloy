import AlloyCore
@testable import AlloyLSP
import Foundation

/// Tests drive a language server for a project on this Mac's own disk, unless they pass a file system.
extension LSPManager {
    init(root: URL, registry: ServerRegistry, locator: ServerLocator, launcher: ServerLauncher,
         probe: ConfigProbe = .live, linterIdleDelay: Duration = .seconds(10)) {
        self.init(root: root, registry: registry, locator: locator, launcher: launcher, probe: probe,
                  fs: LocalFileSystem(), linterIdleDelay: linterIdleDelay)
    }
}
