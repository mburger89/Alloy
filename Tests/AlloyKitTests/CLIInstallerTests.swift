import Foundation
import Testing
@testable import AlloyKit

@Suite(.serialized) struct CLIInstallerTests {
    final class Recorder: @unchecked Sendable {
        var scripts: [String] = []
        var error: Error?
    }

    private func sandbox() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("alloy-cli-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func installer(_ helper: URL, _ dir: URL, _ rec: Recorder) -> CLIInstaller {
        CLIInstaller(helper: helper, linkDirectory: dir) { source in
            rec.scripts.append(source)
            if let error = rec.error { throw error }
        }
    }

    @Test func freshInstallLinksDirectly() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin"); try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let helper = root.appendingPathComponent("Alloy.app/Contents/Helpers/alloy")
        let rec = Recorder()
        let result = await installer(helper, bin, rec).install()
        #expect(result == .installed(bin.appendingPathComponent("alloy").path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: bin.appendingPathComponent("alloy").path) == helper.path)
        #expect(rec.scripts.isEmpty)
    }

    @Test func alreadyInstalledChangesNothing() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("Alloy.app/Contents/Helpers/alloy")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("alloy").path, withDestinationPath: helper.path)
        let rec = Recorder()
        let result = await installer(helper, root, rec).install()
        #expect(result == .alreadyInstalled(root.appendingPathComponent("alloy").path))
        #expect(rec.scripts.isEmpty)
    }

    @Test func replacesAnOldAlloyLink() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let old = "/Applications/Old Alloy.app/Contents/Helpers/alloy"
        let link = root.appendingPathComponent("alloy").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: old)
        let helper = root.appendingPathComponent("Alloy.app/Contents/Helpers/alloy")
        let result = await installer(helper, root, Recorder()).install()
        #expect(result == .installed(link))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == helper.path)
    }

    @Test func refusesAForeignFileAndAForeignLink() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let link = root.appendingPathComponent("alloy").path
        try "#!/bin/sh\necho mine\n".write(toFile: link, atomically: true, encoding: .utf8)
        let helper = root.appendingPathComponent("Alloy.app/Contents/Helpers/alloy")
        let rec = Recorder()
        let result = await installer(helper, root, rec).install()
        #expect(result == .refused("\(link) already exists and isn't Alloy's"))
        #expect(try String(contentsOfFile: link, encoding: .utf8) == "#!/bin/sh\necho mine\n")
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/usr/bin/true")
        let second = await installer(helper, root, rec).install()
        #expect(second == .refused("\(link) already exists and isn't Alloy's"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "/usr/bin/true")
        #expect(rec.scripts.isEmpty)
    }

    @Test(.enabled(if: getuid() != 0)) func unwritableDirectoryGoesToPrivileged() async throws {
        let root = try sandbox()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path); try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("my \"bin\"")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: bin.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path) }
        let helper = URL(fileURLWithPath: "/Applications/Al loy's.app/Contents/Helpers/alloy")
        let rec = Recorder()
        let result = await installer(helper, bin, rec).install()
        #expect(result == .installed(bin.appendingPathComponent("alloy").path))
        #expect(rec.scripts.count == 1)
        #expect(rec.scripts[0].hasSuffix("with administrator privileges"))
        #expect(rec.scripts[0].contains("quoted form of \"/Applications/Al loy's.app/Contents/Helpers/alloy\""))
        #expect(!rec.scripts[0].contains("ln -sfn"))
    }

    private func osascript(_ source: String) throws -> (status: Int32, out: Data, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, data, errText)
    }

    @Test func quotingRoundTripsThroughOsascript() throws {
        for path in ["/a b/c", "/a\"b", "/a\\b", "/it's", "/x \"y\" \\z 'w'"] {
            let source = "do shell script \"printf %s \" & quoted form of \(CLIInstaller.literal(path))"
            let result = try osascript(source)
            #expect(result.status == 0)
            // osascript ends its output with one newline; everything before it must be the path, byte for byte.
            #expect(result.out == Data((path + "\n").utf8), "\(path)")
        }
    }

    /// Runs the real shell command (without admin: the part after `do shell script` minus the privileges) on a temp dir.
    private func runScript(helper: String, dir: URL) throws -> (status: Int32, err: String) {
        let script = CLIInstaller.script(directory: dir.path, helper: helper, link: dir.appendingPathComponent("alloy").path)
            .replacingOccurrences(of: " with administrator privileges", with: "")
        let result = try osascript(script)
        return (result.status, result.err)
    }

    @Test func shellCommandInstallsReplacesAndRefusesAtRunTime() throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("bin dir")
        let link = dir.appendingPathComponent("alloy").path
        let helper = "/Applications/Alloy's.app/Contents/Helpers/alloy"
        #expect(try runScript(helper: helper, dir: dir).status == 0)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == helper)
        let newer = "/Applications/New.app/Contents/Helpers/alloy"
        #expect(try runScript(helper: newer, dir: dir).status == 0)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == newer)
        // A foreign link, a regular file and a directory are never touched.
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/usr/bin/true")
        var run = try runScript(helper: helper, dir: dir)
        #expect(run.status != 0 && run.err.contains(CLIInstaller.refusedMarker))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "/usr/bin/true")
        try FileManager.default.removeItem(atPath: link)
        try "mine".write(toFile: link, atomically: true, encoding: .utf8)
        run = try runScript(helper: helper, dir: dir)
        #expect(run.err.contains(CLIInstaller.refusedMarker))
        #expect(try String(contentsOfFile: link, encoding: .utf8) == "mine")
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createDirectory(atPath: link, withIntermediateDirectories: false)
        try "keep".write(toFile: link + "/f", atomically: true, encoding: .utf8)
        run = try runScript(helper: helper, dir: dir)
        #expect(run.err.contains(CLIInstaller.refusedMarker))
        #expect(FileManager.default.fileExists(atPath: link + "/f"))
    }

    @Test func danglingAlloyLinkIsReplacedAndDanglingForeignLinkRefused() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let link = root.appendingPathComponent("alloy").path
        let helper = root.appendingPathComponent("Alloy.app/Contents/Helpers/alloy")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/gone/Old.app/Contents/Helpers/alloy")
        #expect(await installer(helper, root, Recorder()).install() == .installed(link))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == helper.path)
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/gone/other")
        #expect(await installer(helper, root, Recorder()).install() == .refused("\(link) already exists and isn't Alloy's"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "/gone/other")
    }

    @Test func symlinkToADirectoryIsRefused() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("somedir")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("alloy").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target.path)
        let helper = root.appendingPathComponent("Alloy.app/Contents/Helpers/alloy")
        #expect(await installer(helper, root, Recorder()).install() == .refused("\(link) already exists and isn't Alloy's"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == target.path)
    }

    @Test func privilegedRefusalMapsToRefused() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let rec = Recorder(); rec.error = CLIInstaller.Refused()
        let dir = root.appendingPathComponent("nope")
        let result = await installer(root.appendingPathComponent("h/alloy"), dir, rec).install()
        #expect(result == .refused("\(dir.appendingPathComponent("alloy").path) already exists and isn't Alloy's"))
    }

    @Test func missingDirectoryGoesToPrivileged() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let rec = Recorder()
        let result = await installer(root.appendingPathComponent("h/alloy"), root.appendingPathComponent("nope"), rec).install()
        #expect(result == .installed(root.appendingPathComponent("nope/alloy").path))
        #expect(rec.scripts.count == 1)
        #expect(rec.scripts[0].contains("mkdir -p"))
    }

    @Test func cancelledPromptIsAFailure() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let rec = Recorder(); rec.error = CLIInstaller.Cancelled()
        let result = await installer(root.appendingPathComponent("h/alloy"), root.appendingPathComponent("nope"), rec).install()
        #expect(result == .failed("Cancelled"))
    }

    @Test func bundledHelperNeedsTheExecutable() throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        #expect(CLIInstaller.bundledHelper(bundleURL: root) == nil)
        let helpers = root.appendingPathComponent("Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let file = helpers.appendingPathComponent("alloy")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        #expect(CLIInstaller.bundledHelper(bundleURL: root)?.path == file.path)
    }
}
