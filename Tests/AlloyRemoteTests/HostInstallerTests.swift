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
        fixture.set("FAKE_SSH_UNAME", "Linux riscv64")
        do {
            _ = try await fixture.ensureInstalled()
            Issue.record("Linux riscv64 must be unsupported")
        } catch let error as SSHError {
            #expect(error == .unsupported("Linux riscv64"))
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
        #expect(HostBinary.locate(for: .macOSArm64, bundleURL: bundle, currentDirectory: cwd) == nil)
        try put(release)
        #expect(HostBinary.locate(for: .macOSArm64, bundleURL: bundle, currentDirectory: cwd) == release)
        try put(debug)
        #expect(HostBinary.locate(for: .macOSArm64, bundleURL: bundle, currentDirectory: cwd) == debug)
        try put(helper)
        #expect(HostBinary.locate(for: .macOSArm64, bundleURL: bundle, currentDirectory: cwd) == helper, "the bundled helper wins over a dev build")
        // A helper that is not executable is skipped.
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: helper.path)
        #expect(HostBinary.locate(for: .macOSArm64, bundleURL: bundle, currentDirectory: cwd) == debug)
    }

    @Test func serverPlatformParsesUname() {
        #expect(ServerPlatform(uname: "Darwin arm64") == .macOSArm64)
        #expect(ServerPlatform(uname: "Linux x86_64") == .linuxX86_64)
        #expect(ServerPlatform(uname: "Linux aarch64") == .linuxAarch64)
        for bad in ["Linux armv7l", "Linux riscv64", "FreeBSD amd64", "Darwin x86_64", "", "Linux aarch64 extra", "linux aarch64"] {
            #expect(ServerPlatform(uname: bad) == nil, "\(bad)")
        }
    }

    @Test func serverPlatformHookValues() {
        #expect(ServerPlatform(hook: "linux-x86_64") == .linuxX86_64)
        #expect(ServerPlatform(hook: "linux-aarch64") == .linuxAarch64)
        #expect(ServerPlatform(hook: "macos-arm64") == .macOSArm64)
        for bad in ["", "Linux x86_64", "x86_64", "linux-riscv64", "linux-x86_64 "] { #expect(ServerPlatform(hook: bad) == nil, "\(bad)") }
    }

    /// The hook swaps the program put on the server, in DEBUG builds only: a release build has the hook compiled out, so the
    /// server's own platform decides. With no program for the chosen platform the error names it, which shows who decided.
    @Test func platformHookIsReadOnlyInDebugBuilds() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_UNAME", "Linux aarch64")
        fixture.set("ALLOY_SERVER_PLATFORM", "linux-x86_64")
        do {
            _ = try await HostInstaller.ensureInstalled(fixture.target, binaries: { _ in nil }, environment: fixture.environment,
                                                        commandTimeout: .seconds(30))
            Issue.record("no program to install: must throw")
        } catch let error as SSHError {
#if DEBUG
            #expect(error == .noServerProgram("Linux x86_64"), "DEBUG: the hook picks the platform")
#else
            #expect(error == .noServerProgram("Linux aarch64"), "release: the hook is ignored")
#endif
        }
    }

    @Test func unsupportedServerUploadsNothing() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_UNAME", "FreeBSD amd64")
        do { _ = try await fixture.ensureInstalled(); Issue.record("FreeBSD must be unsupported") } catch let error as SSHError {
            #expect(error == .unsupported("FreeBSD amd64"))
        }
        #expect(fixture.sshCommands.count == 1, "only the probe reaches the server: \(fixture.sshCommands)")
    }

    /// A bundle and a checkout holding one distinct fake binary per platform. Each prints its own version (the first 16 hex of its
    /// own SHA-256) for `--version`, as the real one does.
    private func platformBinaries(_ dir: TempDir) throws -> (lookup: HostBinary.Lookup, urls: [ServerPlatform: URL]) {
        let fm = FileManager.default
        let bundle = dir.file("Alloy.app"), cwd = dir.file("checkout")
        let urls: [ServerPlatform: URL] = [
            .macOSArm64: bundle.appendingPathComponent("Contents/Helpers/alloy-host"),
            .linuxX86_64: cwd.appendingPathComponent("build/linux/x86_64/alloy-host"),
            .linuxAarch64: cwd.appendingPathComponent("build/linux/aarch64/alloy-host"),
        ]
        for (platform, url) in urls {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: Data(("#!/bin/sh\n# \(platform)\n" + #"echo "$(sha256sum "$0" 2>/dev/null || shasum -a 256 "$0")" | cut -c1-16"# + "\n").utf8), attributes: [.posixPermissions: 0o755])
        }
        return ({ HostBinary.locate(for: $0, bundleURL: bundle, currentDirectory: cwd) }, urls)
    }

    @Test func linuxUploadsTheMatchingBinary() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let dir = TempDir("platform-binaries")
        let (lookup, urls) = try platformBinaries(dir)
        fixture.set("FAKE_SSH_UNAME", "Linux aarch64")
        let path = try await HostInstaller.ensureInstalled(fixture.target, binaries: lookup, environment: fixture.environment,
                                                           commandTimeout: .seconds(30))
        let aarch64 = try #require(urls[.linuxAarch64])
        let identity = try await HostInstaller.identity(of: aarch64)
        #expect(path == "~/.alloy/host/\(identity.version)/alloy-host")
        let installed = fixture.host.home.url.appendingPathComponent(identity.version).appendingPathComponent("alloy-host")
        #expect(try Data(contentsOf: installed) == Data(contentsOf: aarch64), "the aarch64 binary was uploaded, byte for byte")
        for other in [ServerPlatform.macOSArm64, .linuxX86_64] {
            let version = try await HostInstaller.identity(of: try #require(urls[other])).version
            #expect(!FileManager.default.fileExists(atPath: fixture.host.home.url.appendingPathComponent(version).path), "\(other)")
        }
        #expect(fixture.sshCommands.filter { $0.contains("cat >") }.count == 1)
    }

    @Test func aSupportedServerWithoutABinaryForItUploadsNothing() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_UNAME", "Linux aarch64")
        let onlyMac: HostBinary.Lookup = { $0 == .macOSArm64 ? hostBinary() : nil }
        do {
            _ = try await HostInstaller.ensureInstalled(fixture.target, binaries: onlyMac, environment: fixture.environment,
                                                        commandTimeout: .seconds(30))
            Issue.record("no binary for Linux aarch64 must fail")
        } catch let error as SSHError {
            #expect(error == .noServerProgram("Linux aarch64"))
        }
        #expect(fixture.sshCommands.count == 1, "only the probe reaches the server: \(fixture.sshCommands)")
    }

    @Test func twoPlatformsOnOneAliasNeverShareAnInstall() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let dir = TempDir("platform-binaries")
        let (lookup, urls) = try platformBinaries(dir)
        var linux = fixture.environment, mac = fixture.environment
        linux["FAKE_SSH_UNAME"] = .some("Linux x86_64")
        mac["FAKE_SSH_UNAME"] = .some("Darwin arm64")
        let target = try fixture.target
        async let a = HostInstaller.ensureInstalled(target, binaries: lookup, environment: linux, commandTimeout: .seconds(30))
        async let b = HostInstaller.ensureInstalled(target, binaries: lookup, environment: mac, commandTimeout: .seconds(30))
        let (linuxPath, macPath) = try await (a, b)
        let linuxVersion = try await HostInstaller.identity(of: try #require(urls[.linuxX86_64])).version
        let macVersion = try await HostInstaller.identity(of: try #require(urls[.macOSArm64])).version
        #expect(linuxPath == "~/.alloy/host/\(linuxVersion)/alloy-host")
        #expect(macPath == "~/.alloy/host/\(macVersion)/alloy-host")
        #expect(linuxPath != macPath)
    }

    @Test func verifyFallsBackToShasum() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_NO_SHA256SUM", "1")
        let path = try await fixture.ensureInstalled()
        #expect(path == "~/.alloy/host/\(fixture.remoteVersion)/alloy-host")
        #expect(try Data(contentsOf: fixture.installedBinary) == Data(contentsOf: fixture.binary))
        #expect(fixture.sshCommands.contains { $0.contains("sha256sum") && $0.contains("shasum -a 256") })
    }

    /// The login shell of a server may be fish or csh: only a command wrapped in `/bin/sh -c` may use POSIX syntax.
    @Test func everyInstallCommandSurvivesANonPOSIXLoginShell() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        fixture.set("FAKE_SSH_FISH", "1")
        let path = try await fixture.ensureInstalled()
        #expect(path == "~/.alloy/host/\(fixture.remoteVersion)/alloy-host")
        #expect(try Data(contentsOf: fixture.installedBinary) == Data(contentsOf: fixture.binary))
    }

    // MARK: Compressed programs

    /// A small program, and the same bytes gzipped with `gzip -9n` (what the bundle holds), in a fresh directory.
    private func gzippedProgram(_ dir: TempDir, name: String = "alloy-host", extra: Int = 300_000) throws -> (raw: URL, gz: URL) {
        let raw = dir.file(name)
        var bytes = Data("#!/bin/sh\necho 0123456789abcdef\n".utf8)
        // Not all alike, so the compressed file is smaller but not tiny, and spans several chunks when decompressed.
        for i in 0..<extra { bytes.append(UInt8(truncatingIfNeeded: (i &* 2654435761) >> 7)) }
        try bytes.write(to: raw)
        let gz = dir.file(name + ".gz")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-9n", "-c", raw.path]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try data.write(to: gz)
        return (raw, gz)
    }

    @Test func aGzipFileAndItsRawBytesHaveOneVersion() async throws {
        let dir = TempDir("gz-identity")
        let (raw, gz) = try gzippedProgram(dir)
        let fromRaw = try await HostInstaller.identity(of: raw), fromGz = try await HostInstaller.identity(of: gz)
        #expect(fromGz == fromRaw)
        #expect(fromGz.version.count == 16 && fromGz.sha256.hasPrefix(fromGz.version))
        #expect(try Data(contentsOf: gz).count < Data(contentsOf: raw).count)
        // A file that is not gzip fails to hash instead of giving a wrong version.
        let bogus = dir.file("bogus.gz")
        try Data("not gzip".utf8).write(to: bogus)
        await #expect(throws: (any Error).self) { _ = try await HostInstaller.identity(of: bogus) }
    }

    /// The decompressed bytes of a gzip file, through `GzipFile` with the given chunk size and inflater.
    private func inflated(_ gz: URL, chunkSize: Int = 256 * 1024, portable: Bool) async throws -> Data {
        var out = Data()
        try await GzipFile.forEachChunk(of: gz, chunkSize: chunkSize, portable: portable) { out.append($0) }
        return out
    }

    @Test(arguments: ["pseudo-random", "zeros", "text", "incompressible", "empty", "one byte"])
    func bothInflatersGiveTheOriginalBytes(kind: String) async throws {
        let dir = TempDir("gz-kinds")
        var bytes = Data()
        switch kind {
        case "pseudo-random": for i in 0..<300_000 { bytes.append(UInt8(truncatingIfNeeded: (i &* 2654435761) >> 7)) }
        case "zeros": bytes = Data(repeating: 0, count: 1_500_000)
        case "text": bytes = Data(String(repeating: "the quick brown fox jumps over the lazy dog; alloy-host 0123456789\n", count: 4000).utf8)
        case "incompressible":
            var generator = SystemRandomNumberGenerator()
            for _ in 0..<150_000 { bytes.append(UInt8.random(in: 0...255, using: &generator)) }
        case "one byte": bytes = Data([42])
        default: break
        }
        let raw = dir.file("input")
        try bytes.write(to: raw)
        let gz = dir.file("input.gz")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-9n", "-c", raw.path]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        try out.fileHandleForReading.readDataToEndOfFile().write(to: gz)
        process.waitUntilExit()
        for portable in [false, true] {
            #expect(try await inflated(gz, portable: portable) == bytes, "\(kind), portable \(portable)")
            // Chunks of any size make the same bytes, in order.
            #expect(try await inflated(gz, chunkSize: 1000, portable: portable) == bytes, "\(kind), portable \(portable), small chunks")
        }
        #expect(try await GzipFile.sha256Hex(of: gz, portable: true) == GzipFile.sha256Hex(of: gz, portable: false))
    }

    @Test func aTruncatedOrDamagedGzipFileFailsInsteadOfGivingWrongBytes() async throws {
        let dir = TempDir("gz-damaged-file")
        let (_, gz) = try gzippedProgram(dir)
        let whole = try Data(contentsOf: gz)
        let cut = dir.file("cut.gz")
        try whole.prefix(whole.count / 2).write(to: cut)
        for portable in [false, true] {
            await #expect(throws: (any Error).self) { _ = try await inflated(cut, portable: portable) }
        }
        let junk = dir.file("junk.gz")
        try (whole.prefix(10) + Data(repeating: 0xff, count: 500)).write(to: junk)
        for portable in [false, true] {
            await #expect(throws: (any Error).self) { _ = try await inflated(junk, portable: portable) }
        }
    }

    @Test func gzipHeaderFieldsAreSkipped() async throws {
        // `gzip` without -n stores the file name (FNAME); the decompressed bytes and so the version are the same.
        let dir = TempDir("gz-name")
        let (raw, _) = try gzippedProgram(dir, extra: 1000)
        let named = dir.file("named.gz")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-c", raw.path]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        try out.fileHandleForReading.readDataToEndOfFile().write(to: named)
        process.waitUntilExit()
        #expect(try await HostInstaller.identity(of: named) == HostInstaller.identity(of: raw))
    }

    /// Installs the gzipped program on a fake Linux x86_64 server, returning what the server was sent and what it now holds.
    private func installGzipped(serverHasGzip: Bool) async throws -> (sent: Data, installed: Data, raw: Data, gz: Data, commands: [String]) {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let dir = TempDir("gz-upload")
        let (raw, gz) = try gzippedProgram(dir)
        let received = dir.file("received")
        fixture.set("FAKE_SSH_UNAME", "Linux x86_64")
        fixture.set("FAKE_SSH_UPLOAD_COPY", received.path)
        if !serverHasGzip { fixture.set("FAKE_SSH_NO_GZIP", "1") }
        let path = try await HostInstaller.ensureInstalled(fixture.target, binaries: { $0 == .linuxX86_64 ? gz : nil },
                                                           environment: fixture.environment, commandTimeout: .seconds(30))
        let identity = try await HostInstaller.identity(of: raw)
        #expect(path == "~/.alloy/host/\(identity.version)/alloy-host")
        let installed = fixture.host.home.url.appendingPathComponent(identity.version).appendingPathComponent("alloy-host")
        #expect(try tempFiles(in: installed.deletingLastPathComponent()).isEmpty)
        return (try Data(contentsOf: received), try Data(contentsOf: installed), try Data(contentsOf: raw), try Data(contentsOf: gz),
                fixture.sshCommands)
    }

    @Test func aServerWithGzipIsSentTheCompressedBytes() async throws {
        let result = try await installGzipped(serverHasGzip: true)
        #expect(result.sent == result.gz, "the compressed file went over the link as it is")
        #expect(result.installed == result.raw, "and the server unpacked it to the original bytes (the verify compared their hash)")
        #expect(result.commands.contains { $0.contains("gzip -dc >") })
        #expect(!result.commands.contains { $0.contains("cat >") })
        #expect(result.commands.filter { $0.contains("command -v gzip") }.count == 1, "the gzip check rides on the probe")
    }

    @Test func aServerWithoutGzipIsSentTheDecompressedBytes() async throws {
        let result = try await installGzipped(serverHasGzip: false)
        #expect(result.sent == result.raw, "the decompressed bytes went over the link")
        #expect(result.installed == result.raw)
        #expect(result.commands.contains { $0.contains("cat >") })
        #expect(!result.commands.contains { $0.contains("gzip -dc >") })
    }

    @Test func aRawProgramIsSentRawEvenToAServerWithGzip() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let dir = TempDir("gz-raw")
        let (raw, _) = try gzippedProgram(dir)
        let received = dir.file("received")
        fixture.set("FAKE_SSH_UNAME", "Linux aarch64")
        fixture.set("FAKE_SSH_UPLOAD_COPY", received.path)
        _ = try await HostInstaller.ensureInstalled(fixture.target, binaries: { $0 == .linuxAarch64 ? raw : nil },
                                                    environment: fixture.environment, commandTimeout: .seconds(30))
        #expect(try Data(contentsOf: received) == Data(contentsOf: raw))
        #expect(fixture.sshCommands.contains { $0.contains("cat >") })
    }

    @Test func aDamagedCompressedUploadFailsTheVerify() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let dir = TempDir("gz-damaged")
        let (_, gz) = try gzippedProgram(dir)
        fixture.set("FAKE_SSH_UNAME", "Linux x86_64")
        fixture.set("FAKE_SSH_NO_GZIP", "1")
        fixture.set("FAKE_SSH_CORRUPT", "1")
        do {
            _ = try await HostInstaller.ensureInstalled(fixture.target, binaries: { $0 == .linuxX86_64 ? gz : nil },
                                                        environment: fixture.environment, commandTimeout: .seconds(30))
            Issue.record("a damaged upload must fail")
        } catch let error as SSHError {
            #expect(error == .bridgeRefused("the uploaded alloy-host did not verify"))
        }
    }

    @Test func locateForAPlatformLooksWhereTheBundleAndCheckoutPutIt() throws {
        let dir = TempDir("locate-platform")
        let fm = FileManager.default
        let bundle = dir.file("Alloy.app"), cwd = dir.file("checkout")
        func put(_ url: URL, mode: Int = 0o755) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: Data("x".utf8), attributes: [.posixPermissions: mode])
        }
        func locate(_ platform: ServerPlatform) -> URL? { HostBinary.locate(for: platform, bundleURL: bundle, currentDirectory: cwd) }
        #expect(locate(.linuxAarch64) == nil)
        let dev = cwd.appendingPathComponent("build/linux/aarch64/alloy-host")
        try put(dev)
        try put(bundle.appendingPathComponent("Contents/Resources/linux/aarch64/alloy-host"))
        #expect(locate(.linuxAarch64) == dev, "a raw program in the bundle is not what the bundle ships")
        #expect(locate(.linuxAarch64) == dev)
        #expect(locate(.linuxX86_64) == nil, "the other architecture is not substituted")
        #expect(locate(.macOSArm64) == nil, "a Linux binary is never offered to a Mac")
        let resource = bundle.appendingPathComponent("Contents/Resources/linux/aarch64/alloy-host.gz")
        try put(resource, mode: 0o644)  // a resource need not be executable: it is only ever read and uploaded
        #expect(locate(.linuxAarch64) == resource, "the bundled copy wins over a dev build")
        let helper = bundle.appendingPathComponent("Contents/Helpers/alloy-host")
        try put(helper)
        #expect(locate(.macOSArm64) == helper)
        #expect(locate(.linuxAarch64) == resource, "a Mac helper is never offered to Linux")
    }

    @Test func aCopyInAnotherDirectoryIsNotInstalled() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        // A directory that is not the wanted version's holds a program that prints the wanted version; the exact path is missing.
        let other = fixture.host.home.url.appendingPathComponent("0000000000000000")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let script = other.appendingPathComponent("alloy-host")
        try Data("#!/bin/sh\necho \(fixture.remoteVersion)\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        _ = try await fixture.ensureInstalled()
        #expect(FileManager.default.isExecutableFile(atPath: fixture.installedBinary.path), "the exact path exists after connecting")
        #expect(fixture.sshCommands.filter { $0.contains("cat >") }.count == 1)
    }

    @Test func anOldVersionThatHangsDoesNotBlockConnecting() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let old = fixture.host.home.url.appendingPathComponent("1111111111111111")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let script = old.appendingPathComponent("alloy-host")
        let pidFile = old.appendingPathComponent("pid")
        try Data("#!/bin/sh\necho $$ > \(pidFile.path)\nexec sleep 300\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                kill(pid, SIGKILL)
            }
        }
        let started = ContinuousClock.now
        let path = try await fixture.ensureInstalled(commandTimeout: .seconds(10))
        #expect(path == "~/.alloy/host/\(fixture.remoteVersion)/alloy-host")
        #expect(ContinuousClock.now - started < .seconds(8))
        #expect(!FileManager.default.fileExists(atPath: pidFile.path), "the old version was never run")
    }

    @Test func anUnreadableBinaryOnlyAffectsItsOwnPlatform() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let dir = TempDir("platform-binaries")
        let (_, urls) = try platformBinaries(dir)
        let x86 = try #require(urls[.linuxX86_64])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: x86.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: x86.path) }
        let lookup: HostBinary.Lookup = { urls[$0] }
        // Another platform's server connects as if nothing were wrong.
        fixture.set("FAKE_SSH_UNAME", "Linux aarch64")
        let path = try await HostInstaller.ensureInstalled(fixture.target, binaries: lookup, environment: fixture.environment,
                                                           commandTimeout: .seconds(30))
        #expect(path.hasPrefix("~/.alloy/host/"))
        let uploads = fixture.sshCommands.filter { $0.contains("cat >") }.count
        #expect(uploads == 1)
        // A server of the unreadable platform fails with the real reason, and nothing more is uploaded.
        fixture.set("FAKE_SSH_UNAME", "Linux x86_64")
        do {
            _ = try await HostInstaller.ensureInstalled(fixture.target, binaries: lookup, environment: fixture.environment,
                                                        commandTimeout: .seconds(30))
            Issue.record("an unreadable binary must fail")
        } catch let error as SSHError {
            #expect(error == .bridgeRefused("the server program for Linux x86_64 could not be read"))
        }
        #expect(fixture.sshCommands.filter { $0.contains("cat >") }.count == uploads)
    }

    @Test func eachPlatformGetsItsOwnVersion() async throws {
        let fixture = try SSHFixture()
        defer { fixture.shutdown() }
        let dir = TempDir("platform-binaries")
        let (lookup, urls) = try platformBinaries(dir)
        var versions: Set<String> = []
        for platform in [ServerPlatform.macOSArm64, .linuxX86_64, .linuxAarch64] {
            let url = try #require(urls[platform])
            let version = try await HostInstaller.identity(of: url).version
            versions.insert(version)
            fixture.set("FAKE_SSH_UNAME", platform.uname)
            for _ in 0..<2 {  // the second call finds that platform's version there and uploads nothing
                let path = try await HostInstaller.ensureInstalled(fixture.target, binaries: lookup, environment: fixture.environment,
                                                                   commandTimeout: .seconds(30))
                #expect(path == "~/.alloy/host/\(version)/alloy-host", "\(platform)")
            }
            let installed = fixture.host.home.url.appendingPathComponent(version).appendingPathComponent("alloy-host")
            #expect(try Data(contentsOf: installed) == Data(contentsOf: url), "\(platform) uploaded its own bytes")
        }
        #expect(versions.count == 3)
        #expect(fixture.sshCommands.filter { $0.contains("cat >") }.count == 3)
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
