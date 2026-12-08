import Foundation

/// The model and permission mode the Claude CLI will start with, as far as its settings files say. Read only: Alloy
/// never writes these files, and never spawns a process to ask. The composer shows these before the first turn, until the
/// CLI's own init event (or the user's pick) takes over.
public struct ClaudeSettingsDefaults: Equatable, Sendable {
    /// The `model` setting (an alias like "opus" or a full id), nil when no file sets one.
    public var model: String?
    /// The `permissions.defaultMode` setting as a ``PermissionMode`` raw value, nil when none is set or this build does not know it.
    public var permissionMode: String?

    public static let none = ClaudeSettingsDefaults()

    public init(model: String? = nil, permissionMode: String? = nil) { self.model = model; self.permissionMode = permissionMode }

    /// Reads the user's `~/.claude/settings.json`, then the project's `.claude/settings.json` and `.claude/settings.local.json`;
    /// a later file wins, as in the CLI. `read` returns a file's bytes or nil (tests pass fakes).
    public static func resolve(home: URL, projectRoot: URL, read: (URL) -> Data?) -> ClaudeSettingsDefaults {
        let files = TranscriptFile.settingsFiles(home: home, projectRoot: projectRoot)
        var result = ClaudeSettingsDefaults()
        for file in files {
            guard let data = read(file), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            if let model = object["model"] as? String, !model.isEmpty { result.model = model }
            if let permissions = object["permissions"] as? [String: Any], let mode = permissions["defaultMode"] as? String {
                result.permissionMode = PermissionMode(rawValue: mode) != nil ? mode : nil
            }
        }
        return result
    }

    /// The settings files on this Mac's disk. Only `main.swift`'s local-project paths call it; a remote project gets no defaults.
    public static func loadFromDisk(home: URL, projectRoot: URL) -> ClaudeSettingsDefaults {
        // host-local: read once at open for a project on this Mac; a remote workspace never calls it
        resolve(home: home, projectRoot: projectRoot) { try? Data(contentsOf: $0) }
    }
}
