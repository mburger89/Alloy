import AlloyTestSupport
import Foundation
import Testing
@testable import AlloyCore

/// The scratch window's workspace: chat ready with no folder, the folder made at the first prompt.
@Suite(.serialized) final class ScratchWorkspaceTests {
    private var dirs: [URL] = []
    deinit { dirs.forEach { try? FileManager.default.removeItem(at: $0) } }

    private final class Launches: @unchecked Sendable {
        private let lock = NSLock()
        private var configs: [LaunchConfiguration] = []
        var all: [LaunchConfiguration] { lock.withLock { configs } }
        var factory: TransportFactory {
            { [self] cfg in
                lock.withLock { configs.append(cfg) }
                return ScriptedTransport()
            }
        }
    }

    private func tempDir() -> URL {
        let u = TempFiles.url("alloy-scratch")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        let r = u.resolvingSymlinksInPath()
        dirs.append(r)
        return r
    }

    /// A scratch workspace whose folder `Scratch/Untitled-2026-12-05-1` is not on disk yet.
    @MainActor
    private func scratch(_ launches: Launches) -> (workspace: Workspace, root: URL, support: URL) {
        let support = tempDir()
        let root = ScratchFolder.directory(appSupport: support).appendingPathComponent("Untitled-2026-12-05-1", isDirectory: true)
        let workspace = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(),
                                  locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                                  makeTransport: launches.factory, home: tempDir())
        workspace.enterScratchMode()
        return (workspace, root, support)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test @MainActor func openingTheWindowMakesAChatReadySessionAndNoFolder() async throws {
        let launches = Launches()
        let (workspace, root, support) = scratch(launches)
        let session = await workspace.openScratchSession()
        #expect(workspace.isScratch)
        #expect(workspace.selectedSessionID == session.id)
        #expect(workspace.composerFocusRequest == session.id)
        #expect(session.status == .dormant)
        #expect(launches.all.isEmpty)
        #expect(!exists(root))
        #expect(!exists(ScratchFolder.directory(appSupport: support)))
        #expect(workspace.mode == .chat)
    }

    @Test @MainActor func anUnusedWindowLeavesNothingBehindInTheDataFolder() async throws {
        let launches = Launches()
        let (workspace, _, support) = scratch(launches)
        _ = await workspace.openScratchSession()
        workspace.persistSessions()
        workspace.scheduleUIStateWrite()
        await workspace.flushUIState()
        let walker = FileManager.default.enumerator(atPath: support.path)
        let files = (walker?.allObjects as? [String]) ?? []
        // The shared knowledge pool is every window's, made on first use; nothing is per project, and no Scratch folder exists.
        let perProject = files.filter { $0 != "Alloy" && !$0.hasPrefix("Alloy/Shared") }
        #expect(perProject.isEmpty, "\(perProject)")
    }

    @Test @MainActor func theFirstPromptCreatesTheFolderAndStartsTheAgentInIt() async throws {
        let launches = Launches()
        let (workspace, root, _) = scratch(launches)
        var created: [URL] = []
        workspace.onScratchFolderCreated = { created.append($0) }
        let session = await workspace.openScratchSession()
        #expect(!workspace.hasScratchConversation)
        await workspace.send("hello", to: session.id)
        #expect(exists(root))
        #expect(!exists(root.appendingPathComponent(".git")))
        #expect(created == [root])
        #expect(workspace.hasScratchConversation)
        #expect(launches.all.map(\.projectDirectory) == [root])
    }

    @Test @MainActor func theFolderIsCreatedOncePerWindow() async throws {
        let launches = Launches()
        let (workspace, root, _) = scratch(launches)
        var created = 0
        workspace.onScratchFolderCreated = { _ in created += 1 }
        let first = await workspace.openScratchSession()
        let second = await workspace.newSession(name: "Second", purpose: .coding, select: true)
        #expect(!exists(root))
        await workspace.send("one", to: first.id)
        await workspace.send("two", to: second.id)
        #expect(created == 1)
        #expect(launches.all.count == 2)
    }

    @Test @MainActor func aFailedFolderCreationFailsTheLaunchAndLeavesTheWindowUnused() async throws {
        let launches = Launches()
        let support = tempDir()
        // The scratch directory's parent is a plain file, so the folder cannot be made.
        let blocker = ScratchFolder.directory(appSupport: support).deletingLastPathComponent()
        try Data().write(to: blocker)
        let root = ScratchFolder.directory(appSupport: support).appendingPathComponent("Untitled-2026-12-05-1", isDirectory: true)
        let workspace = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(),
                                  locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                                  makeTransport: launches.factory, home: tempDir())
        workspace.enterScratchMode()
        let session = await workspace.openScratchSession()
        await workspace.send("hello", to: session.id)
        #expect(launches.all.isEmpty)
        // The prompt is on screen, so the window holds a conversation even though no folder was made: a swap must not drop it.
        #expect(workspace.hasScratchConversation)
        #expect(!workspace.scratchFolderCreated)
        if case .failedToLaunch = session.status {} else { Issue.record("status \(session.status)") }
    }

    @Test @MainActor func displayNames() {
        let launches = Launches()
        let (workspace, _, _) = scratch(launches)
        #expect(workspace.displayName == "Untitled")
        let plain = Workspace(projectRoot: URL(fileURLWithPath: "/home/me/app", isDirectory: true), appSupport: tempDir(),
                              settings: AlloySettings(), makeTransport: launches.factory, home: tempDir())
        #expect(plain.displayName == "app")
        #expect(!plain.isScratch)
        let reopened = Workspace(projectRoot: URL(fileURLWithPath: "/home/me/Scratch/Untitled-2026-12-05-2", isDirectory: true),
                                 appSupport: tempDir(), settings: AlloySettings(), makeTransport: launches.factory, home: tempDir())
        #expect(reopened.displayName == "Untitled (2026-12-05)")
    }

    @Test @MainActor func aWindowWithoutAProjectHasItsOwnIntroSeed() {
        let launches = Launches()
        let a = scratch(launches).workspace, b = scratch(launches).workspace
        #expect(a.introSeed != b.introSeed)
    }

    @Test @MainActor func aFolderThatAppearedAfterTheClaimIsAnErrorNotAMove() async throws {
        let launches = Launches()
        let (workspace, root, _) = scratch(launches)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: root.appendingPathComponent("note.txt"))
        var created = 0
        workspace.onScratchFolderCreated = { _ in created += 1 }
        let session = await workspace.openScratchSession()
        await workspace.send("hello", to: session.id)
        #expect(workspace.projectRoot == root)
        #expect(created == 0 && !workspace.scratchFolderCreated && launches.all.isEmpty)
        #expect(try String(contentsOf: root.appendingPathComponent("note.txt"), encoding: .utf8) == "keep")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root.deletingLastPathComponent().path)
        #expect(siblings == [root.lastPathComponent], "\(siblings)")
        if case .failedToLaunch = session.status {} else { Issue.record("status \(session.status)") }
    }

    @Test @MainActor func twoFirstPromptsAtOnceMakeTheFolderOnceAndNothingElse() async throws {
        let launches = Launches()
        let (workspace, root, _) = scratch(launches)
        var created: [URL] = []
        workspace.onScratchFolderCreated = { created.append($0) }
        let first = await workspace.openScratchSession()
        let second = await workspace.newSession(name: "Second", purpose: .coding, select: false)
        async let a: Void = workspace.send("one", to: first.id)
        async let b: Void = workspace.send("two", to: second.id)
        _ = await (a, b)
        #expect(created == [root])
        #expect(workspace.projectRoot == root && exists(root))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root.deletingLastPathComponent().path)
        #expect(siblings == [root.lastPathComponent], "\(siblings)")
        #expect(launches.all.count == 2 && launches.all.allSatisfy { $0.projectDirectory == root })
    }

    @Test func exclusiveCreationFailsWhenTheFolderExists() async throws {
        let dir = tempDir().appendingPathComponent("a/b", isDirectory: true)
        let fs = LocalHost().fs
        #expect(try await fs.createDirectoryExclusively(dir))
        #expect(try await !fs.createDirectoryExclusively(dir))
    }
}
