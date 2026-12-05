import AlloyCore
@testable import AlloyRemote
import AlloyTestSupport
import Foundation
import Testing

@Suite(.serialized) struct HostInstallerTests {
    @Test func installerUploadsVerifiesAndReuses() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let first = try await fixture.ensureInstalled()
        #expect(first == "~/.alloy/host/\(fixture.remoteVersion)/alloy-host")
        let installed = fixture.installedBinary
        #expect(FileManager.default.isExecutableFile(atPath: installed.path))
        let mode = try FileManager.default.attributesOfItem(atPath: installed.path)[.posixPermissions] as? Int
        #expect(mode == 0o755)
        #expect(try Data(contentsOf: installed) == Data(contentsOf: fixture.binary))
        #expect(try tempFiles(in: installed.deletingLastPathComponent()).isEmpty)
        #expect(fixture.sshCommands.filter { $0.contains("cat >") }.count == 1)

        // The second call finds the right version there and uploads nothing.
        let second = try await fixture.ensureInstalled()
        #expect(second == first)
        #expect(fixture.sshCommands.filter { $0.contains("cat >") }.count == 1)
    }

    @Test func concurrentInstallsShareOneUpload() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<3 { group.addTask { try await fixture.ensureInstalled() } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(Set(results).count == 1)
        #expect(fixture.sshCommands.filter { $0.contains("cat >") }.count == 1, "\(fixture.sshCommands)")
        #expect(try Data(contentsOf: fixture.installedBinary) == Data(contentsOf: fixture.binary))
        #expect(try tempFiles(in: fixture.installedBinary.deletingLastPathComponent()).isEmpty)
    }

    @Test func cancelledCallerReturnsAtOnceAndLastLeaverCancelsTheInstall() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_SLEEP", "30")  // the probe never answers
        let caller = Task { try await fixture.ensureInstalled(commandTimeout: .seconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        let started = ContinuousClock.now
        caller.cancel()
        do { _ = try await caller.value; Issue.record("a cancelled caller must throw") } catch { #expect(error is CancellationError) }
        #expect(ContinuousClock.now - started < .seconds(2))
        // The install was abandoned with its last joiner: a fresh call starts again (and, with the host healthy, succeeds).
        fixture.set("FAKE_SSH_SLEEP", nil)
        #expect(try await fixture.ensureInstalled() == "~/.alloy/host/\(fixture.remoteVersion)/alloy-host")
    }

    @Test func oneCancelledJoinerDoesNotStopTheSharedInstall() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let first = Task { try await fixture.ensureInstalled() }
        let second = Task { try await fixture.ensureInstalled() }
        first.cancel()
        let path = try await second.value
        #expect(path == "~/.alloy/host/\(fixture.remoteVersion)/alloy-host")
        #expect(FileManager.default.isExecutableFile(atPath: fixture.installedBinary.path))
        _ = try? await first.value
    }

    @Test func slowButHealthyUploadIsNotKilledAfterTheLastChunk() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        // The host takes 1.2 s to finish after the bytes are written: past the 0.4 s stall limit, within the data-sized total.
        fixture.set("FAKE_SSH_LINGER", "1.2")
        let path = try await fixture.ensureInstalled(commandTimeout: .milliseconds(400))
        #expect(path == "~/.alloy/host/\(fixture.remoteVersion)/alloy-host")
        #expect(FileManager.default.isExecutableFile(atPath: fixture.installedBinary.path))
    }

    @Test func damagedUploadFailsVerificationAndLeavesNothing() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_CORRUPT", "1")
        do {
            _ = try await fixture.ensureInstalled()
            Issue.record("a damaged upload must fail")
        } catch let error as SSHError {
            #expect(error == .bridgeRefused("the uploaded alloy-host did not verify"))
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.installedBinary.path))
        #expect(try tempFiles(in: fixture.installedBinary.deletingLastPathComponent()).isEmpty, "the failed upload removes its own temp file")
    }

    @Test func unsupportedPlatformIsReported() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_UNAME", "Linux x86_64")
        do {
            _ = try await fixture.ensureInstalled()
            Issue.record("Linux must be unsupported")
        } catch let error as SSHError {
            #expect(error == .unsupported("Linux x86_64"))
        }
        #expect(!fixture.sshCommands.contains { $0.contains("cat >") }, "nothing is uploaded to an unsupported host")
    }

    @Test func installerReportsSSHFailures() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_FAIL", "auth")
        do { _ = try await fixture.ensureInstalled(); Issue.record("expected authFailed") } catch let error as SSHError {
            guard case .authFailed = error else { Issue.record("got \(error)"); return }
        }
    }

    @Test func probeThatNeverAnswersTimesOut() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_SLEEP", "30")
        let started = ContinuousClock.now
        do { _ = try await fixture.ensureInstalled(commandTimeout: .milliseconds(400)); Issue.record("expected timedOut") } catch let error as SSHError {
            guard case .timedOut = error else { Issue.record("got \(error)"); return }
        }
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test func uploadThatStallsTimesOutAndLeavesNothing() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        // The host takes the upload command and then never reads the bytes (a full pipe stalls the write).
        fixture.set("FAKE_SSH_SLEEP", "30")
        fixture.set("FAKE_SSH_SLEEP_MATCH", "cat >")
        do { _ = try await fixture.ensureInstalled(commandTimeout: .milliseconds(500)); Issue.record("expected timedOut") } catch let error as SSHError {
            guard case .timedOut = error else { Issue.record("got \(error)"); return }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.installedBinary.path))
        #expect(fixture.sshCommands.contains { $0.hasPrefix("rm -f ~/.alloy/host/") }, "the failed upload cleans up its own temp file")
    }

    @Test func versionsAndRemotePathsAreStrict() throws {
        #expect(HostInstaller.version(ofRemoteBinary: "~/.alloy/host/0123456789abcdef/alloy-host") == "0123456789abcdef")
        for bad in ["~/.alloy/host/0123456789abcdeg/alloy-host", "~/.alloy/host/0123456789ABCDEF/alloy-host",
                    "~/.alloy/host/0123456789abcde/alloy-host", "/home/x/.alloy/host/0123456789abcdef/alloy-host",
                    "~/.alloy/host/0123456789abcdef/alloy-host --evil", "~/.alloy/host//alloy-host"] {
            #expect(HostInstaller.version(ofRemoteBinary: bad) == nil, "\(bad)")
        }
        #expect(throws: SSHError.self) { try HostInstaller.remoteBinary(version: "x; rm -rf /") }
        #expect(try HostInstaller.remoteBinary(version: "0123456789abcdef") == "~/.alloy/host/0123456789abcdef/alloy-host")
    }

    @Test func versionIsThePrefixOfTheFullHash() async throws {
        let identity = try await HostInstaller.identity(of: hostBinary())
        #expect(identity.version == (try HostPaths.contentVersion(ofBinaryAt: hostBinary())))
        #expect(identity.sha256.count == 64 && identity.sha256.hasPrefix(identity.version))
    }

    @Test func locatePrefersTheBundledHelperThenTheBuildDirectory() throws {
        let dir = TempDir("locate")
        let fm = FileManager.default
        let bundle = dir.file("Alloy.app"), cwd = dir.file("checkout")
        func put(_ url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        }
        let helper = bundle.appendingPathComponent("Contents/Helpers/alloy-host")
        let debug = cwd.appendingPathComponent(".build/debug/alloy-host"), release = cwd.appendingPathComponent(".build/release/alloy-host")
        #expect(HostBinary.locate(bundleURL: bundle, currentDirectory: cwd) == nil)
        try put(release)
        #expect(HostBinary.locate(bundleURL: bundle, currentDirectory: cwd) == release)
        try put(debug)
        #expect(HostBinary.locate(bundleURL: bundle, currentDirectory: cwd) == debug)
        try put(helper)
        #expect(HostBinary.locate(bundleURL: bundle, currentDirectory: cwd) == helper, "the bundled helper wins over a dev build")
        // A helper that is not executable is skipped.
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: helper.path)
        #expect(HostBinary.locate(bundleURL: bundle, currentDirectory: cwd) == debug)
    }

    @Test func semverOrdersReleases() {
        #expect(HostBuild.isNewer("0.2.0", than: "0.1.9"))
        #expect(HostBuild.isNewer("0.10.0", than: "0.9.0"))
        #expect(HostBuild.isNewer("1.0", than: "0.9.9"))
        #expect(!HostBuild.isNewer("0.2.0", than: "0.2.0"))
        #expect(!HostBuild.isNewer("0.1.0", than: "0.2.0"))
        #expect(!HostBuild.isNewer("0.2.0", than: "garbage"))
        #expect(HostBuild.isNewer(HostBuild.release, than: "0.0.0"), "a daemon that reports no release is older")
    }

    private func tempFiles(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".alloy-host.tmp") }
    }
}
