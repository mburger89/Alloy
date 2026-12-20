import Foundation

public enum BundleLocator {
    /// Finds Alloy.app: `ALLOY_APP` (if it ends in `.app`), then the bundle this helper sits in
    /// (`<X>.app/Contents/Helpers/<exe>`, symlinks resolved), then `workspaceLookup` (LaunchServices by bundle id).
    public static func appBundle(
        executablePath: String,
        environment: [String: String],
        workspaceLookup: () -> URL? = { nil }
    ) -> URL? {
        if let override = environment["ALLOY_APP"], override.hasSuffix(".app") {
            return URL(fileURLWithPath: override)
        }
        let exe = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
        let helpers = exe.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        if helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents", app.pathExtension == "app" {
            return app
        }
        return workspaceLookup()
    }

    /// The bundle id from the bundle's Info.plist, or the default.
    public static func bundleID(of app: URL) -> String {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        if let data = try? Data(contentsOf: plist),
           let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let id = dict["CFBundleIdentifier"] as? String, !id.isEmpty {
            return id
        }
        return CLIChannel.defaultBundleID
    }
}
