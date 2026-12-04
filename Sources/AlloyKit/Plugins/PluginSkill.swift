import Foundation

/// The `alloy-plugin` skill that ships inside the app: `SKILL.md`, `reference/` and `templates/`, a SwiftPM resource
/// of AlloyKit. `docs/skills/alloy-plugin/` is a tracked copy that a test keeps identical.
public enum PluginSkill {
    public static let name = "alloy-plugin"

    /// The `alloy-plugin` folder inside the AlloyKit resource bundle, or nil when the bundle is missing.
    ///
    /// Not `Bundle.module`: its generated accessor does not look in an app's `Contents/Resources`. The lookup follows
    /// `Languages.queryURL`: the executable's own folder first (a bare SwiftPM executable, without touching
    /// `Bundle.main`), then the app's resources and the folders next to the loaded bundles.
    public static var sourceFolder: URL? {
        let bundle = "Alloy_AlloyKit.bundle"
        let sub = ["Contents/Resources/\(name)", name]
        func find(in dirs: [URL]) -> URL? {
            for dir in dirs {
                for s in sub {
                    let url = dir.appending(path: "\(bundle)/\(s)", directoryHint: .isDirectory)
                    if FileManager.default.isReadableFile(atPath: url.appending(path: "SKILL.md").path) { return url }
                }
            }
            return nil
        }
        if let exe = ProcessInfo.processInfo.arguments.first,
           let hit = find(in: [URL(filePath: exe).resolvingSymlinksInPath().deletingLastPathComponent()]) {
            return hit
        }
        var near: [URL] = []
        if let url = Bundle.main.resourceURL { near.append(url) }
        near.append(Bundle.main.bundleURL)
        if let url = Bundle.main.executableURL { near.append(url.deletingLastPathComponent()) }
        near.append(Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent())
        if let hit = find(in: near) { return hit }
        return find(in: (Bundle.allBundles + Bundle.allFrameworks).map { $0.bundleURL.deletingLastPathComponent() })
    }

    private final class BundleToken {}
}
