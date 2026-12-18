import Foundation

/// Which project a launch opens, decided from the command line and the stored last project.
public enum ProjectChoice: Equatable, Sendable {
    case open(root: URL, file: String?)
    /// `alloy-remote://<alias><path>`: a folder on a server. Opened by the remote window, not resolved on this Mac.
    case openRemote(RemoteTarget)
    /// `--scratch=<name>` (New Window): a chat-ready window with no project. `root` is the scratch folder, which does not exist
    /// until the first prompt.
    case scratch(root: URL)
    case askUser

    /// The repos a launch with no argument opens, and the one shown: `openProjects` (or just the last project when the file predates
    /// it) with the last project appended when it is missing from it, in order, without repeats (the first wins) and without folders
    /// that are gone or unsuitable. The shown one is the last project, or the first survivor when the last project is gone. Nil
    /// when nothing survives (the user is asked).
    public static func launchRepoSet(settings: AlloySettings, isDirectory: (String) -> Bool, home: String,
                                     cwd: String = FileManager.default.currentDirectoryPath,
                                     resolveSymlinks: (String) -> String = systemResolver) -> (projects: [String], current: String)? {
        let last = settings.lastProjectPath.flatMap { $0.isEmpty ? nil : $0 }
        let forbidden = Set(["/", home, resolveSymlinks(home)].map { URL(fileURLWithPath: $0).standardizedFileURL.path.lowercased() })
        var seen = Set<String>()
        var survivors: [String] = []
        for path in (settings.openProjects ?? []) + (last.map { [$0] } ?? []) where !path.isEmpty && seen.insert(path).inserted {
            let full = path.hasPrefix("/") ? path : cwd + "/" + path
            let root = URL(fileURLWithPath: resolveSymlinks(URL(fileURLWithPath: full).standardizedFileURL.path)).standardizedFileURL.path
            if forbidden.contains(root.lowercased()) || !isDirectory(root) { continue }
            survivors.append(path)
        }
        guard let first = survivors.first else { return nil }
        return (survivors, last.flatMap { survivors.contains($0) ? $0 : nil } ?? first)
    }

    /// Resolves symlinks of an absolute path (the real file system's by default).
    public static let systemResolver: @Sendable (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }

    public static func resolve(arguments: [String], settings: AlloySettings, isDirectory: (String) -> Bool,
                               home: String, cwd: String = FileManager.default.currentDirectoryPath,
                               resolveSymlinks: (String) -> String = systemResolver,
                               fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                               gitEntryExists: ((String) -> Bool)? = nil,
                               scratchDirectory: URL? = nil) -> ProjectChoice {
        resolveDetailed(arguments: arguments, settings: settings, isDirectory: isDirectory, home: home, cwd: cwd,
                        resolveSymlinks: resolveSymlinks, fileExists: fileExists, gitEntryExists: gitEntryExists,
                        scratchDirectory: scratchDirectory).choice
    }

    /// `arguments` excludes the program name: `[<project-dir> [<file>]]` or a single `<file>`. A lone argument that
    /// is an existing file opens in its nearest ancestor holding a `.git` entry (never home or "/"), else in its
    /// parent folder. `gitEntryExists` tells whether a path (`<dir>/.git`) exists; it defaults to `fileExists`. Relative paths resolve against `cwd`.
    /// Symlinks are resolved before the checks, and "/" and the home directory (compared case-insensitively,
    /// as on a default macOS volume) are never a project root. A rejected argument asks the user, with a
    /// reason, rather than falling back to the last project.
    public static func resolveDetailed(arguments: [String], settings: AlloySettings, isDirectory: (String) -> Bool,
                                       home: String, cwd: String,
                                       resolveSymlinks: (String) -> String,
                                       fileExists: (String) -> Bool,
                                       gitEntryExists: ((String) -> Bool)? = nil,
                                       scratchDirectory: URL? = nil) -> (choice: ProjectChoice, reason: String?) {
        func absolute(_ path: String, base: String) -> String {
            let full = path.hasPrefix("/") ? path : base + "/" + path
            return URL(fileURLWithPath: full).standardizedFileURL.path
        }
        func real(_ path: String) -> String { URL(fileURLWithPath: resolveSymlinks(path)).standardizedFileURL.path }
        let forbidden = Set(["/", home, resolveSymlinks(home)].map { URL(fileURLWithPath: $0).standardizedFileURL.path.lowercased() })
        func rejection(_ root: String) -> String? {
            if forbidden.contains(root.lowercased()) { return "Pick a project folder, not your home folder or the disk root." }
            if !isDirectory(root) { return "\(root) is not a folder." }
            return nil
        }
        func ask(_ reason: String?) -> (ProjectChoice, String?) { (.askUser, reason) }

        // New Window's argument: never the last project, and never a path the caller could steer outside the scratch folder.
        if let first = arguments.first, first.hasPrefix(ScratchFolder.argumentPrefix) {
            guard let name = ScratchFolder.name(fromArgument: first), let scratchDirectory else { return ask(nil) }
            return (.scratch(root: scratchDirectory.appendingPathComponent(name, isDirectory: true)), nil)
        }
        // A remote argument is parsed before anything touches this Mac's disk.
        if let first = arguments.first, first.hasPrefix(RemoteTarget.scheme) {
            if let target = RemoteTarget(argument: first) { return (.openRemote(target), nil) }
            return ask("That server address isn't valid.")
        }
        guard let dir = arguments.first else {
            // A stale or unsuitable last project is not an error worth an alert; the other saved folders open instead, and the
            // user is asked only when none survives.
            guard let set = launchRepoSet(settings: settings, isDirectory: isDirectory, home: home, cwd: cwd,
                                          resolveSymlinks: resolveSymlinks) else { return ask(nil) }
            return (.open(root: URL(fileURLWithPath: real(absolute(set.current, base: cwd))), file: nil), nil)
        }
        let root = real(absolute(dir, base: cwd))
        if arguments.count == 1, !isDirectory(root), fileExists(root) {
            func hasGit(_ path: String) -> Bool { gitEntryExists?(path) ?? fileExists(path) }
            var parent = (root as NSString).deletingLastPathComponent
            let fileParent = parent
            var projectRoot: String?
            while !parent.isEmpty, !forbidden.contains(parent.lowercased()) {
                if hasGit(parent + "/.git") { projectRoot = parent; break }
                let up = (parent as NSString).deletingLastPathComponent
                if up == parent { break }
                parent = up
            }
            let base = projectRoot ?? fileParent
            if forbidden.contains(base.lowercased()) || rejection(base) != nil {
                return ask("Open a file inside a project folder, not directly in your home folder or the disk root.")
            }
            return (.open(root: URL(fileURLWithPath: base), file: String(root.dropFirst(base.count + 1))), nil)
        }
        if let why = rejection(root) { return ask(why) }
        guard arguments.count > 1 else { return (.open(root: URL(fileURLWithPath: root), file: nil), nil) }
        let arg = arguments[1]
        let candidates = (arg.hasPrefix("/") ? [absolute(arg, base: cwd)] : [absolute(arg, base: cwd), absolute(arg, base: root)])
            .map(real).filter { $0.hasPrefix(root + "/") }
        guard let file = candidates.first(where: fileExists) ?? candidates.first else {
            return ask("The file \(arg) is not inside the project folder.")
        }
        return (.open(root: URL(fileURLWithPath: root), file: String(file.dropFirst(root.count + 1))), nil)
    }
}
