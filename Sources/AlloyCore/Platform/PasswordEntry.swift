import Foundation

/// The passwd entry of the user the program runs as.
public struct PasswordEntry: Sendable, Equatable {
    public var name: String
    public var home: String
    public var shell: String

    public init(name: String, home: String, shell: String) { self.name = name; self.home = home; self.shell = shell }

    /// `getpwuid(getuid())`; nil when the user has no entry.
    public static func current() -> PasswordEntry? {
        guard let entry = getpwuid(getuid()) else { return nil }
        func text(_ p: UnsafeMutablePointer<CChar>?) -> String { p.map { String(cString: $0) } ?? "" }
        return PasswordEntry(name: text(entry.pointee.pw_name), home: text(entry.pointee.pw_dir), shell: text(entry.pointee.pw_shell))
    }
}
