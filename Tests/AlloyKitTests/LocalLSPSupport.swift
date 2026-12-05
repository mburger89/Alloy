import AlloyCore
@testable import AlloyKit
@testable import AlloyLSP
import Foundation

/// Tests build a coordinator for a project on this Mac's own disk, unless they pass a file system.
extension LSPCoordinator {
    convenience init(root: URL, builtIn: [ServerConfig] = ServerRegistry.builtIn,
                     overrides: [String: ServerConfigOverride] = [:], pluginServers: [String: ServerConfigOverride] = [:],
                     locator: ServerLocator, launcher: ServerLauncher) {
        self.init(root: root, builtIn: builtIn, overrides: overrides, pluginServers: pluginServers,
                  locator: locator, launcher: launcher, hostFS: LocalFileSystem())
    }
}
