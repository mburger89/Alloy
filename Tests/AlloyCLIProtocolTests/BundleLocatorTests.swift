import Foundation
import Testing
@testable import AlloyCLIProtocol

@Suite struct BundleLocatorTests {
    private func makeTemp() throws -> URL {
        // host-local: temp dir fixture for path resolution
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func helperInsideBundleResolvesToBundle() throws {
        let tmp = try makeTemp(); defer { try? FileManager.default.removeItem(at: tmp) }
        let helpers = tmp.appendingPathComponent("X.app/Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let exe = helpers.appendingPathComponent("alloy")
        try Data().write(to: exe)
        let found = BundleLocator.appBundle(executablePath: exe.path, environment: [:])
        #expect(found?.resolvingSymlinksInPath().path == tmp.appendingPathComponent("X.app").resolvingSymlinksInPath().path)
    }

    @Test func symlinkIntoBundleResolves() throws {
        let tmp = try makeTemp(); defer { try? FileManager.default.removeItem(at: tmp) }
        let helpers = tmp.appendingPathComponent("X.app/Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let exe = helpers.appendingPathComponent("alloy")
        try Data().write(to: exe)
        let bin = tmp.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("alloy")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: exe)
        let found = BundleLocator.appBundle(executablePath: link.path, environment: [:])
        #expect(found?.resolvingSymlinksInPath().path == tmp.appendingPathComponent("X.app").resolvingSymlinksInPath().path)
    }

    @Test func envOverrideWins() throws {
        let found = BundleLocator.appBundle(
            executablePath: "/x/Y.app/Contents/Helpers/alloy", environment: ["ALLOY_APP": "/z/Z.app"])
        #expect(found?.path == "/z/Z.app")
    }

    @Test func envWithoutAppSuffixIgnored() {
        let found = BundleLocator.appBundle(
            executablePath: "/usr/local/bin/alloy", environment: ["ALLOY_APP": "/z/notapp"],
            workspaceLookup: { URL(fileURLWithPath: "/ws/W.app") })
        #expect(found?.path == "/ws/W.app")
    }

    @Test func outsideBundleUsesWorkspaceLookup() {
        let ws = URL(fileURLWithPath: "/ws/W.app")
        let found = BundleLocator.appBundle(
            executablePath: "/usr/local/bin/alloy", environment: [:], workspaceLookup: { ws })
        #expect(found == ws)
    }

    @Test func fallsBackToWorkspaceThenNil() {
        #expect(BundleLocator.appBundle(executablePath: "/usr/bin/alloy", environment: [:]) == nil)
    }

    @Test func bundleIDReadsPlistOrDefaults() throws {
        let tmp = try makeTemp(); defer { try? FileManager.default.removeItem(at: tmp) }
        let app = tmp.appendingPathComponent("X.app")
        #expect(BundleLocator.bundleID(of: app) == CLIChannel.defaultBundleID)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "x.y.Z"], format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        #expect(BundleLocator.bundleID(of: app) == "x.y.Z")
    }
}
