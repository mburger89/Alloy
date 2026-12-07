import AlloyTestSupport
import Foundation
import Testing
@testable import AlloyCore

/// Opening a project with no open session gives one ready to type into: dormant, nothing spawned until the first prompt.
@Suite(.serialized) final class AutoSessionTests {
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
        let u = TempFiles.url("alloy-autosession")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        let r = u.resolvingSymlinksInPath()
        dirs.append(r)
        return r
    }


    @MainActor
    private func workspace(_ launches: Launches, root: URL, support: URL, home: URL) -> Workspace {
        Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(),
                  locate: { _ in URL(fileURLWithPath: "/fake/claude") },
                  makeTransport: launches.factory, home: home)
    }

    /// A real (temp) project folder, so the session store has a place.
    private func project() -> (root: URL, support: URL, home: URL) { (tempDir(), tempDir(), tempDir()) }

    @Test @MainActor func aProjectWithNoRecordsOpensWithOneDormantSelectedSession() async throws {
        let (root, support, home) = project()
        let launches = Launches()
        let ws = workspace(launches, root: root, support: support, home: home)
        await ws.restore()
        let s = try #require(ws.sessions.first)
        #expect(ws.sessions.count == 1)
        #expect(s.name == "Session 1")
        #expect(ws.selectedSessionID == s.id)
        #expect(ws.composerFocusRequest == s.id)
        #expect(s.status == .dormant)
        #expect(s.isTranscriptEmpty)
        #expect(launches.all.isEmpty)
        await ws.stopAll()
    }

    @Test @MainActor func aProjectWithOpenRecordsGetsNoExtraSession() async throws {
        let (root, support, home) = project()
        let first = workspace(Launches(), root: root, support: support, home: home)
        let made = await first.newSession(name: "Work")
        await first.stopAll()
        let ws = workspace(Launches(), root: root, support: support, home: home)
        await ws.restore()
        #expect(ws.sessions.map(\.id) == [made.id])
        await ws.stopAll()
    }

    @Test @MainActor func aProjectWhoseRecordsAreAllClosedGetsOne() async throws {
        let (root, support, home) = project()
        let first = workspace(Launches(), root: root, support: support, home: home)
        let made = await first.newSession(name: "Old")
        await first.closeSession(made.id)
        await first.stopAll()
        let launches = Launches()
        let ws = workspace(launches, root: root, support: support, home: home)
        await ws.restore()
        #expect(ws.sessions.count == 1)
        #expect(ws.sessions.first?.id != made.id)
        #expect(ws.sessions.first?.status == .dormant)
        #expect(ws.closedSessions.map(\.id) == [made.id])
        #expect(launches.all.isEmpty)
        await ws.stopAll()
    }

    @Test @MainActor func aScratchWorkspaceEndsWithExactlyOneSession() async throws {
        let support = tempDir()
        let root = ScratchFolder.directory(appSupport: support).appendingPathComponent("Untitled-2026-12-05-1", isDirectory: true)
        let launches = Launches()
        let ws = workspace(launches, root: root, support: support, home: tempDir())
        ws.enterScratchMode()
        await ws.restore()
        #expect(ws.sessions.count == 1)
        #expect(ws.sessions.first?.status == .dormant)
        #expect(ws.composerFocusRequest == ws.sessions.first?.id)
        #expect(launches.all.isEmpty)
        await ws.stopAll()
    }

    @Test @MainActor func theFirstSendLaunchesFresh() async throws {
        let (root, support, home) = project()
        let launches = Launches()
        let ws = workspace(launches, root: root, support: support, home: home)
        await ws.restore()
        let s = try #require(ws.sessions.first)
        await ws.send("hello", to: s.id)
        await waitUntil("launched") { launches.all.count == 1 }
        #expect(launches.all.first?.resume == false)
        await ws.stopAll()
    }

    @Test @MainActor func aNeverPromptedSessionRestoredLaterLaunchesFresh() async throws {
        let (root, support, home) = project()
        let first = workspace(Launches(), root: root, support: support, home: home)
        await first.restore()
        let id = try #require(first.sessions.first).id
        await first.stopAll()
        let launches = Launches()
        let ws = workspace(launches, root: root, support: support, home: home)
        await ws.restore()
        #expect(ws.sessions.map(\.id) == [id])
        #expect(ws.sessions.first?.status == .dormant)
        #expect(launches.all.isEmpty)
        await ws.send("hello", to: id)
        await waitUntil("launched") { launches.all.count == 1 }
        #expect(launches.all.first?.resume == false)
        await ws.stopAll()
    }

    @Test @MainActor func closingTheOnlySessionDoesNotMakeANewOne() async throws {
        let (root, support, home) = project()
        let ws = workspace(Launches(), root: root, support: support, home: home)
        await ws.restore()
        let id = try #require(ws.sessions.first).id
        await ws.closeSession(id)
        #expect(ws.sessions.isEmpty)
        #expect(ws.selectedSessionID == nil)
        await ws.stopAll()
    }

    @Test @MainActor func aSessionAttachedByTheRemoteHookGetsNoExtraSession() async throws {
        let (root, support, home) = project()
        let ws = workspace(Launches(), root: root, support: support, home: home)
        ws.remoteAfterRestore = { [weak ws] in _ = await ws?.newSession(name: "On the server") }
        await ws.restore()
        #expect(ws.sessions.map(\.name) == ["On the server"])
        await ws.stopAll()
    }

    // MARK: Focus at open

    private final class Transports: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [ScriptedTransport] = []
        var all: [ScriptedTransport] { lock.withLock { made } }
        var factory: TransportFactory { { [self] _ in let t = ScriptedTransport(); lock.withLock { made.append(t) }; return t } }
    }

    @Test @MainActor func aRestoredNeverPromptedSelectedSessionTakesFocusAtOpen() async throws {
        let (root, support, home) = project()
        let first = workspace(Launches(), root: root, support: support, home: home)
        await first.restore()
        let id = try #require(first.sessions.first).id
        await first.stopAll()
        let ws = workspace(Launches(), root: root, support: support, home: home)
        await ws.restore()
        #expect(ws.sessions.map(\.id) == [id])
        #expect(ws.selectedSessionID == id)
        #expect(ws.composerFocusRequest == id)
        await ws.stopAll()
    }

    @Test @MainActor func aRestoredSessionWithHistoryDoesNotTakeFocusAtOpen() async throws {
        // Restored sessions never asked for focus before this change; one with a conversation still does not.
        let (root, support, home) = project()
        let bag = Transports()
        let first = Workspace(projectRoot: root, appSupport: support, settings: AlloySettings(),
                              locate: { _ in URL(fileURLWithPath: "/fake/claude") }, makeTransport: bag.factory, home: home)
        let s = await first.newSession(name: "Talked")
        await bag.all[0].emit(.result(TurnResult(subtype: "success", isError: false, costUSD: 0, inputTokens: 0,
                                                 outputTokens: 0, sessionID: "s", terminalReason: nil)))
        await waitUntil("turn") { s.hasTurn && s.hasConversation }
        await first.settle()
        await first.stopAll()
        let ws = workspace(Launches(), root: root, support: support, home: home)
        await ws.restore()
        #expect(ws.sessions.map(\.id) == [s.id])
        #expect(ws.sessions.first?.hasTurn == true)
        #expect(ws.composerFocusRequest == nil)
        await ws.stopAll()
    }
}
