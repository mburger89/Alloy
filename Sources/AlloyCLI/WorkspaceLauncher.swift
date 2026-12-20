import AppKit
import AlloyCLIProtocol

struct WorkspaceLauncher: CLIAppLauncher {
    let appURL: URL
    let bundleID: String

    var runningInstancePIDs: [Int32] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier)
    }

    func launch(environment: [String: String], newInstance: Bool) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.environment = environment
        configuration.activates = true
        configuration.createsNewApplicationInstance = newInstance
        _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
    }

    func activate(pid: Int32) async {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, !app.isActive else { return }
        app.activate()
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(25))
            if app.isActive || app.isTerminated { return }
        }
        // Still behind: have LaunchServices activate that very process's bundle (it may be another copy than ours), never a new one.
        guard let bundleURL = app.bundleURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration)
    }
}
