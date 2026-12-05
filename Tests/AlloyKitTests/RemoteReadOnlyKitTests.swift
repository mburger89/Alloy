@testable import AlloyCore
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import Testing

/// The AlloyKit write paths of a remote window that another Mac took over: a plugin's `project/write` and the Git tab's
/// untracked-file delete are refused with the reason, and no write reaches the host.
@MainActor @Suite struct RemoteReadOnlyKitTests {
    @MainActor final class RemoteRig {
        let script = LinkScript()
        let rig: Rig
        init() {
            let (inner, v, r) = TranslatingHost.make()
            rig = Rig(remote: (ScriptedHost(base: inner, script: script), v, r))
        }
        func takeOver() {
            script.mode = .takenOver("studio")
            rig.workspace.setRemoteAvailability(.takenOver(by: "studio"))
        }
    }

    @Test func pluginWriteIsRefusedWhileTakenOver() async throws {
        let remote = RemoteRig()
        try writeFile(remote.rig.realRoot, "a.txt", "one\n")
        let plugins = PluginRig(rig: remote.rig)
        remote.takeOver()
        let result = await plugins.coordinator.projectWrite(.object(["path": .string("a.txt"), "text": .string("two\n")]))
        guard case .failure(let error) = result else { Issue.record("write was not refused"); return }
        #expect(error.data?["reason"]?.stringValue == PluginWriteRefusal.readOnly.rawValue)
        #expect(remote.script.writes.isEmpty)
        #expect((try? String(contentsOf: remote.rig.realRoot.appendingPathComponent("a.txt"), encoding: .utf8)) == "one\n")
    }

    @Test func untrackedDiscardIsRefusedWhileTakenOver() async throws {
        let remote = RemoteRig()
        try writeFile(remote.rig.realRoot, "u.txt", "scratch\n")
        let coordinator = GitCoordinator.install(on: remote.rig.workspace)
        #expect(coordinator.service.hasWriteGate)
        remote.takeOver()
        coordinator.sidebar.pendingDiscard = GitPendingDiscard(path: "u.txt", untracked: true)
        coordinator.confirmDiscard()
        await remote.rig.workspace.settle()
        #expect(coordinator.panel.lastError == "This project is open on studio")
        #expect(remote.script.writes.isEmpty)
        #expect(FileManager.default.fileExists(atPath: remote.rig.realRoot.appendingPathComponent("u.txt").path))
        await remote.rig.workspace.stopAll()
    }
}
