@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

@Suite struct FileIndexTests {
    private func tempDir() throws -> URL {
        let url = TempFiles.url("alloy-fi")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ root: URL, _ path: String, _ text: String = "x") throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    @Test func gitIndexHonoursIgnore() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try git(root, "init", "-q")
        try write(root, ".gitignore", "build/\n")
        try write(root, "build/out.o")
        try write(root, "src/a.swift")
        try write(root, "tracked file.txt")
        let index = FileIndex(root: root)
        await index.refresh()
        let paths = await index.paths()
        #expect(paths.contains("src/a.swift"))
        #expect(paths.contains("tracked file.txt"))
        #expect(paths.contains(".gitignore"))
        #expect(!paths.contains { $0.hasPrefix("build/") })
    }

    /// A local host whose git is scripted: `gitStatus` -1 is what the local runner reports for a git it will not
    /// run (not found, the `/usr/bin` shim without developer tools, too old); a script path runs that file as git.
    private struct ScriptedGitHost: ProjectHost {
        var script: URL?
        let local = LocalHost()
        var id: HostID { .local }
        var fs: any HostFileSystem { local.fs }
        var processes: any HostProcesses { ScriptedGit(script: script, inner: local.processes) }
        func changes(root: URL) -> any FileChangeSource { local.changes(root: root) }
        func projectStore(root: URL, appSupport: URL) -> URL { local.projectStore(root: root, appSupport: appSupport) }
        func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                    maxResults: Int) -> AsyncStream<SearchBatch> {
            local.search(root: root, query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated, maxResults: maxResults)
        }
    }

    private struct ScriptedGit: HostProcesses {
        var script: URL?
        var inner: any HostProcesses
        var isLocal: Bool { inner.isLocal }
        var home: URL { inner.home }
        func loginPATH() async -> String? { await inner.loginPATH() }
        func locate(_ name: String, override: String?, extraDirectories: [URL]) async -> URL? {
            await inner.locate(name, override: override, extraDirectories: extraDirectories)
        }
        func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
                 terminateAfter: Double, killAfter: Double) async -> HostRun {
            await inner.run(executable, args, cwd: cwd, stdin: stdin, environment: environment,
                            terminateAfter: terminateAfter, killAfter: killAfter)
        }
        func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool, terminateAfter: Double,
                 killAfter: Double) async -> HostRun {
            guard let script else { return HostRun(status: -1) }
            return await inner.run(script, [], cwd: root, stdin: nil, environment: nil,
                                   terminateAfter: terminateAfter, killAfter: killAfter)
        }
    }

    /// A local host whose git is the real `GitProcess.run` over an injected resolution of `gitPath`.
    private struct ResolvedGitHost: ProjectHost {
        let resolution: GitExecutable.Resolution
        let local = LocalHost()
        var id: HostID { .local }
        var fs: any HostFileSystem { local.fs }
        var processes: any HostProcesses { ResolvedGit(resolution: resolution, inner: local.processes) }
        func changes(root: URL) -> any FileChangeSource { local.changes(root: root) }
        func projectStore(root: URL, appSupport: URL) -> URL { local.projectStore(root: root, appSupport: appSupport) }
        func search(root: URL, query: SearchQuery, paths: [String], exclude: [String], indexTruncated: Bool,
                    maxResults: Int) -> AsyncStream<SearchBatch> {
            local.search(root: root, query: query, paths: paths, exclude: exclude, indexTruncated: indexTruncated, maxResults: maxResults)
        }
    }

    private struct ResolvedGit: HostProcesses {
        let resolution: GitExecutable.Resolution
        let inner: any HostProcesses
        var isLocal: Bool { inner.isLocal }
        var home: URL { inner.home }
        func loginPATH() async -> String? { await inner.loginPATH() }
        func locate(_ name: String, override: String?, extraDirectories: [URL]) async -> URL? {
            await inner.locate(name, override: override, extraDirectories: extraDirectories)
        }
        func run(_ executable: URL, _ args: [String], cwd: URL, stdin: Data?, environment: [String: String]?,
                 terminateAfter: Double, killAfter: Double) async -> HostRun {
            await inner.run(executable, args, cwd: cwd, stdin: stdin, environment: environment,
                            terminateAfter: terminateAfter, killAfter: killAfter)
        }
        func git(_ args: [String], in root: URL, stdin: Data?, readOnly: Bool, terminateAfter: Double,
                 killAfter: Double) async -> HostRun {
            let r = await GitProcess.run(args, in: root, stdin: stdin, readOnly: readOnly, terminateAfter: terminateAfter,
                                         killAfter: killAfter, resolution: resolution)
            return HostRun(status: r.status, stdout: r.stdout, stderr: r.stderr, timedOut: r.timedOut)
        }
    }

    /// The `/usr/bin/git` shim without a developer toolchain is never run (it would pop a dialog): the index falls back to
    /// the walk. The control run proves the marker shim does start when git resolves as usable.
    @Test func fileIndexNeverRunsAGitShimWithoutTools() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "src/a.swift")
        let marker = root.appendingPathComponent("marker-ran")
        let script = root.appendingPathComponent("fake-git.sh")
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        // The real resolver, with probes saying: /usr/bin/git exists, no developer directory is selected.
        let shim = GitExecutable.resolve(gitPath: nil, environment: [:], isExecutable: { $0 == "/usr/bin/git" },
                                         xcodeSelectOK: { false }, versionOf: { _ in "git version 2.39.3" })
        #expect(shim == .shimWithoutTools)
        let index = FileIndex(root: root, host: ResolvedGitHost(resolution: shim))
        await index.refresh()
        #expect(await index.paths() == ["fake-git.sh", "src/a.swift"])
        #expect(!FileManager.default.fileExists(atPath: marker.path), "the shim ran")
        // Control: the same script as a usable git does run.
        let usable = GitExecutable.Resolution.usable(path: script.path, version: [2, 39])
        let control = FileIndex(root: root, host: ResolvedGitHost(resolution: usable))
        await control.refresh()
        #expect(FileManager.default.fileExists(atPath: marker.path), "the control run should start the script")
    }

    @Test func fileIndexUsesWalkWhenGitIsNotUsable() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try git(root, "init", "-q")
        try write(root, "src/a.swift")
        try write(root, ".git/x/y.txt")
        let index = FileIndex(root: root, host: ScriptedGitHost(script: nil))
        await index.refresh()
        #expect(await index.paths() == ["src/a.swift"])
    }

    @Test func fileIndexRunsTheHostsGit() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "real.txt")
        let script = root.appendingPathComponent("fake-git.sh")
        try "#!/bin/sh\nprintf 'real.txt\\0gone.txt\\0real.txt\\0'\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let index = FileIndex(root: root, host: ScriptedGitHost(script: script))
        await index.refresh()
        // The listed file that is not on disk and the repeated one are dropped.
        #expect(await index.paths() == ["real.txt"])
    }

    @Test func walkSkipsAFifo() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "a.txt")
        #expect(mkfifo(root.appendingPathComponent("pipe").path, 0o644) == 0)
        let index = FileIndex(root: root)
        await index.refresh()
        #expect(await index.paths() == ["a.txt"])
    }

    @Test func nonGitWalkSkipsBuild() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "src/a.swift")
        for dir in [".git", ".build", "node_modules", ".swiftpm", "DerivedData"] { try write(root, "\(dir)/x/y.txt") }
        try write(root, "src/node_modules/z.js")
        let index = FileIndex(root: root)
        await index.refresh()
        #expect(await index.paths() == ["src/a.swift"])
    }

    @Test func emptyBeforeRefresh() async throws {
        let index = FileIndex(root: try tempDir())
        #expect(await index.paths().isEmpty)
    }

    @Test func deletedTrackedFileIsNotListed() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try git(root, "init", "-q")
        try write(root, "keep.txt"); try write(root, "gone.txt")
        try git(root, "add", ".")
        try git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "x")
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone.txt"))
        let index = FileIndex(root: root)
        await index.refresh()
        #expect(await index.paths() == ["keep.txt"])
    }

    @Test func untrackedUnignoredFileIsListed() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try git(root, "init", "-q")
        try write(root, "new.txt")
        let index = FileIndex(root: root)
        await index.refresh()
        #expect(await index.paths() == ["new.txt"])
    }

    @Test func ignoredFileIsHidden() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try git(root, "init", "-q")
        try write(root, ".gitignore", "*.log\n"); try write(root, "a.log"); try write(root, "a.txt")
        let index = FileIndex(root: root)
        await index.refresh()
        #expect(!(await index.paths()).contains("a.log"))
        #expect(await index.paths().contains("a.txt"))
    }

    @Test func gitDirectoryNeverListed() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try git(root, "init", "-q")
        try write(root, "a.txt")
        let index = FileIndex(root: root)
        await index.refresh()
        #expect(!(await index.paths()).contains { $0.hasPrefix(".git/") })
    }

    @Test func walkSkipsBuildAndNodeModules() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "a.txt"); try write(root, "node_modules/x.js"); try write(root, ".build/y")
        let index = FileIndex(root: root)
        await index.refresh()
        #expect(await index.paths() == ["a.txt"])
        #expect(await index.isTruncated == false)
    }
}
