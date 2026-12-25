import Foundation

public struct FileStamp: Equatable, Sendable, Codable {
    public var modified: Date?
    public var size: Int
    public init(modified: Date?, size: Int) { self.modified = modified; self.size = size }

    /// Also part of equality: a file replaced or rewritten by `cp -p`, `touch -r` or `rsync -a` can keep its size
    /// and modification date, but not its inode (a replacement) or change time (an in-place write).
    public var inode: UInt64 = 0
    public var changed: Date?

    public init(modified: Date?, size: Int, inode: UInt64 = 0, changed: Date? = nil) {
        self.modified = modified; self.size = size; self.inode = inode; self.changed = changed
    }

    /// The stamp of the file at `path` (following symlinks), or nil when it cannot be examined.
    public static func read(_ path: String) -> FileStamp? {
        var st = stat()
        // host-local: FileStamp.read is the local stat primitive; LocalFileSystem and the local twins call it, a remote host stamps through host.fs
        guard stat(path, &st) == 0 else { return nil }
        return FileStamp(st)
    }

    /// The stamp of the file an open descriptor refers to, even if the path has since been replaced.
    public static func read(descriptor: Int32) -> FileStamp? {
        var st = stat()
        guard fstat(descriptor, &st) == 0 else { return nil }
        return FileStamp(st)
    }

    init(_ st: stat) {
        func date(_ t: timespec) -> Date { Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_nsec) / 1e9) }
        #if os(Linux)
        let modified = st.st_mtim, changed = st.st_ctim
        #else
        let modified = st.st_mtimespec, changed = st.st_ctimespec
        #endif
        self.init(modified: date(modified), size: Int(st.st_size), inode: UInt64(st.st_ino), changed: date(changed))
    }
}

public enum EditorFileRead: Sendable, Codable {
    case unreadable, binary
    case text([UInt8], FileStamp, truncated: Bool)
}
