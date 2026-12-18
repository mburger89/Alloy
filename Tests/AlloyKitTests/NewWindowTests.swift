@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUIPlatform
import MetalUITesting
import Testing

/// File > New Window (⌥⌘N): the command, what it starts, and the scratch window it opens.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct NewWindowTests {
    private var day: Date { Date(timeIntervalSince1970: 1_796_428_800) }   // 2026-12-05 00:00 UTC
    private var calendarName: String {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return ScratchFolder.name(date: day, number: 1, calendar: c)
    }

    /// A centre whose New Window records the argument instead of starting a process.
    private func recording(_ center: CommandCenter, taken: Set<String> = []) -> RecordedArguments {
        let log = RecordedArguments()
        center.startNewInstance = { log.arguments.append($0) }
        center.scratchDirectory = URL(fileURLWithPath: "/home/me/data/Alloy/Scratch", isDirectory: true)
        center.scratchDate = { [day] in day }
        center.scratchExists = { taken.contains($0.lastPathComponent) }
        return log
    }

    final class RecordedArguments { var arguments: [String] = [] }

    @Test func theCommandHasItsChordAndSitsInTheFileMenu() async throws {
        let rig = Rig()
        let window = try alloyWindow(rig.workspace)
        let center = testCenter(for: rig.workspace)
        let command = try #require(center.registry.command(id: "window.new"))
        #expect(command.descriptor.title == "New Window")
        #expect(command.descriptor.shortcut == KeyChord(modifiers: [.alt, .cmd], key: .character("n")))
        #expect(command.descriptor.menu == .file)
        #expect(center.registry.rejections.isEmpty, "\(center.registry.rejections)")
        // ⌥⌘N is held by no other command.
        let holders = center.registry.commands.filter { $0.descriptor.shortcut == command.descriptor.shortcut }
        #expect(holders.map(\.descriptor.id) == ["window.new"])
        let file = try #require(window.testApp.menuBar.first { $0.title == "File" })
        let item = try #require(file.items.first { $0.title == "New Window" })
        #expect(item.shortcut == PlatformKeyEquivalent(key: "n", modifiers: [.command, .option]))
        #expect(item.isEnabled)
    }

    @Test func runningItStartsANewInstanceWithTheScratchArgument() async throws {
        let rig = Rig()
        let center = testCenter(for: rig.workspace)
        let log = recording(center)
        let window = try alloyWindow(rig.workspace)
        try window.testApp.performMenuBarItem(accessibilityIdentifier: "file-new-window")
        #expect(log.arguments == ["--scratch=\(calendarName)"])
        #expect(log.arguments.first.flatMap(ScratchFolder.name(fromArgument:)) != nil)
    }

    @Test func twoNewWindowsInARowGetTwoFolders() async throws {
        let rig = Rig()
        let center = testCenter(for: rig.workspace)
        let log = recording(center)
        #expect(center.registry.run(id: "window.new"))
        #expect(center.registry.run(id: "window.new"))
        #expect(log.arguments.count == 2 && log.arguments[0] != log.arguments[1], "\(log.arguments)")
    }

    @Test func aFolderThatIsOnDiskIsSkipped() async throws {
        let rig = Rig()
        let center = testCenter(for: rig.workspace)
        let log = recording(center, taken: [calendarName])
        #expect(center.registry.run(id: "window.new"))
        #expect(log.arguments.first?.hasSuffix("-2") == true, "\(log.arguments)")
    }

    @Test func theChooserHasNoNewWindowYet() async throws {
        // A plain launch with no project still shows the chooser, whose menu has only the commands that need no project.
        let model = LauncherModel()
        let center = testCenter(for: model)
        let log = recording(center)
        #expect(center.registry.command(id: "window.new")?.isEnabled() == false)
        #expect(!center.registry.run(id: "window.new"))
        #expect(log.arguments.isEmpty)
    }

    // MARK: The scratch window

    /// A scratch workspace as the entry point makes it: a folder that is not on disk, scripted agents.
    private func scratchRig() -> (workspace: Workspace, root: URL, bag: TransportBag, cleanup: () -> Void) {
        let support = TempFiles.url("alloy-scratch-ui").resolvingSymlinksInPath()
        let root = ScratchFolder.directory(appSupport: support).appendingPathComponent("Untitled-2026-12-05-1", isDirectory: true)
        let bag = TransportBag()
        let workspace = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(), host: LocalHost(),
                                  locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in bag.make() })
        workspace.enterScratchMode()
        return (workspace, root, bag, { try? FileManager.default.removeItem(at: support) })
    }

    @Test func aScratchWindowIsChatReadyWithTheHintsAndNoFolder() async throws {
        let (workspace, root, bag, cleanup) = scratchRig()
        defer { cleanup() }
        let session = await workspace.openScratchSession()
        let window = try alloyWindow(workspace)
        for _ in 0..<3 { window.tick() }
        #expect(workspace.mode == .chat)
        #expect((try? window.element(identifier: "empty-chat-hints")) != nil)
        #expect(try window.focusedElement?.identifier == "composer")
        let title = try window.element(identifier: "title-project")
        #expect((title.value ?? title.label) == "Untitled")
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(bag.isEmpty)
        #expect(workspace.selectedSessionID == session.id)
    }

    @Test func typingThePromptWorksAtOnceAndMakesTheFolder() async throws {
        let (workspace, root, bag, cleanup) = scratchRig()
        defer { cleanup() }
        _ = await workspace.openScratchSession()
        let window = try alloyWindow(workspace)
        try window.typeText("hello", into: window.element(identifier: "composer"))
        window.typeKey(.return, modifierFlags: .primary)
        try await window.runUntil { FileManager.default.fileExists(atPath: root.path) && !bag.isEmpty }
        try await window.runUntil { (try? window.element(identifier: "empty-chat-hints")) == nil }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path))
    }

    // MARK: ⌘O

    /// A launcher over `workspace` wired as the entry point wires it: the real resolver, and Rig-backed dormant workspaces.
    private func launcher(_ workspace: Workspace, made: MultiRepoOpenTests.Made) -> LauncherModel {
        let model = LauncherModel(workspace: workspace)
        model.resolveProject = { argument in
            ProjectChoice.resolveDetailed(arguments: [argument], settings: AlloySettings(),
                                          isDirectory: { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &d) && d.boolValue },
                                          home: NSHomeDirectory(), cwd: "/", resolveSymlinks: ProjectChoice.systemResolver,
                                          fileExists: { FileManager.default.fileExists(atPath: $0) })
        }
        model.makeDormantWorkspace = { url in
            let rig = Rig()
            made.rigs.append(rig)
            made.roots.append(url.path)
            return rig.freshWorkspace(root: url)
        }
        model.startServices = { _ in }
        return model
    }

    private func folder(_ prefix: String, git: Bool = false) throws -> URL {
        let url = TempFiles.url(prefix, resolveSymlinks: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if git { try FileManager.default.createDirectory(at: url.appendingPathComponent(".git"), withIntermediateDirectories: true) }
        return url
    }

    /// File > Open… with `picked`: runs the command and waits (bounded) until the launcher has settled on `repoCount` repos.
    private func open(_ picked: [URL], in model: LauncherModel, expecting repoCount: Int) async throws -> (newWindows: [String], outside: [URL]) {
        let center = testCenter(for: model)
        var newWindows: [String] = [], outside: [URL] = []
        center.chooseFiles = { _ in picked }
        center.startNewInstance = { newWindows.append($0) }
        center.openOutsideProject = { outside.append($0) }
        var shown = 0
        model.onRepoSetChanged = { shown += 1 }
        #expect(center.registry.run(id: "file.open"))
        // The open ends in `show`, which reports the changed set once everything has been restored.
        for _ in 0..<200_000 where shown == 0 { await Task.yield() }
        #expect(shown == 1 && model.repos.count == repoCount)
        return (newWindows, outside)
    }

    private func stop(_ model: LauncherModel) async {
        for repo in model.repos where repo.isLive { await repo.workspace.stopAll() }
    }

    @Test func openBeforeTheFirstPromptReplacesTheScratchWindowInPlace() async throws {
        let (workspace, _, _, cleanup) = scratchRig()
        defer { cleanup() }
        _ = await workspace.openScratchSession()
        let model = launcher(workspace, made: MultiRepoOpenTests.Made())
        let picked = try folder("alloy-newwin-proj")
        let result = try await open([picked], in: model, expecting: 1)
        #expect(model.repos.count == 1 && model.workspace?.isScratch == false)
        #expect(model.workspace?.projectRoot.path == picked.path)
        #expect(result.newWindows.isEmpty && result.outside.isEmpty)
        await stop(model)
    }

    @Test func openAfterThePromptAddsTheFolderAndKeepsTheScratchWork() async throws {
        let (workspace, _, _, cleanup) = scratchRig()
        defer { cleanup() }
        let session = await workspace.openScratchSession()
        await workspace.send("hello", to: session.id)
        #expect(workspace.hasScratchConversation)
        let model = launcher(workspace, made: MultiRepoOpenTests.Made())
        let picked = try folder("alloy-newwin-proj")
        let result = try await open([picked], in: model, expecting: 2)
        #expect(model.repos.map(\.workspace).first === workspace, "the Untitled repo stays in the window")
        #expect(model.workspace?.projectRoot.path == picked.path)
        #expect(result.newWindows.isEmpty && result.outside.isEmpty, "no new window starts any more")
        await stop(model)
    }

    @Test func aPlainProjectWindowAddsAnOutsideFolderToItself() async throws {
        let rig = Rig()
        let model = launcher(rig.workspace, made: MultiRepoOpenTests.Made())
        let picked = try folder("alloy-newwin-proj")
        let result = try await open([picked], in: model, expecting: 2)
        #expect(model.repos.count == 2 && model.workspace?.projectRoot.path == picked.path)
        #expect(result.newWindows.isEmpty && result.outside.isEmpty)
        await stop(model)
    }

    @Test func oneFilePickedInAnUnusedScratchWindowSwitchesInPlaceToItsProject() async throws {
        let (workspace, _, _, cleanup) = scratchRig()
        defer { cleanup() }
        _ = await workspace.openScratchSession()
        let model = launcher(workspace, made: MultiRepoOpenTests.Made())
        let project = try folder("alloy-newwin-file", git: true)
        try "x\n".write(to: project.appendingPathComponent("one.txt"), atomically: true, encoding: .utf8)
        let result = try await open([project.appendingPathComponent("one.txt")], in: model, expecting: 1)
        #expect(model.workspace?.projectRoot.path == project.path && model.workspace?.isScratch == false)
        #expect(model.workspace?.tabs == ["one.txt"])
        #expect(result.newWindows.isEmpty && result.outside.isEmpty)
        await stop(model)
    }

    @Test func severalItemsInAnUnusedScratchWindowReplaceItWithTheFirstAndAddTheRestShowingTheLast() async throws {
        let (workspace, _, _, cleanup) = scratchRig()
        defer { cleanup() }
        _ = await workspace.openScratchSession()
        let made = MultiRepoOpenTests.Made()
        let model = launcher(workspace, made: made)
        let (a, b) = (try folder("alloy-newwin-a"), try folder("alloy-newwin-b"))
        let result = try await open([a, b], in: model, expecting: 2)
        #expect(model.repos.map { $0.workspace.projectRoot.path } == [a.path, b.path])
        #expect(model.workspace?.projectRoot.path == b.path)
        #expect(model.repos.allSatisfy { !$0.workspace.isScratch } && model.repos.allSatisfy(\.isLive))
        #expect(result.newWindows.isEmpty && result.outside.isEmpty)
        await stop(model)
    }

    // MARK: Swapping the window's workspace

    @Test func swappingTheWorkspaceGivesTheNewOneItsOwnTerminalAndSplitStores() async throws {
        let (scratch, _, _, cleanup) = scratchRig()
        defer { cleanup() }
        _ = await scratch.openScratchSession()
        let model = LauncherModel(workspace: scratch)
        let center = testCenter(for: model)
        let window = try TestWindow(size: Size(width: Pixels(1200), height: Pixels(800))) {
            launcherRoot(model: model, center: center)
        }
        window.installAlloyMenu(model: model, center: center)
        for _ in 0..<3 { window.tick() }
        weak var oldOwner = scratch.terminalHooksOwner
        #expect(oldOwner != nil)
        let rig = Rig()
        #expect(model.replaceScratch(with: rig.workspace))
        for _ in 0..<5 { window.tick(); await Task.yield() }
        #expect(model.workspace === rig.workspace)
        #expect(rig.workspace.terminalHooksOwner != nil)
        #expect(rig.workspace.terminalHooksOwner !== oldOwner)
        #expect(scratch.terminalHooksOwner == nil)
        #expect(oldOwner == nil)
    }

    @Test func aScratchWindowWithAConversationIsNeverReplaced() async throws {
        let (scratch, _, _, cleanup) = scratchRig()
        defer { cleanup() }
        let session = await scratch.openScratchSession()
        let model = LauncherModel(workspace: scratch)
        let rig = Rig()
        // The decision said "unused"; a prompt lands before the swap.
        await scratch.send("hello", to: session.id)
        #expect(!model.replaceScratch(with: rig.workspace))
        #expect(model.workspace === scratch)
        #expect(!scratch.isShuttingDown)
    }

    @Test func aPromptWhoseFolderCouldNotBeMadeIsNotThrownAwayEither() async throws {
        let support = TempFiles.url("alloy-scratch-fail").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: support) }
        // The scratch directory's parent is a file, so no folder can be made.
        let blocker = ScratchFolder.directory(appSupport: support).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: blocker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: blocker)
        let root = ScratchFolder.directory(appSupport: support).appendingPathComponent("Untitled-2026-12-05-1", isDirectory: true)
        let bag = TransportBag()
        let scratch = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(), host: LocalHost(),
                                locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: { _ in bag.make() })
        scratch.enterScratchMode()
        let session = await scratch.openScratchSession()
        await scratch.send("hello", to: session.id)
        #expect(!scratch.scratchFolderCreated)
        let model = LauncherModel(workspace: scratch)
        #expect(!model.replaceScratch(with: Rig().workspace))
        #expect(model.workspace === scratch)
    }

    @Test func anUnusedScratchWindowIsReplacedAndStopped() async throws {
        let (scratch, _, _, cleanup) = scratchRig()
        defer { cleanup() }
        _ = await scratch.openScratchSession()
        let model = LauncherModel(workspace: scratch)
        let rig = Rig()
        #expect(model.replaceScratch(with: rig.workspace))
        #expect(model.workspace === rig.workspace)
        for _ in 0..<200 where !scratch.isShuttingDown { await Task.yield(); try await Task.sleep(for: .milliseconds(5)) }
        #expect(scratch.isShuttingDown)
    }

    @Test func theChooserTakesAWorkspaceAndAProjectWindowIsNeverReplaced() async throws {
        let model = LauncherModel()
        let a = Rig(), b = Rig()
        #expect(model.replaceScratch(with: a.workspace))
        #expect(!model.replaceScratch(with: b.workspace))
        #expect(model.workspace === a.workspace)
    }

    // MARK: Without a data folder

    @Test func withoutAScratchDirectoryNewWindowIsUnavailable() async throws {
        let rig = Rig()
        let center = testCenter(for: rig.workspace)
        let log = recording(center)
        center.scratchDirectory = nil
        #expect(center.registry.command(id: "window.new")?.isEnabled() == false)
        #expect(!center.registry.run(id: "window.new"))
        #expect(log.arguments.isEmpty)
    }

    @Test func theNewInstanceKeepsTheDataFolderOverrideOnly() {
        #expect(NewInstanceEnvironment.forwarded(["ALLOY_DATA_DIR": "/home/me/data", "HOME": "/home/me", "PATH": "/bin"])
                == ["ALLOY_DATA_DIR": "/home/me/data"])
        #expect(NewInstanceEnvironment.forwarded(["ALLOY_DATA_DIR": "", "HOME": "/home/me"]).isEmpty)
        #expect(NewInstanceEnvironment.forwarded([:]).isEmpty)
    }

    // MARK: Recents

    @Test func recentsListsAUsedScratchFolderByDate() {
        let scratch = RecentProject(local: "/home/me/data/Alloy/Scratch/Untitled-2026-12-05-2")
        let project = RecentProject(local: "/home/me/code/app")
        #expect(ChooseProjectView.title(of: scratch) == "Untitled (2026-12-05)")
        #expect(ChooseProjectView.title(of: project) == "app")
        var settings = AlloySettings()
        settings.recordRecent(scratch)
        #expect(settings.recentProjects.map(ChooseProjectView.title(of:)) == ["Untitled (2026-12-05)"])
    }
}
