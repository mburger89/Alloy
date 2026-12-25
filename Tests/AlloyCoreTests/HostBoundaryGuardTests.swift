import Foundation
import Testing

/// Static boundary guard. After the Host seam (Plan 1, Track A), nothing in the app libraries reaches this Mac's disk or
/// spawns a process for a project path except through `ProjectHost`. This scans the sources for the direct APIs.
///
/// A hit is accepted only when
///  - the file is `Sources/AlloyCore/Host/Local*.swift` (the local host itself),
///  - the file is on `appLocalAllowlist` (app-local state), or
///  - the hit line, or the line directly above it, carries a `// host-local: <why>` comment: code that only runs for the
///    local host (guarded by `host.id == .local`, a function documented as the local twin of a host-aware one, or
///    app-local state). A marker inside a string literal does not count.
/// Comment-only lines and trailing comments are ignored (a `//` inside a string literal is not a comment).
@Suite struct HostBoundaryGuardTests {
    static let scannedModules = ["AlloyCore", "AlloyKit", "AlloyACP", "AlloyLSP", "AlloyTerminal"]

    /// Regular expressions for the direct disk and process APIs. `realpath(` is the libc call: a host's
    /// `fs.realpath(` (member call) and the protocol requirement (`func realpath(`) are not it, and `Darwin.realpath(` has
    /// its own entry. `Process()` must not match `beginProcess()`.
    static let patterns: [String] = [
        #"FileManager\.default"#, #"FileHandle\("#, #"Data\(contentsOf"#, #"String\(contentsOf"#, #"\.write\(to:"#,
        #"(?<![A-Za-z])Process\(\)"#, #"(?<![\w.])(?<!func )(?<!case )((Darwin|Glibc|Musl)\.)?rename\([^\n]*,"#, #"(?<![\w.])(?<!func )((Darwin|Glibc|Musl)\.)?(?=open\()open\([^\n]*\bO_[A-Z]"#, #"Darwin\.realpath\("#, #"resolvingSymlinksInPath"#,
        #"(?<![.\w])(?<!func )realpath\("#,
        // Any call of a `realPath(` wrapper (`Self.`, `NotePath.`, `FSEventsSource.` or unqualified), not its declaration.
        #"(?<!func )realPath\("#,
        #"(?<![\w.])l?stat\([^)]"#, #"resourceValues\(forKeys:"#,
        #"FileStamp\.read\("#, #"NotePath\.realPath\("#, #"FSEventsSource\.realPath\("#, #"\.standardizedFileURL"#,
        #"NSHomeDirectory\("#, #"attributesOfItem\("#, #"contentsOfDirectory\("#, #"fileExists\("#,
        // URL construction: `URL(fileURLWithPath:)` stats the path (to pick a directory hint) and `.appendingPathComponent(`
        // does the same for a relative result. A path that may live on a remote host uses `URL.hostPath` /
        // `.appendingHostPath` (HostPathURL.swift); local-only code says so with a `// host-local:` marker.
        #"URL\(fileURLWithPath:"#, #"\.appendingPathComponent\("#,
    ]
    // `FileManager.default.homeDirectoryForCurrentUser` is covered by `FileManager\.default`.

    /// File-level allowlist: path relative to `Sources/` -> one-line reason.
    static let appLocalAllowlist: [String: String] = [
        "AlloyCore/Themes/ThemeStore.swift":
            "Theme files live in this Mac's app-support folder",
        "AlloyCore/Themes/ThemeLibrary.swift":
            "Theme library: app-local theme files",
        "AlloyCore/Themes/ThemeSkillInstaller.swift":
            "Installs the theme skill on this Mac, user-initiated",
        "AlloyCore/Themes/BackgroundImage.swift":
            "Background image chosen by the user on this Mac",
        "AlloyKit/Themes/ThemeController.swift":
            "Theme selection: app-local",
        "AlloyCore/Model/ProjectChoice.swift":
            "ProjectChoice: the launcher's recent projects, app-local",
        "AlloyCore/Model/AlloySettings.swift":
            "AlloySettings: app-local settings file",
        "AlloyCore/Model/UIState.swift":
            "ui-state.json: app-local window state",
        "AlloyCore/Process/SessionLaunchFiles.swift":
            "SessionLaunchFiles: temp files for launching an agent on this Mac",
        "AlloyCore/Knowledge/KnowledgePool.swift":
            "KnowledgePool: app-local SQLite",
        "AlloyKit/FrameTimingRecorder.swift":
            "FrameTimingRecorder: app-local timing log",
    ]

    static var sourcesRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
    }

    struct Hit: CustomStringConvertible {
        let file: String
        let line: Int
        let text: String
        var description: String { "\(file):\(line): \(text.trimmingCharacters(in: .whitespaces))" }
    }

    /// Where a `//` comment starts in `line`, ignoring a `//` inside a string literal.
    static func commentStart(_ line: String) -> String.Index? {
        var inString = false, escaped = false
        var i = line.startIndex
        while i < line.endIndex {
            let c = line[i]
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else if c == "\"" {
                inString = true
            } else if c == "/", line.index(after: i) < line.endIndex, line[line.index(after: i)] == "/" {
                return i
            }
            i = line.index(after: i)
        }
        return nil
    }

    /// The line without a trailing `//` comment.
    static func code(_ line: String) -> String {
        commentStart(line).map { String(line[..<$0]) } ?? line
    }

    static func hasMarkerComment(_ line: String) -> Bool {
        guard let start = commentStart(line) else { return false }
        return line[start...].hasPrefix("// host-local:")
    }

    static func swiftFiles(in module: String) -> [(rel: String, url: URL)] {
        let dir = sourcesRoot.appendingPathComponent(module)
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return [] }
        var out: [(String, URL)] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            out.append((String(url.path.dropFirst(sourcesRoot.path.count + 1)), url))
        }
        return out
    }

    static func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    static func hasMarker(_ lines: [String], at i: Int) -> Bool {
        hasMarkerComment(lines[i]) || (i > 0 && hasMarkerComment(lines[i - 1]))
    }

    static func violations() throws -> [Hit] {
        let regexes = try patterns.map { try NSRegularExpression(pattern: $0) }
        var out: [Hit] = []
        for module in scannedModules {
            for (rel, url) in swiftFiles(in: module) {
                if rel.hasPrefix("AlloyCore/Host/Local") || appLocalAllowlist[rel] != nil { continue }
                let lines = try Self.lines(url)
                for (i, line) in lines.enumerated() {
                    if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                    let code = Self.code(line)
                    let range = NSRange(code.startIndex..., in: code)
                    guard regexes.contains(where: { $0.firstMatch(in: code, range: range) != nil }) else { continue }
                    if hasMarker(lines, at: i) { continue }
                    out.append(Hit(file: rel, line: i + 1, text: line))
                }
            }
        }
        return out
    }

    @Test func noDirectDiskAccessOutsideHost() throws {
        let hits = try Self.violations()
        #expect(hits.isEmpty, Comment(rawValue: "Direct disk or process access outside the host seam:\n"
                                      + hits.map(\.description).joined(separator: "\n")))
    }

    /// The libc `rename` / `open` patterns match the bare and the `Darwin.`/`Glibc.` forms, never a member call, a
    /// declaration or an identifier that merely ends in the name.
    @Test func libcPatternsMatchBareAndQualifiedCallsOnly() throws {
        let regexes = try Self.patterns.map { try NSRegularExpression(pattern: $0) }
        func hits(_ line: String) -> Bool {
            regexes.contains { $0.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil }
        }
        #expect(hits("let fd = open(path, O_RDONLY | O_CLOEXEC)"))
        #expect(hits("let fd = Glibc.open(path, O_RDWR)"))
        #expect(hits("let fd = Darwin.open(path, O_RDWR)"))
        #expect(hits("guard rename(a, b) == 0 else {"))
        #expect(hits("_ = Musl.rename(a, b)"))
        #expect(!hits("try file.open(path, O_RDONLY)"))
        #expect(!hits("func open(_ path: String, flags: Int32 = O_RDONLY)"))
        #expect(!hits("let h = reopen(path, O_RDONLY)"))
        #expect(!hits("FileHandle.open(path, O_RDONLY)"))
        #expect(!hits("await open(path, in: pane)"))
        #expect(!hits("case rename(path: String, x: Int)"))
        #expect(!hits("func rename(a, b)"))
    }

    @Test func allowlistEntriesStillExist() {
        for (rel, reason) in Self.appLocalAllowlist {
            #expect(FileManager.default.fileExists(atPath: Self.sourcesRoot.appendingPathComponent(rel).path), "stale allowlist entry \(rel)")
            #expect(!reason.isEmpty, "\(rel) needs a reason")
        }
    }

    /// Every marker states why (a bare `// host-local:` is not an explanation).
    @Test func markersCarryAReason() throws {
        var bare: [String] = []
        for module in Self.scannedModules {
            for (rel, url) in Self.swiftFiles(in: module) {
                for (i, line) in try Self.lines(url).enumerated() {
                    guard Self.hasMarkerComment(line), let start = Self.commentStart(line) else { continue }
                    if line[start...].dropFirst("// host-local:".count).trimmingCharacters(in: .whitespaces).count < 8 {
                        bare.append("\(rel):\(i + 1)")
                    }
                }
            }
        }
        #expect(bare.isEmpty, Comment(rawValue: "Markers without a reason: \(bare)"))
    }

    /// Code asks `fs.isLocal` (or `host.id == .local`); it never tests the concrete file system type, so a wrapper or a
    /// test double is classified by what it says it is.
    @Test func noLocalFileSystemTypeChecks() throws {
        var found: [String] = []
        for module in Self.scannedModules {
            for (rel, url) in Self.swiftFiles(in: module) {
                let lines = try Self.lines(url)
                for (i, line) in lines.enumerated() where Self.code(line).contains("is LocalFileSystem") || Self.code(line).contains("as? LocalFileSystem") {
                    found.append("\(rel):\(i + 1)")
                }
            }
        }
        #expect(found.isEmpty, Comment(rawValue: "`is`/`as? LocalFileSystem` type checks (use `fs.isLocal`): \(found)"))
    }
}
