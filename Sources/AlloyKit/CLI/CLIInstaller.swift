import Foundation

/// What the Install 'alloy' Command… item did.
public enum CLIInstallResult: Equatable, Sendable {
    case installed(String)
    case alreadyInstalled(String)
    case refused(String)
    case failed(String)
}

/// Installs the `alloy` command: a symlink in `linkDirectory` (default /usr/local/bin) to the helper in the app bundle.
/// Only an existing symlink to some Alloy helper is ever replaced; any other file is refused. When the directory is not
/// writable, `privileged` gets an AppleScript source that asks for the admin password. The default runs `osascript`, and
/// only because the user clicked the menu item.
public struct CLIInstaller: Sendable {
    /// Thrown by a privileged runner when the user dismissed the password prompt.
    public struct Cancelled: Error {
        public init() {}
    }

    public static let defaultLinkDirectory = URL(fileURLWithPath: "/usr/local/bin", isDirectory: true) // host-local: this Mac's shell path, app-local install

    let helper: URL
    let linkDirectory: URL
    let privileged: @Sendable (String) async throws -> Void

    public init(helper: URL, linkDirectory: URL = CLIInstaller.defaultLinkDirectory,
                privileged: @escaping @Sendable (String) async throws -> Void = CLIInstaller.runOsascript) {
        self.helper = helper
        self.linkDirectory = linkDirectory
        self.privileged = privileged
    }

    /// The helper inside the running app bundle, or nil when there is none (a dev run).
    public static func bundledHelper(bundleURL: URL = Bundle.main.bundleURL) -> URL? {
        let url = bundleURL.appendingPathComponent("Contents/Helpers/alloy") // host-local: this app's own bundle
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil // host-local: this app's own bundle
    }

    /// Thrown by a privileged runner when the shell command found something at the link that is not an Alloy link.
    public struct Refused: Error {
        public init() {}
    }

    /// The shell prints this on stderr and exits 3 when the link is not Alloy's at run time.
    static let refusedMarker = "ALLOY_REFUSED"

    private enum Existing { case nothing, alloyLink(target: String), foreign }

    private func look(_ linkPath: String) -> Existing {
        let fm = FileManager.default // host-local: app-local install on this Mac, user-initiated
        if let target = try? fm.destinationOfSymbolicLink(atPath: linkPath) { // host-local: app-local install, lstat semantics
            return target.hasSuffix(".app/Contents/Helpers/alloy") || target == helper.path ? .alloyLink(target: target) : .foreign
        }
        return (try? fm.attributesOfItem(atPath: linkPath)) != nil ? .foreign : .nothing // host-local: app-local install, lstat
    }

    public func install() async -> CLIInstallResult {
        let fm = FileManager.default // host-local: app-local install on this Mac, user-initiated
        let link = linkDirectory.appendingPathComponent("alloy") // host-local: app-local install path
        let linkPath = link.path
        let helperPath = helper.path
        var replacing = false
        switch look(linkPath) {
        case .foreign: return .refused(Self.refusal(linkPath))
        case .alloyLink(let target):
            if Self.sameTarget(target, helperPath, relativeTo: linkDirectory) { return .alreadyInstalled(linkPath) }
            replacing = true
        case .nothing: break
        }
        var isDirectory: ObjCBool = false
        let dirExists = fm.fileExists(atPath: linkDirectory.path, isDirectory: &isDirectory) && isDirectory.boolValue // host-local: app-local install
        if dirExists, fm.isWritableFile(atPath: linkDirectory.path) { // host-local: app-local install
            do {
                if replacing {
                    // A temporary link renamed over the old one: atomic, never follows or recurses. Rechecked just before.
                    let temp = linkDirectory.appendingPathComponent(".alloy-link-\(UUID().uuidString)").path // host-local: app-local install
                    try fm.createSymbolicLink(atPath: temp, withDestinationPath: helperPath) // host-local: app-local install
                    guard case .alloyLink = look(linkPath) else {
                        try? fm.removeItem(atPath: temp) // host-local: removes our own temporary link
                        return .refused(Self.refusal(linkPath))
                    }
                    if Darwin.rename(temp, linkPath) != 0 { // host-local: app-local install, atomic replace of an Alloy link
                        let message = String(cString: strerror(errno))
                        try? fm.removeItem(atPath: temp) // host-local: removes our own temporary link
                        return .failed(message)
                    }
                } else {
                    try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: helperPath) // host-local: fails if anything is there
                }
                return .installed(linkPath)
            } catch {
                if case .foreign = look(linkPath) { return .refused(Self.refusal(linkPath)) }
                return .failed(error.localizedDescription)
            }
        }
        do {
            try await privileged(Self.script(directory: linkDirectory.path, helper: helperPath, link: linkPath))
            return .installed(linkPath)
        } catch is Cancelled {
            return .failed("Cancelled")
        } catch is Refused {
            return .refused(Self.refusal(linkPath))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func refusal(_ path: String) -> String { "\(path) already exists and isn't Alloy's" }

    private static func sameTarget(_ target: String, _ helper: String, relativeTo directory: URL) -> Bool {
        if target == helper { return true }
        guard !target.hasPrefix("/") else { return false }
        return directory.appendingPathComponent(target).standardized.path == helper // host-local: app-local install
    }

    /// An AppleScript string literal: backslash and double quote escaped.
    static func literal(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// The admin command. Every path goes through AppleScript's `quoted form of`, never into the shell text directly. The shell
    /// decides at run time, after the password prompt: nothing there gets `ln -s` (no -f, so it fails if something appeared);
    /// an Alloy link is replaced through a temporary link and `mv -fh` (a rename, never into a directory); anything else exits 3.
    static func script(directory: String, helper: String, link: String) -> String {
        func shell(_ text: String) -> String { literal(text) }
        func quoted(_ path: String) -> String { "quoted form of \(literal(path))" }
        let refuse = "{ echo \(refusedMarker) >&2; exit 3; }"
        let body = [
            shell("D="), quoted(directory), shell("; H="), quoted(helper), shell("; L="), quoted(link),
            shell("; mkdir -p \"$D\" || exit 1; "
                + "if [ -L \"$L\" ]; then case \"$(readlink \"$L\")\" in *.app/Contents/Helpers/alloy) "
                + "T=\"$D/.alloy-link.$$\"; ln -s \"$H\" \"$T\" && mv -fh \"$T\" \"$L\" || { rm -f \"$T\"; exit 1; };; "
                + "*) \(refuse);; esac; "
                + "elif [ -e \"$L\" ]; then \(refuse); "
                + "else ln -s \"$H\" \"$L\" 2>/dev/null || { if [ -e \"$L\" ] || [ -L \"$L\" ]; then \(refuse); fi; exit 1; }; fi"),
        ]
        return "do shell script " + body.joined(separator: " & ") + " with administrator privileges"
    }

    /// Runs `/usr/bin/osascript -e <source>`. A dismissed password prompt is `Cancelled`.
    @Sendable public static func runOsascript(_ source: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process() // host-local: runs only when the user clicks Install, on this Mac
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript") // host-local: this Mac's osascript
            process.arguments = ["-e", source]
            let errors = Pipe()
            process.standardError = errors
            process.standardOutput = FileHandle.nullDevice
            process.terminationHandler = { finished in
                let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                if finished.terminationStatus == 0 {
                    continuation.resume()
                } else if text.contains(CLIInstaller.refusedMarker) {
                    continuation.resume(throwing: Refused())
                } else if text.contains("User canceled") || text.contains("-128") {
                    continuation.resume(throwing: Cancelled())
                } else {
                    let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(throwing: NSError(domain: "AlloyCLIInstall", code: Int(finished.terminationStatus),
                                                          userInfo: [NSLocalizedDescriptionKey: line.isEmpty ? "osascript failed" : line]))
                }
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }
}

/// One install at a time: a second click while the password prompt is open does nothing.
@MainActor public final class CLIInstallGate {
    private var running = false
    public init() {}
    /// Runs `work` unless one is already running.
    public func run(_ work: @MainActor () async -> Void) async {
        guard !running else { return }
        running = true
        defer { running = false }
        await work()
    }
}
