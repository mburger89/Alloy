import AlloyCore
import AlloyLSP
@testable import AlloyKit
import AlloyTestSupport
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The file panel's header in a narrow panel keeps each label on one line (truncating) instead of wrapping mid-word.
@MainActor
@Suite struct FilePanelHeaderWrapTests {
    @Test func narrowHeaderKeepsLabelsOnOneLine() throws {
        let rig = Rig()
        let path = "Sources/ForecastFeature/Views/ForecastDetailSummary.swift"
        let coordinator = LSPCoordinator.install(on: rig.workspace, builtIn: [],
                                                 locator: ServerLocator(loginPATH: { nil }, xcrunFind: { _ in nil }),
                                                 launcher: ServerLauncher { _, _, _ in throw CocoaError(.fileNoSuchFile) })
        coordinator.status.set(path: path, name: "sourcekit-lsp", state: .ready)
        let workspace = rig.workspace
        let window = try TestWindow(size: Size(width: Pixels(440), height: Pixels(120))) {
            VStack(alignment: .leading, spacing: 0) {
                FilePanelHeader(workspace: workspace, path: path, document: nil, view: nil)
            }
        }
        window.tick()
        window.tick()
        let pathFrame = try window.element(identifier: "file-panel-path").frame
        let statusFrame = try window.element(identifier: "file-panel-lsp-status").frame
        // One line of 12 pt / 11 pt text is well under two lines' height.
        #expect(pathFrame.size.height.value < 20, "path wrapped: \(pathFrame)")
        #expect(statusFrame.size.height.value < 18, "status wrapped: \(statusFrame)")
        // The path outranks the status (the status gives up space first), and neither runs past the header.
        #expect(statusFrame.maxX.value <= 440 && pathFrame.maxX.value <= statusFrame.minX.value)
        #expect(pathFrame.size.width.value > 100)
    }

    /// At 220 pt (compact) the path stays on one line and the status is dropped.
    @Test func veryNarrowHeaderKeepsThePathOnOneLine() throws {
        let rig = Rig()
        let path = "Sources/ForecastFeature/Views/ForecastDetailSummary.swift"
        let coordinator = LSPCoordinator.install(on: rig.workspace, builtIn: [],
                                                 locator: ServerLocator(loginPATH: { nil }, xcrunFind: { _ in nil }),
                                                 launcher: ServerLauncher { _, _, _ in throw CocoaError(.fileNoSuchFile) })
        coordinator.status.set(path: path, name: "sourcekit-lsp", state: .ready)
        let workspace = rig.workspace
        let window = try TestWindow(size: Size(width: Pixels(220), height: Pixels(120))) {
            VStack(alignment: .leading, spacing: 0) {
                FilePanelHeader(workspace: workspace, path: path, document: nil, view: nil)
            }
        }
        for _ in 0..<3 { window.tick() }
        let pathFrame = try window.element(identifier: "file-panel-path").frame
        #expect(pathFrame.size.height.value < 20, "path wrapped: \(pathFrame)")
        #expect((try? window.element(identifier: "file-panel-lsp-status")) == nil, "status kept at 220 pt")
    }

    /// A remote window's language-server reason truncates before the path at every width, not only when compact.
    @Test func remoteReasonNeverSqueezesThePath() async throws {
        let rig = try RemoteWindowRig()
        defer { rig.ssh.shutdown() }
        try await rig.open(windowless: true)
        let workspace = rig.workspace
        #expect(workspace.remoteToolsOff)
        let path = "Sources/ForecastFeature/Views/ForecastDetailSummary.swift"
        for width: Float in [440, 600] {
            let window = try TestWindow(size: Size(width: Pixels(width), height: Pixels(120))) {
                VStack(alignment: .leading, spacing: 0) {
                    FilePanelHeader(workspace: workspace, path: path, document: nil, view: nil)
                }
            }
            for _ in 0..<3 { window.tick() }
            let pathFrame = try window.element(identifier: "file-panel-path").frame
            #expect(pathFrame.size.width.value > 250, "path squeezed at \(width): \(pathFrame)")
        }
        await rig.close()
    }

    /// Chat's right pane (shot 22, about 360 pt): the language-server notice is dropped and the three-way picker
    /// collapses to a menu (one threshold for both), and the path keeps its room. A wider pane keeps both.
    @Test func compactHeaderDropsTheNoticeAndCollapsesThePicker() async throws {
        let (rig, _) = try await editedRig()
        let coordinator = LSPCoordinator.install(on: rig.workspace, builtIn: [],
                                                 locator: ServerLocator(loginPATH: { nil }, xcrunFind: { _ in nil }),
                                                 launcher: ServerLauncher { _, _, _ in throw CocoaError(.fileNoSuchFile) })
        coordinator.status.set(path: "login.swift", name: "Pyright", state: .notInstalled(command: "pyright"))
        rig.workspace.openFilePath = "login.swift"
        let workspace = rig.workspace
        let panel = CodePanelStore(), sessions = SessionUIStore(), quickOpen = QuickOpenModel()
        let window = try TestWindow(size: Size(width: Pixels(360), height: Pixels(600))) {
            VStack(spacing: 0) { FilePanelView(workspace: workspace, store: sessions, panel: panel, quickOpen: quickOpen, themes: nil) }
        }
        try await window.runUntil { (try? window.element(identifier: "code-view")) != nil }
        for _ in 0..<6 { window.tick(); await Task.yield() }
        func pickerLabels() -> [String] {
            guard let picker = try? window.element(identifier: "diff-mode-toggle") else { return [] }
            return descendants(of: picker, in: window).compactMap(\.label)
        }
        #expect((try? window.element(identifier: "file-panel-lsp-status")) == nil, "notice kept in a narrow pane")
        let menu = try window.element(identifier: "diff-mode-toggle")
        #expect(menu.role == .popUpButton && menu.value == "Inline", "picker is not a menu showing Inline: \(menu)")
        #expect(!pickerLabels().contains("Side by side"), "picker still three segments: \(pickerLabels())")
        let pathFrame = try window.element(identifier: "file-panel-path").frame
        window.resize(to: Size(width: Pixels(700), height: Pixels(600)))
        for _ in 0..<6 { window.tick(); await Task.yield() }
        #expect((try? window.element(identifier: "file-panel-lsp-status")) != nil)
        #expect(pickerLabels().contains("Side by side"))
        // The path is whole (not truncated) in the narrow pane: as wide as with all the room.
        let widePath = try window.element(identifier: "file-panel-path").frame
        #expect(pathFrame.size.width.value >= widePath.size.width.value, "path squeezed: \(pathFrame) vs \(widePath)")
    }

    /// A long path outlives a "not installed" notice: the notice truncates first, and it is not a warning.
    @Test func pathOutlivesNotInstalledStatus() throws {
        let rig = Rig()
        let path = "weather/format.py"
        let coordinator = LSPCoordinator.install(on: rig.workspace, builtIn: [],
                                                 locator: ServerLocator(loginPATH: { nil }, xcrunFind: { _ in nil }),
                                                 launcher: ServerLauncher { _, _, _ in throw CocoaError(.fileNoSuchFile) })
        coordinator.status.set(path: path, name: "Pyright", state: .notInstalled(command: "pyright"))
        let workspace = rig.workspace
        let window = try TestWindow(size: Size(width: Pixels(180), height: Pixels(120))) {
            VStack(alignment: .leading, spacing: 0) {
                FilePanelHeader(workspace: workspace, path: path, document: nil, view: nil)
            }
        }
        window.tick()
        window.tick()
        let pathFrame = try window.element(identifier: "file-panel-path").frame
        #expect(pathFrame.size.width.value > 80, "path squeezed: \(pathFrame)")
        #expect(!ServerStatusLabel.isProblem(.notInstalled(command: "pyright")))
        #expect(ServerStatusLabel.isProblem(.failed(reason: "boom")))
    }
}
