import AlloyCore
import Foundation
import Testing

@Suite struct ScratchFolderTests {
    private let dir = URL(fileURLWithPath: "/home/me/data/Alloy/Scratch", isDirectory: true)
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }
    private let day = Date(timeIntervalSince1970: 1_796_428_800)   // 2026-12-05 00:00 UTC

    @Test func nameCarriesTheDateAndCounter() {
        #expect(ScratchFolder.name(date: day, number: 1, calendar: calendar) == "Untitled-2026-12-05-1")
        #expect(ScratchFolder.name(date: day, number: 12, calendar: calendar) == "Untitled-2026-12-05-12")
    }

    @Test func nextTakesTheLowestFreeNumber() {
        var reserved: Set<String> = []
        let taken: Set<String> = ["Untitled-2026-12-05-1", "Untitled-2026-12-05-2"]
        let name = ScratchFolder.next(in: dir, date: day, calendar: calendar, reserved: &reserved,
                                      exists: { taken.contains($0.lastPathComponent) })
        #expect(name == "Untitled-2026-12-05-3")
        #expect(reserved == [name])
    }

    @Test func reservedNamesAreSkippedSoTwoOpenWindowsNeverShareAFolder() {
        var reserved: Set<String> = []
        let first = ScratchFolder.next(in: dir, date: day, calendar: calendar, reserved: &reserved, exists: { _ in false })
        let second = ScratchFolder.next(in: dir, date: day, calendar: calendar, reserved: &reserved, exists: { _ in false })
        #expect(first == "Untitled-2026-12-05-1")
        #expect(second == "Untitled-2026-12-05-2")
    }

    @Test func argumentRoundTripsAndRejectsEverythingElse() {
        let name = "Untitled-2026-12-05-3"
        #expect(ScratchFolder.argument(name: name) == "--scratch=Untitled-2026-12-05-3")
        #expect(ScratchFolder.name(fromArgument: "--scratch=\(name)") == name)
        for bad in ["--scratch=", "--scratch=../x", "--scratch=Untitled-2026-12-05-1/..", "--scratch=Other-2026-12-05-1",
                    "--scratch=Untitled-2026-12-5-1", "/home/me/proj", "--scratch"] {
            #expect(ScratchFolder.name(fromArgument: bad) == nil, "\(bad)")
        }
    }

    @Test func recentsTitleNamesAUsedScratchFolderByDate() {
        #expect(ScratchFolder.displayTitle(forFolderName: "Untitled-2026-12-05-2") == "Untitled (2026-12-05)")
        #expect(ScratchFolder.displayTitle(forFolderName: "app") == nil)
        #expect(ScratchFolder.displayTitle(forFolderName: "Untitled") == nil)
    }

    @Test func successorBumpsTheCounterKeepingTheDate() {
        #expect(ScratchFolder.successor(of: "Untitled-2026-12-05-1") == "Untitled-2026-12-05-2")
        #expect(ScratchFolder.successor(of: "Untitled-2026-12-05-9") == "Untitled-2026-12-05-10")
        #expect(ScratchFolder.successor(of: "app") == nil)
    }

    @Test func aNameWhoseFolderOrProjectStoreExistsIsTaken() {
        let support = URL(fileURLWithPath: "/home/me/data", isDirectory: true)
        let folder = ScratchFolder.directory(appSupport: support).appendingPathComponent("Untitled-2026-12-05-1", isDirectory: true)
        let store = ScratchFolder.sessionsFile(of: folder, appSupport: support)
        #expect(!ScratchFolder.isTaken(folder, appSupport: support, exists: { _ in false }))
        #expect(ScratchFolder.isTaken(folder, appSupport: support, exists: { $0 == folder }))
        #expect(ScratchFolder.isTaken(folder, appSupport: support, exists: { $0 == store }))
        #expect(store.lastPathComponent == "sessions.json")
    }

    @Test func directoryIsUnderTheDataDirectory() {
        let support = URL(fileURLWithPath: "/home/me/data", isDirectory: true)
        #expect(ScratchFolder.directory(appSupport: support).path == "/home/me/data/Alloy/Scratch")
    }
}

@Suite struct ScratchLaunchArgumentTests {
    @Test func scratchArgumentChoosesTheScratchRootAndNeverTheLastProject() {
        let scratch = URL(fileURLWithPath: "/home/me/data/Alloy/Scratch", isDirectory: true)
        let settings = AlloySettings(lastProjectPath: "/work/proj")
        let result = ProjectChoice.resolveDetailed(
            arguments: ["--scratch=Untitled-2026-12-05-1"], settings: settings, isDirectory: { _ in true }, home: "/home/me",
            cwd: "/work", resolveSymlinks: { $0 }, fileExists: { _ in true }, scratchDirectory: scratch)
        #expect(result.choice == .scratch(root: scratch.appendingPathComponent("Untitled-2026-12-05-1", isDirectory: true)))
    }

    @Test func malformedScratchArgumentAsksTheUser() {
        let scratch = URL(fileURLWithPath: "/home/me/data/Alloy/Scratch", isDirectory: true)
        let result = ProjectChoice.resolveDetailed(
            arguments: ["--scratch=../evil"], settings: AlloySettings(lastProjectPath: "/work/proj"), isDirectory: { _ in true },
            home: "/home/me", cwd: "/work", resolveSymlinks: { $0 }, fileExists: { _ in true }, scratchDirectory: scratch)
        #expect(result.choice == .askUser)
    }

    @Test func noArgumentStillReopensTheLastProjectOrAsks() {
        let settings = AlloySettings(lastProjectPath: nil)
        let result = ProjectChoice.resolveDetailed(
            arguments: [], settings: settings, isDirectory: { _ in true }, home: "/home/me", cwd: "/work",
            resolveSymlinks: { $0 }, fileExists: { _ in true })
        #expect(result.choice == .askUser)
    }
}

@Suite struct EmptyChatIntroTests {
    @Test func theListIsTheTwelveAgentNeutralLinesInOrder() {
        #expect(EmptyChatIntro.lines == [
            "Let's build something amazing.", "Ready for your next big idea.", "What are we making today?",
            "Fresh session, blank slate.", "Describe it, and let's build it.", "Where should we start?",
            "Small fix or big feature, let's go.", "Let's ship something today.", "Bring the idea. We'll build it together.",
            "What's on your mind?", "Let's turn that idea into code.", "Got a bug to squash? Let's hunt it down.",
        ])
    }

    @Test func theLineIsStablePerSessionID() {
        let id = UUID(uuidString: "5B1F7C3E-0A64-4C1B-9E55-2D3A8F6B7C10")!
        let first = EmptyChatIntro.line(for: id), again = EmptyChatIntro.line(for: UUID(uuidString: id.uuidString)!)
        #expect(first == again)
        #expect(EmptyChatIntro.lines.contains(first))
    }

    @Test func differentSessionsCanGetDifferentLines() {
        let lines = Set((0..<64).map { _ in EmptyChatIntro.line(for: UUID()) })
        #expect(lines.count > 1)
    }

    @Test func theIndexIsDerivedFromTheIDBytesNotFromAnyPerProcessSeed() {
        // Fixed ids pin the mapping, so a relaunch shows the same line for the same session.
        let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let one = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
        #expect(EmptyChatIntro.index(for: zero) == EmptyChatIntro.index(for: UUID(uuidString: zero.uuidString)!))
        #expect(EmptyChatIntro.index(for: zero) != EmptyChatIntro.index(for: one))
    }
}

@Suite struct KeyChordGlyphTests {
    @Test func macGlyphsInSystemOrder() {
        #expect(KeyChord(modifiers: [.cmd, .shift], key: .character("n")).glyphs == "⇧⌘N")
        #expect(KeyChord(modifiers: [.alt, .cmd], key: .character("n")).glyphs == "⌥⌘N")
        #expect(KeyChord(modifiers: [.ctrl, .cmd], key: .character("k")).glyphs == "⌃⌘K")
        #expect(KeyChord(modifiers: .primary, key: .character("o")).glyphs == "⌘O")
        #expect(KeyChord(modifiers: .cmd, key: .character(",")).glyphs == "⌘,")
    }
}

/// The claim a scratch process takes on its name before it builds anything: a lock file held for the life of the process.
@Suite(.serialized) final class ScratchClaimTests {
    private var dirs: [URL] = []
    deinit { dirs.forEach { try? FileManager.default.removeItem(at: $0) } }
    private func support() -> URL {
        let u = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("alloy-claim-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        dirs.append(u)
        return u
    }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private let first = "Untitled-2026-12-05-1"

    @Test func freeNameIsClaimedAndAHeldLockMakesTheNextProcessTakeTheSuccessor() throws {
        let support = support(), dir = ScratchFolder.directory(appSupport: support)
        let a = try #require(ScratchFolder.claim(startingAt: first, directory: dir, appSupport: support, exists: exists))
        let b = try #require(ScratchFolder.claim(startingAt: first, directory: dir, appSupport: support, exists: exists))
        #expect(a.name == first && b.name == "Untitled-2026-12-05-2")
        #expect(ScratchFolder.isLocked(dir.appendingPathComponent(first, isDirectory: true)))
        #expect(ScratchFolder.isLocked(dir.appendingPathComponent(b.name, isDirectory: true)))
        a.finish(folderCreated: false); b.finish(folderCreated: false)
    }

    @Test func anExistingFolderOrStoreWithSessionsPicksTheSuccessorAtClaimTime() throws {
        let support = support(), dir = ScratchFolder.directory(appSupport: support)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(first, isDirectory: true), withIntermediateDirectories: true)
        let second = dir.appendingPathComponent("Untitled-2026-12-05-2", isDirectory: true)
        let store = ScratchFolder.sessionsFile(of: second, appSupport: support)
        try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: store)
        let claim = try #require(ScratchFolder.claim(startingAt: first, directory: dir, appSupport: support, exists: exists))
        #expect(claim.name == "Untitled-2026-12-05-3")
        claim.finish(folderCreated: false)
    }

    @Test func theLockGoesWithTheProcessAndItsFileOnlyIfNoFolderWasMade() throws {
        let support = support(), dir = ScratchFolder.directory(appSupport: support)
        let unused = try #require(ScratchFolder.claim(startingAt: first, directory: dir, appSupport: support, exists: exists))
        let lock = unused.lockFile
        #expect(exists(lock))
        unused.finish(folderCreated: false)
        #expect(!exists(lock))
        #expect(!ScratchFolder.isLocked(dir.appendingPathComponent(first, isDirectory: true)))
        let used = try #require(ScratchFolder.claim(startingAt: first, directory: dir, appSupport: support, exists: exists))
        used.finish(folderCreated: true)
        #expect(exists(used.lockFile))
        #expect(!ScratchFolder.isLocked(dir.appendingPathComponent(first, isDirectory: true)))
    }

    @Test func anUnusedClaimLeavesNoEmptyLocksOrScratchDirectoryButASiblingKeepsThem() throws {
        let support = support(), dir = ScratchFolder.directory(appSupport: support)
        let only = try #require(ScratchFolder.claim(startingAt: first, directory: dir, appSupport: support, exists: exists))
        only.finish(folderCreated: false)
        #expect(!exists(dir.appendingPathComponent(".locks")))
        #expect(!exists(dir))
        let a = try #require(ScratchFolder.claim(startingAt: first, directory: dir, appSupport: support, exists: exists))
        let b = try #require(ScratchFolder.claim(startingAt: first, directory: dir, appSupport: support, exists: exists))
        a.finish(folderCreated: false)
        #expect(exists(b.lockFile) && exists(dir))
        b.finish(folderCreated: false)
        #expect(!exists(dir))
    }
}
