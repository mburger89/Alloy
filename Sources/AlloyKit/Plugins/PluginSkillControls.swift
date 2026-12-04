import AlloyCore
import Foundation
import MetalUI

/// Settings › Plugins: the "Install plugin skill" button. It copies the bundled plugin-authoring skill into every
/// target the coordinator has an installer for. Nothing is written until the button is clicked; an edited copy asks
/// before it is replaced. Hidden when there is no installer or no source folder.
struct PluginSkillControls: Component {
    let coordinator: PluginCoordinator
    @State var statuses: [ThemeSkillTarget: ThemeSkillStatus] = [:]
    @State var confirmingReplace = false
    @State var skillError: String?
    @State var loaded = false

    private var targets: [ThemeSkillTarget] { ThemeSkillTarget.allCases.filter { coordinator.skillInstallers[$0] != nil } }

    /// Every target's status as one: any edited copy asks first, else any missing copy installs.
    private var combinedStatus: ThemeSkillStatus? {
        let found = targets.compactMap { statuses[$0] }
        guard !targets.isEmpty, found.count == targets.count else { return nil }
        if found.contains(.different) { return .different }
        return found.contains(.notInstalled) ? .notInstalled : .current
    }

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(6)) {
            if coordinator.skillSource != nil, statuses.count == targets.count, !targets.isEmpty {
                let status = combinedStatus
                switch status {
                case .different:
                    Button("Update plugin skill\u{2026}") { confirmingReplace = true }
                        .accessibilityIdentifier("settings.plugins.install-skill")
                case .current:
                    Button("Plugin skill installed") {}.disabled(true).accessibilityIdentifier("settings.plugins.install-skill")
                case .notInstalled:
                    Button("Install plugin skill") { install() }.accessibilityIdentifier("settings.plugins.install-skill")
                case nil:
                    Button("Install plugin skill") {}.disabled(true).accessibilityIdentifier("settings.plugins.install-skill")
                }
                Text("Lets your agents build Alloy plugins with you.").font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("settings.plugins.skill-hint")
                if confirmingReplace && status == .different {
                    VStack(alignment: .leading, spacing: Pixels(6)) {
                        Text("Replace the copy in your skills folder? Changes made to it will be lost.").font(size: 11)
                            .accessibilityIdentifier("settings.plugins.skill-confirm")
                        HStack(spacing: Pixels(8)) {
                            Button("Replace") { install() }.accessibilityIdentifier("settings.plugins.skill-replace")
                            Button("Cancel") { confirmingReplace = false }.accessibilityIdentifier("settings.plugins.skill-cancel")
                        }
                    }
                }
                if let skillError {
                    Text(verbatim: skillError).font(size: 11).foregroundColor(.errorInk)
                        .accessibilityIdentifier("settings.plugins.skill-error")
                }
            }
        }
        .onAppear { loadStatus() }
    }

    /// Reads every target's status once, off the main actor.
    private func loadStatus() {
        guard !loaded, let source = coordinator.skillSource else { return }
        let installers = targets.compactMap { target in coordinator.skillInstallers[target].map { (target, $0) } }
        guard !installers.isEmpty else { return }
        loaded = true
        Task {
            let found: [(ThemeSkillTarget, ThemeSkillStatus)] = await Task.detached {
                installers.map { ($0.0, $0.1.status(sourceFolder: source)) }
            }.value
            statuses = Dictionary(uniqueKeysWithValues: found)
        }
    }

    /// Writes the skill into each target off the main actor, then shows the new statuses (or the errors). Each target
    /// is written with its own status as `expecting`, so only a copy that was edited asks, and a current one is left alone.
    private func install() {
        guard let source = coordinator.skillSource else { return }
        let work = targets.compactMap { target -> (ThemeSkillTarget, ThemeSkillInstaller, ThemeSkillStatus)? in
            guard let installer = coordinator.skillInstallers[target], let status = statuses[target], status != .current else { return nil }
            return (target, installer, status)
        }
        guard !work.isEmpty else { return }
        let confirmed = confirmingReplace
        confirmingReplace = false
        Task {
            let results: [(ThemeSkillTarget, Result<ThemeSkillStatus, Error>)] = await Task.detached {
                work.map { target, installer, expecting in
                    do {
                        return (target, .success(try installer.install(sourceFolder: source, expecting: expecting)))
                    } catch { return (target, .failure(error)) }
                }
            }.value
            var errors: [String] = []
            var asked = false
            for (target, result) in results {
                switch result {
                case .success(let status):
                    statuses[target] = status
                    // Files appeared since the status was read: ask before replacing them.
                    if status == .different { asked = true }
                case .failure(let error): errors.append(error.localizedDescription)
                }
            }
            skillError = errors.isEmpty ? nil : "Could not install the plugin skill: " + errors.joined(separator: "; ")
            confirmingReplace = asked && !confirmed
        }
    }
}
