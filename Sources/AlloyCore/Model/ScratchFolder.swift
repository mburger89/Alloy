import Foundation

/// The scratch folders of New Window: `<data dir>/Alloy/Scratch/Untitled-<yyyy-MM-dd>-<n>/`. A scratch window picks its
/// name when it opens but creates the folder only at the first prompt, so the choice reads the disk through a closure the
/// entry point supplies, and nothing here touches it.
public enum ScratchFolder {
    /// The launch argument prefix: `--scratch=<name>` opens a chat-ready window with no project.
    public static let argumentPrefix = "--scratch="
    private static let prefix = "Untitled-"

    /// `Untitled-<yyyy-MM-dd>-<n>`.
    public static func name(date: Date, number: Int, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return prefix + String(format: "%04d-%02d-%02d-%d", c.year ?? 0, c.month ?? 0, c.day ?? 0, number)
    }

    /// Where the scratch folders live, inside Alloy's own data (`ALLOY_DATA_DIR` moves it with the rest).
    public static func directory(appSupport: URL) -> URL {
        // host-local: Alloy's own data folder on this Mac
        appSupport.appendingPathComponent("Alloy/Scratch", isDirectory: true)
    }

    /// The lowest-numbered name that is neither on disk (`exists`) nor already handed out (`reserved`); it is added to `reserved`,
    /// so two New Windows in a row, before either has created its folder, get two names.
    public static func next(in directory: URL, date: Date, calendar: Calendar = .current, reserved: inout Set<String>,
                            exists: (URL) -> Bool) -> String {
        var n = 1
        while true {
            let candidate = name(date: date, number: n, calendar: calendar)
            // host-local: a folder under Alloy's own data on this Mac
            if !reserved.contains(candidate), !exists(directory.appendingPathComponent(candidate, isDirectory: true)) {
                reserved.insert(candidate)
                return candidate
            }
            n += 1
        }
    }

    /// The name after `name`: the same date, the next counter. Nil when `name` is not a scratch name.
    public static func successor(of name: String) -> String? {
        guard parts(of: name) != nil, let dash = name.lastIndex(of: "-"), let n = Int(name[name.index(after: dash)...]) else { return nil }
        return String(name[...dash]) + String(n + 1)
    }

    /// The sessions list a project with this folder keeps in Alloy's data folder.
    public static func sessionsFile(of folder: URL, appSupport: URL) -> URL {
        // host-local: Alloy's own data folder on this Mac
        LocalHost().projectStore(root: folder, appSupport: appSupport).appendingPathComponent("sessions.json")
    }

    /// Whether a scratch name is used: its folder is on disk, or its project store still holds sessions (a deleted folder's name must
    /// not bring the old conversations back into a blank window).
    public static func isTaken(_ folder: URL, appSupport: URL, exists: (URL) -> Bool) -> Bool {
        exists(folder) || exists(sessionsFile(of: folder, appSupport: appSupport))
    }

    /// The lock file that claims `name` in `directory`.
    private static func lockFile(named name: String, in directory: URL) -> URL {
        // host-local: Alloy's own data folder on this Mac
        directory.appendingPathComponent(".locks/\(name).lock")
    }

    /// Whether another process holds the claim on `folder`'s name (a shared lock cannot be taken). Only a hint for choosing a name.
    public static func isLocked(_ folder: URL) -> Bool {
        let lock = lockFile(named: folder.lastPathComponent, in: folder.deletingLastPathComponent())
        // host-local: Alloy's own lock file on this Mac
        let fd = Darwin.open(lock.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return true
    }

    /// A scratch name this process holds for its whole life: an exclusive `flock` on `<Scratch>/.locks/<name>.lock`. The system lets
    /// go of it when the process quits or crashes.
    public final class Claim {
        public let name: String
        public let lockFile: URL
        private var descriptor: Int32
        init(name: String, lockFile: URL, descriptor: Int32) { self.name = name; self.lockFile = lockFile; self.descriptor = descriptor }

        /// At a clean exit: the lock goes, and its file too when no folder was made, so an unused window leaves nothing behind.
        public func finish(folderCreated: Bool) {
            guard descriptor >= 0 else { return }
            if !folderCreated {
                unlink(lockFile.path)
                // Drop the now-empty `.locks` and `Scratch`; rmdir fails harmlessly while another window's files are there.
                let locks = lockFile.deletingLastPathComponent()
                if rmdir(locks.path) == 0 { rmdir(locks.deletingLastPathComponent().path) }
            }
            flock(descriptor, LOCK_UN)
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    /// Claims the first free name from `start` on: not taken (`isTaken`) and not locked by another process. Call it before anything
    /// is built; the name then cannot be had by another window, so the folder made at the first prompt is never shared.
    public static func claim(startingAt start: String, directory: URL, appSupport: URL, exists: (URL) -> Bool) -> Claim? {
        var name = start
        // host-local: Alloy's own data folder on this Mac
        try? FileManager.default.createDirectory(at: directory.appendingPathComponent(".locks", isDirectory: true), withIntermediateDirectories: true)
        for _ in 0..<1000 {
            // host-local: a folder under Alloy's own data on this Mac
            let folder = directory.appendingPathComponent(name, isDirectory: true)
            let lock = lockFile(named: name, in: directory)
            if !isTaken(folder, appSupport: appSupport, exists: exists) {
                // host-local: Alloy's own lock file on this Mac
                let fd = Darwin.open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
                if fd >= 0 {
                    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                        // Taken again between the check and the lock (a window that finished meanwhile): look once more.
                        if !isTaken(folder, appSupport: appSupport, exists: exists) { return Claim(name: name, lockFile: lock, descriptor: fd) }
                        flock(fd, LOCK_UN)
                    }
                    Darwin.close(fd)
                }
            }
            guard let next = successor(of: name) else { return nil }
            name = next
        }
        return nil
    }

    public static func argument(name: String) -> String { argumentPrefix + name }

    /// The folder name in a `--scratch=<name>` argument; nil for anything that is not exactly a scratch name.
    public static func name(fromArgument argument: String) -> String? {
        guard argument.hasPrefix(argumentPrefix) else { return nil }
        let name = String(argument.dropFirst(argumentPrefix.count))
        return parts(of: name) == nil ? nil : name
    }

    /// "Untitled (2026-12-05)" for a scratch folder's name, nil for any other folder.
    public static func displayTitle(forFolderName name: String) -> String? {
        parts(of: name).map { "Untitled (\($0))" }
    }

    /// The date of a scratch folder name, nil when it is not one.
    private static func parts(of name: String) -> String? {
        guard name.hasPrefix(prefix) else { return nil }
        let pieces = name.dropFirst(prefix.count).split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count == 4, pieces[0].count == 4, pieces[1].count == 2, pieces[2].count == 2,
              pieces.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
        return pieces[0...2].joined(separator: "-")
    }
}

/// The line above the shortcut hints in an empty chat: a fixed list, never generated, picked by the session's id.
public enum EmptyChatIntro {
    public static let lines = [
        "Let's build something amazing.",
        "Ready for your next big idea.",
        "What are we making today?",
        "Fresh session, blank slate.",
        "Describe it, and let's build it.",
        "Where should we start?",
        "Small fix or big feature, let's go.",
        "Let's ship something today.",
        "Bring the idea. We'll build it together.",
        "What's on your mind?",
        "Let's turn that idea into code.",
        "Got a bug to squash? Let's hunt it down.",
    ]

    /// FNV-1a over the id's 16 bytes, mod the list. Not `hashValue`: that is seeded per process, and the line must not change
    /// when the app restarts.
    public static func index(for id: UUID) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        withUnsafeBytes(of: id.uuid) { for byte in $0 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 } }
        return Int(hash % UInt64(lines.count))
    }

    public static func line(for id: UUID) -> String { lines[index(for: id)] }
}

extension KeyChord {
    /// The chord as a Mac menu shows it: ⌃⌥⇧⌘ and the key, `primary` as ⌘.
    public var glyphs: String {
        let m = resolved(primaryIsCmd: true).modifiers
        var out = ""
        if m.contains(.ctrl) { out += "⌃" }
        if m.contains(.alt) { out += "⌥" }
        if m.contains(.shift) { out += "⇧" }
        if m.contains(.cmd) { out += "⌘" }
        switch key {
        case .character(let c): out += String(c).uppercased()
        case .named(let n): out += n.rawValue
        }
        return out
    }
}
