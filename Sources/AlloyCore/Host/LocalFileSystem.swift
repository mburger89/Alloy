import Foundation

/// The project machine's file system when that machine is this one: today's file code, called directly. The async
/// methods are nonisolated async, so they hop to the global executor and the file I/O runs off the caller's actor; the
/// `...Sync` statics are the same code for the callers that must stay synchronous (`Workspace`'s off-main save and
/// read). Do not enable the `NonisolatedNonsendingByDefault` upcoming feature without revisiting this: nonisolated
/// async methods would then run on the caller's actor, moving this file I/O onto the main actor.
public struct LocalFileSystem: HostFileSystem {
    public init() {}

    public var isLocal: Bool { true }


    // MARK: HostFileSystem

    public func readForEditing(_ url: URL, limit: Int) async -> EditorFileRead { Self.readForEditingSync(url, limit: limit) }

    public func read(_ url: URL, limit: Int?) async throws -> Data { try readBlocking(url, limit: limit) }

    // MARK: Blocking twins
    //
    // The async methods below do plain blocking I/O. Each has a synchronous twin that does exactly the same, for a caller that
    // runs it on a thread of its own (the host daemon's bounded worker pool); the async method calls its twin.

    public func readBlocking(_ url: URL, limit: Int?) throws -> Data {
        // Opened without waiting (O_NONBLOCK): `open(2)` on a fifo nobody writes would never return. The descriptor is checked
        // before anything is read, and a regular file is read from it, not from the path again. Only the fallbacks below (the
        // open failed, not a regular file, a read failed) open the path again, to give today's answer and error; a fifo swapped
        // in at that very moment would still block there.
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        // The open failed: the path-based read fails the same way, with the error callers always got.
        guard fd >= 0 else { return try readThroughPath(url, limit: limit) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var st = stat()
        let type = fstat(fd, &st) == 0 ? st.st_mode & S_IFMT : 0
        if type == S_IFIFO { throw Self.fifoReadError }
        // A directory or a device keeps today's path-based read (and its errors): only a regular file is read from here.
        guard type == S_IFREG, Self.clearNonBlocking(fd) else { return try readThroughPath(url, limit: limit) }
        var failure: Int32 = 0
        guard let data = Self.read(descriptor: fd, size: Int(st.st_size), limit: limit ?? Int.max, failure: &failure) else {
            // A read failed: let the path-based read report it, as callers always saw it.
            return try readThroughPath(url, limit: limit)
        }
        return data
    }

    /// What reading a fifo gives (`readForEditing` answers `.unreadable`): there is nobody to read from, and waiting for a
    /// writer would hold the caller forever.
    static let fifoReadError = NSError(domain: NSPOSIXErrorDomain, code: Int(ENXIO),
                                       userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(ENXIO))])

    private static func clearNonBlocking(_ fd: Int32) -> Bool {
        let flags = fcntl(fd, F_GETFL)
        return flags >= 0 && fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0
    }

    /// The read before the fifo check, by path: `Data(contentsOf:)` without a limit, `FileHandle` with one. Used only where
    /// the descriptor read above does not answer itself, so every error is the one callers always got.
    private func readThroughPath(_ url: URL, limit: Int?) throws -> Data {
        guard let limit else { return try Data(contentsOf: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        var st = stat()
        let size = fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG ? Int(st.st_size) : -1
        var failure: Int32 = 0
        guard let data = Self.read(descriptor: fd, size: size, limit: limit, failure: &failure) else { try failRead(handle, failure) }
        return data
    }

    /// Up to `limit` bytes of `descriptor` in one buffer sized from the file (`size`, -1 when unknown), not from the limit, filled
    /// straight from the descriptor: `FileHandle.read` would hold the bytes twice while it hands them back, and a `limit` of
    /// 64 MiB would cost that for a small file. nil, with `failure` set to the errno, when a read fails.
    ///
    /// A file of known size (more than 0 bytes) is read as `Data(contentsOf:)` reads it, and as fast: into one uninitialised
    /// buffer of `min(size, limit)` bytes (no zero fill), with as few `read(2)` calls as the kernel allows, and nothing past
    /// that size (bytes appended after the `fstat` are not read; a file that shrank gives fewer bytes). An unknown or zero
    /// size (a non-regular file, a file whose size the file system does not report) reads until the end or the limit,
    /// growing the buffer as it goes.
    private static func read(descriptor fd: Int32, size: Int, limit: Int, failure: inout Int32) -> Data? {
        let want = max(0, limit)
        if size > 0 {
            let capacity = min(want, size)
            guard capacity > 0 else { return Data() }
            guard let base = malloc(capacity) else { failure = ENOMEM; return nil }
            var count = 0
            while count < capacity {
                let n = libcRead(fd, base + count, capacity - count)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    free(base)
                    return nil
                }
                if n == 0 { break }
                count += n
            }
            return Data(bytesNoCopy: base, count: count, deallocator: .free)
        }
        var out = Data(count: min(want, 65_536))
        var count = 0
        while true {
            if count == out.count {
                if count >= want { break }
                // The buffer is full: one byte tells whether the file ends here (the usual case, no reallocation) or grew.
                var probe: UInt8 = 0
                let n = libcRead(fd, &probe, 1)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return nil
                }
                if n == 0 { break }
                out.append(probe)
                count += 1
                out.count = min(want, max(count * 2, 65_536))
                continue
            }
            let n = out.withUnsafeMutableBytes { raw in raw.baseAddress.map { libcRead(fd, $0 + count, raw.count - count) } ?? 0 }
            if n < 0 {
                if errno == EINTR { continue }
                failure = errno
                return nil
            }
            if n == 0 { break }
            count += n
        }
        out.count = count
        return out
    }

    /// A `read(2)` on `handle` failed with `code`: let `FileHandle` report it, so the error is the one callers always got (an
    /// `NSCocoaErrorDomain` one; for a directory `FileHandle` takes the code from a stale errno, so it varies), not a POSIX one.
    /// The POSIX error is the fallback if it does not throw.
    private func failRead(_ handle: FileHandle, _ code: Int32) throws -> Never {
        _ = try handle.read(upToCount: 1)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
    }

    public func readBytes(_ url: URL, limit: Int) async throws -> [UInt8]? { readBytesBlocking(url, limit: limit) }

    public func readBytesBlocking(_ url: URL, limit: Int) -> [UInt8]? {
        // O_NONBLOCK: opening a fifo for reading must not wait for a writer. Everything below uses this descriptor, never
        // the path again, so a file swapped in after the check cannot be opened (a fifo) or read without bound (a device).
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0, Int(st.st_size) <= limit else { return nil }
        let size = Int(st.st_size)
        if size == 0 { return [] }
        // Read the size that was checked, no more, even if the file grows meanwhile; a file that shrinks gives fewer bytes.
        var failed = false
        let bytes = [UInt8](unsafeUninitializedCapacity: size) { buffer, count in
            count = 0
            guard let base = buffer.baseAddress else { return }
            while count < size {
                let n = libcRead(fd, base + count, size - count)
                if n > 0 { count += n } else if n < 0 && errno == EINTR { continue } else { failed = n < 0; break }
            }
        }
        return failed ? nil : bytes
    }

    public func existingFiles(_ relative: [String], under root: URL) async -> [String] { existingFilesBlocking(relative, under: root) }

    public func existingFilesBlocking(_ relative: [String], under root: URL) -> [String] {
        // One lstat per path into one buffer, on plain strings: the index runs this over up to 100,000 paths.
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var info = stat()
        return relative.filter { lstat(base + $0, &info) == 0 }
    }

    public func walkFiles(under root: URL, skipping: Set<String>, maxPaths: Int) async -> (paths: [String], truncated: Bool) {
        Self.walkFilesSync(under: root, skipping: skipping, maxPaths: maxPaths)
    }

    /// FileManager's enumerator cannot be iterated from an async context.
    nonisolated static func walkFilesSync(under root: URL, skipping: Set<String>, maxPaths: Int) -> (paths: [String], truncated: Bool) {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard let walker = FileManager.default.enumerator(
            at: URL(fileURLWithPath: base), includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey], options: []
        ) else { return ([], false) }
        var result: [String] = []
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if values?.isDirectory == true {
                if skipping.contains(url.lastPathComponent) { walker.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            if path.hasPrefix(prefix) { result.append(String(path.dropFirst(prefix.count))) }
            if result.count > maxPaths { break }
        }
        let sorted = result.sorted()
        return (Array(sorted.prefix(maxPaths)), sorted.count > maxPaths)
    }

    public func stamp(_ url: URL) async -> FileStamp? { stampBlocking(url) }
    public func stampBlocking(_ url: URL) -> FileStamp? { FileStamp.read(url.path) }

    public func lstamp(_ url: URL) async -> FileStamp? { lstampBlocking(url) }
    public func lstampBlocking(_ url: URL) -> FileStamp? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return FileStamp(st)
    }

    public func replaceAtomically(_ data: Data, at url: URL, unlessMovedFrom expected: FileStamp?) async throws -> ReplaceOutcome {
        try replaceAtomicallyBlocking(data, at: url, unlessMovedFrom: expected)
    }

    public func replaceAtomicallyBlocking(_ data: Data, at url: URL, unlessMovedFrom expected: FileStamp?) throws -> ReplaceOutcome {
        try replaceChecked(data, at: url, unlessMovedFrom: expected, afterTempWritten: {})
    }

    /// The body of `replaceAtomically`; `afterTempWritten` runs once the temp file is on disk, just before the last
    /// stamp check, so a test can move the file in that window.
    func replaceChecked(_ data: Data, at url: URL, unlessMovedFrom expected: FileStamp?,
                        afterTempWritten: () -> Void) throws -> ReplaceOutcome {
        // A symlink is never replaced by a regular file: write through to its target, whose mode is the one kept.
        let target = url.resolvingSymlinksInPath()
        func moved() -> FileStamp? {
            guard let expected, let current = FileStamp.read(target.path), current != expected else { return nil }
            return current
        }
        if let current = moved() { return .moved(current: current) }
        // Look once more right before the rename: a write that landed while the temp file was written wins.
        var current: FileStamp?
        let aborted: Bool? = try Self.replaceAtomicallySync(data, at: target, abortIf: {
            afterTempWritten()
            current = moved()
            return current == nil ? nil : true
        })
        if aborted != nil, let current { return .moved(current: current) }
        return .wrote(FileStamp.read(target.path) ?? FileStamp(modified: nil, size: data.count))
    }

    public func write(_ data: Data, to url: URL, mode: Int?) async throws { try writeBlocking(data, to: url, mode: mode) }
    public func writeBlocking(_ data: Data, to url: URL, mode: Int?) throws {
        try data.write(to: url)
        if let mode { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
    }

    public func append(_ data: Data, to url: URL, mode: Int) async throws { try appendBlocking(data, to: url, mode: mode) }
    public func appendBlocking(_ data: Data, to url: URL, mode: Int) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: mode])
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    public func list(_ dir: URL) async throws -> [HostDirEntry] { try listBlocking(dir) }
    public func listBlocking(_ dir: URL) throws -> [HostDirEntry] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys)).map { u in
            let v = try? u.resourceValues(forKeys: keys)
            return HostDirEntry(name: u.lastPathComponent, isDirectory: v?.isDirectory ?? false, isSymlink: v?.isSymbolicLink ?? false,
                                isRegularFile: v?.isRegularFile ?? false)
        }
    }

    public func kind(_ url: URL) async -> HostPathKind { kindBlocking(url) }
    public func kindBlocking(_ url: URL) -> HostPathKind {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return .missing }
        switch st.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        default: return .other
        }
    }

    public func isExecutable(_ url: URL) async -> Bool { isExecutableBlocking(url) }
    public func isExecutableBlocking(_ url: URL) -> Bool { FileManager.default.isExecutableFile(atPath: url.path) }
    public func remove(_ url: URL) async throws { try removeBlocking(url) }
    public func removeBlocking(_ url: URL) throws { try FileManager.default.removeItem(at: url) }
    public func move(_ from: URL, to: URL) async throws { try moveBlocking(from, to: to) }
    public func moveBlocking(_ from: URL, to: URL) throws { try FileManager.default.moveItem(at: from, to: to) }
    public func createDirectory(_ url: URL) async throws { try createDirectoryBlocking(url) }
    public func createDirectoryBlocking(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    public func createDirectoryExclusively(_ url: URL) async throws -> Bool {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if mkdir(url.path, 0o755) == 0 { return true }
        if errno == EEXIST { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    public func realpath(_ url: URL) async -> URL { realpathBlocking(url) }
    public func realpathBlocking(_ url: URL) -> URL { URL(fileURLWithPath: FileWatchPaths.realPath(url)) }

    public func readForEditingBlocking(_ url: URL, limit: Int) -> EditorFileRead { Self.readForEditingSync(url, limit: limit) }
    public func walkFilesBlocking(under root: URL, skipping: Set<String>, maxPaths: Int) -> (paths: [String], truncated: Bool) {
        Self.walkFilesSync(under: root, skipping: skipping, maxPaths: maxPaths)
    }

    // MARK: Moved from Workspace, unchanged

    /// Replaces `target` with `data`: a temp file beside it, the original's POSIX mode, then `rename(2)`. `abortIf`
    /// is asked once the temp file is written; a non-nil answer removes the temp file, leaves `target` alone and is
    /// returned. Save and the editor's revert both write through this, so neither drops the mode.
    nonisolated static func replaceAtomicallySync<T>(_ data: Data, at target: URL, abortIf: () -> T?) throws -> T? {
        let mode = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.posixPermissions]
        let temp = target.deletingLastPathComponent().appendingPathComponent(".alloy-save-\(UUID().uuidString)")
        do {
            try data.write(to: temp)
            if let mode { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: temp.path) }
            if let stop = abortIf() { try? FileManager.default.removeItem(at: temp); return stop }
            guard rename(temp.path, target.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                              userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        return nil
    }


    /// Reads a file for editing: stats it, rejects binary, and reads at most `previewLimit` bytes.
    nonisolated static func readForEditingSync(_ url: URL, limit previewLimit: Int) -> EditorFileRead {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return .unreadable }
        // Opened without waiting (O_NONBLOCK): `open(2)` on a fifo nobody writes would never return, and a fifo is not a file
        // to edit. Everything below uses this descriptor, so a fifo swapped in after the check is never opened.
        var fd = openForReading(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        // A regular file that refuses a non-blocking open (a lock or lease conflict, some network or provider file systems)
        // opens blocking, as it always did; only a fifo must never be opened that way. `stat` follows a final symlink (the
        // attributes above describe the link itself), so a link to a regular file counts as one.
        if fd < 0, errno == EAGAIN || errno == EWOULDBLOCK, Self.isRegularFile(following: url.path) {
            fd = openForReading(url.path, O_RDONLY | O_CLOEXEC)
        }
        guard fd >= 0 else { return .unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) != S_IFIFO, clearNonBlocking(fd) else { return .unreadable }
        let size = (attrs[.size] as? Int) ?? -1
        // From the open handle, not the path: a file replaced after the open must not give the old bytes the new stamp.
        let stamp = FileStamp.read(descriptor: handle.fileDescriptor) ?? FileStamp(modified: attrs[.modificationDate] as? Date, size: size)
        // Read straight into the array that becomes the buffer's input. `FileHandle.read` returns an autoreleased
        // `Data`, which a pool-less background thread keeps alive (a second 2 MB copy of a large file), and
        // `[UInt8](data)` would then copy it again.
        guard var data = readBytes(descriptor: handle.fileDescriptor, upTo: previewLimit + 1, sizeHint: size) else { return .unreadable }
        if data.prefix(8192).contains(0) { return .binary }
        let truncated = data.count > previewLimit
        if truncated {
            data.removeSubrange(previewLimit...)
            // Cut back to a scalar boundary so the cut does not read as invalid UTF-8.
            var end = data.count, back = 0
            while end > 0, back < 4, data[end - 1] & 0xC0 == 0x80 { end -= 1; back += 1 }
            if end > 0, back < 4 {
                let lead = data[end - 1]
                let need = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
                if need > back + 1 { end -= 1 }
            }
            data.removeSubrange(end...)
        }
        return .text(data, stamp, truncated: truncated)
    }

    #if DEBUG
    /// Test hook: answers `readForEditingSync`'s opens instead of `open(2)` when it returns non-nil (setting `errno` with -1).
    nonisolated(unsafe) static var testOpenHook: ((String, Int32) -> Int32?)?
    #endif

    /// Whether `path` names a regular file once every symlink is followed.
    nonisolated private static func isRegularFile(following path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    nonisolated private static func openForReading(_ path: String, _ flags: Int32) -> Int32 {
        #if DEBUG
        if let hook = testOpenHook, let fd = hook(path, flags) { return fd }
        #endif
        return open(path, flags)
    }

    /// Up to `limit` bytes from the current position of `descriptor`, in one allocation sized from `sizeHint`
    /// (the file size, when known); nil when a read fails.
    nonisolated private static func readBytes(descriptor: Int32, upTo limit: Int, sizeHint: Int) -> [UInt8]? {
        let first = max(1, min(limit, sizeHint >= 0 ? sizeHint + 1 : 65_536))
        var failed = false
        var out = [UInt8](unsafeUninitializedCapacity: first) { buffer, count in
            count = 0
            guard let base = buffer.baseAddress else { return }
            while count < first {
                let r = libcRead(descriptor, base + count, first - count)
                if r < 0 { if errno == EINTR { continue }; failed = true; return }
                if r == 0 { return }
                count += r
            }
        }
        if failed { return nil }
        // The file grew past its size hint: take the rest in chunks.
        if out.count == first, first < limit {
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while out.count < limit {
                let r = libcRead(descriptor, &chunk, min(chunk.count, limit - out.count))
                if r < 0 { if errno == EINTR { continue }; return nil }
                if r == 0 { break }
                out.append(contentsOf: chunk[0..<r])
            }
        }
        return out
    }
}

/// libc `read(2)` by a name no member of `LocalFileSystem` shadows.
private func libcRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int { read(fd, buffer, count) }
