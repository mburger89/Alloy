import AlloyCore
import AlloyLSP
import Foundation
import MetalUI

/// Every app-wide setting, the content of the Settings window (`settings-view`). Closes on Esc or the window's
/// own close button. The toggles save at once; the Claude path saves with Save.
struct SettingsView: Component {
    let workspace: Workspace
    /// Picks the theme; nil hides the theme section.
    var themes: ThemeController?
    /// The updater's model; nil hides the updates section.
    var updates: UpdateModel?
    let close: @MainActor () -> Void
    /// The command registry the Keyboard section edits; nil hides the section.
    var center: CommandCenter?
    @State var path = ""
    @State var loaded = false
    @State var failure: String?
    @State var saved = false
    @State var showDetected = false
    @FocusState var focused: Bool
    /// The section at the top of the scroller, written by the scroller as the user scrolls (the index's highlight).
    @State var active: SettingsSection?
    /// The entry the user clicked: shown as active until the user next scrolls, so a jump that clamps at the page's end
    /// (the last sections cannot reach the top) keeps the clicked entry lit instead of the spy's pick.
    @State var clicked: SettingsSection?
    /// Whether the window is wide enough for the index.
    @State var wide = true
    /// The index column's width, and the window width below which it is hidden.
    static let indexWidth: Float = 150
    static let indexMinimumWidth = 600.0

    /// The sections present now, in order: the conditional ones (theme, updates, language servers, plugins, keyboard)
    /// are left out when their model is missing, and so out of the index.
    var sections: [SettingsSection] {
        SettingsSection.present(themes: themes != nil, updates: updates != nil,
                                languageServers: workspace.languageServices is LSPCoordinator,
                                plugins: center?.plugins != nil, keyboard: center != nil)
    }

    var content: some ElementGroup {
        let workspace = workspace
        let sections = sections
        let activeState = $active
        let clickedState = $clicked
        let shown = clicked ?? active ?? sections.first
        let wideState = $wide
        ScrollViewReader { proxy in
        HStack(alignment: .top, spacing: 0) {
        ScrollView {
        VStack(alignment: .leading, spacing: Pixels(14)) {
            ForEach(sections, id: \.self) { section in
                // The divider closes the section it follows, so a jump lands the next header itself at the top.
                VStack(alignment: .leading, spacing: Pixels(14)) {
                    sectionBody(section)
                    if section != sections.last { Divider() }
                }
            }
            if saved {
                Text("Saved").font(size: 12).foregroundColor(.mutedInk).accessibilityIdentifier("settings-saved")
            }
            if let failure {
                Text(failure).font(size: 12).foregroundColor(.errorInk)
                    .accessibilityIdentifier("settings-error")
            }
        }
        .scrollTargetLayout()
        .padding(Pixels(20))
        .frame(maxWidth: .infinity, alignment: .topLeading)
        // The text buttons are pills; the theme rows set `.plain` themselves.
        .buttonStyle(PillButtonStyle(style: themes?.style ?? .defaults))
        }
        .scrollPosition(id: activeState, anchor: .top)
        // The user scrolling (wheel, trackpad and its momentum, thumb, track) hands the highlight back to the spy. The click's own
        // scroll goes through `scrollPosition`: `.animating` at most, never a user phase, so it keeps the pin.
        .onScrollPhaseChange { _, new in
            if (new == .interacting || new == .decelerating), clickedState.wrappedValue != nil {
                clickedState.wrappedValue = nil
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        if wide {
            SettingsIndex(sections: sections, active: shown) { section in
                clickedState.wrappedValue = section
                proxy.scrollTo(section, anchor: .top)
            }
            .frame(width: Pixels(Self.indexWidth))
        }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: Bool.self, of: { Double($0.size.width.value) >= Self.indexMinimumWidth }) { new in
            if wideState.wrappedValue != new { wideState.wrappedValue = new }
        }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .focusable()
        .focused($focused)
        .onKeyPress(.escape) { close(); return .handled }
        .onAppear {
            focused = true
            if !loaded { loaded = true; path = workspace.settings.claudePath ?? "" }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("settings-view")
    }

    /// One section: its header, then its controls.
    @ElementBuilder
    private func sectionBody(_ section: SettingsSection) -> some ElementGroup {
        let workspace = workspace
        VStack(alignment: .leading, spacing: Pixels(8)) {
            SettingsSectionHeader(section: section)
            switch section {
            case .theme:
                if let themes { ThemeSection(themes: themes, workspace: workspace, close: close) }
            case .appearance:
                if let themes { AppearanceSection(themes: themes, workspace: workspace) }
            case .updates:
                if let updates { UpdatesSection(model: updates) }
            case .claude:
                claudeBlock
            case .editor:
                editorBlock
            case .sharedKnowledge:
                knowledgeBlock
            case .search:
                SearchSettingsSection(workspace: workspace)
            case .languageServers:
                if let coordinator = workspace.languageServices as? LSPCoordinator {
                    LanguageServersSection(workspace: workspace, builtIn: coordinator.builtIn, locator: coordinator.locator)
                }
            case .plugins:
                if let plugins = center?.plugins { PluginsSection(workspace: workspace, coordinator: plugins) }
            case .agents:
                AgentsSettingsSection(workspace: workspace)
            case .terminal:
                TerminalSettingsSection(workspace: workspace)
            case .git:
                GitSettingsSection(workspace: workspace)
            case .keyboard:
                if let center { KeyboardSettingsSection(workspace: workspace, center: center) }
            }
        }
    }

    @ElementBuilder
    private var claudeBlock: some ElementGroup {
        let workspace = workspace
        VStack(alignment: .leading, spacing: Pixels(8)) {
            Text("Path to claude").font(size: 11).foregroundColor(.mutedInk)
            TextField(workspace.detectedClaudePath ?? "Auto-detect", text: pathBinding)
                .onSubmit { savePath() }
                .accessibilityIdentifier("settings-claude-path")
            if let env = Self.envOverride {
                Text("Overridden by ALLOY_CLAUDE_PATH: \(env)").font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("settings-env-hint")
            }
            if showDetected {
                Text("Detected: \(workspace.detectedClaudePath ?? "not found")").font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("settings-detected")
            }
            HStack(spacing: Pixels(8)) {
                Button("Detect") {
                    path = ""; saved = false; failure = nil; showDetected = true
                    Task { await workspace.detectClaude() }
                }.accessibilityIdentifier("settings-detect")
                Button("Save") { savePath() }.accessibilityIdentifier("settings-save")
            }
        }
    }

    @ElementBuilder
    private var editorBlock: some ElementGroup {
        let workspace = workspace
        VStack(alignment: .leading, spacing: Pixels(8)) {
            Toggle(isOn: flag(\.followEdits)) { Text("Follow edits").font(size: 13) }
                .accessibilityIdentifier("settings-follow-edits")
            Text("Show a session's edits in the right pane as they happen.").font(size: 11).foregroundColor(.mutedInk)
            Toggle(isOn: flag(\.paletteShowsDisabled)) { Text("Show unavailable commands in the command palette").font(size: 13) }
                .accessibilityIdentifier("settings-palette-show-disabled")
            Toggle(isOn: ownTintBinding) { Text("Tint my own edits").font(size: 13) }
                .accessibilityIdentifier("settings-own-tint")
            Text("Colours what you've changed since your last save, in the editor and in tables.")
                .font(size: 11).foregroundColor(.mutedInk)
            if workspace.settings.ownEditTint.enabled {
                ColorPicker("Tint colour", selection: ownTintColor, supportsOpacity: false)
                    .accessibilityIdentifier("settings-own-tint-color")
                if workspace.settings.ownEditTint.colorHex != nil {
                    Button("Reset to theme colour") { resetOwnTintColor() }
                        .accessibilityIdentifier("settings-own-tint-reset")
                }
            }
        }
    }

    @ElementBuilder
    private var knowledgeBlock: some ElementGroup {
        let workspace = workspace
        VStack(alignment: .leading, spacing: Pixels(8)) {
            Toggle(isOn: flag(\.shareKnowledge)) { Text("Share knowledge between sessions").font(size: 13) }
                .accessibilityIdentifier("settings-share-knowledge")
            Toggle(isOn: flag(\.shareAcrossProjects)) { Text("Share with other projects").font(size: 13) }
                .disabled(!workspace.settings.shareKnowledge)
                .accessibilityIdentifier("settings-share-other-projects")
            Toggle(isOn: flag(\.askBeforeSharedNotes)) { Text("Ask before sessions use Alloy's tools").font(size: 13) }
                .accessibilityIdentifier("settings-ask-shared-notes")
            Text("Running sessions pick up a change when they are next idle.").font(size: 11).foregroundColor(.mutedInk)
            Button("Back to defaults") { resetKnowledge() }.accessibilityIdentifier("settings-reset")
        }
    }

    /// Editing the path takes back "Saved" and any save error.
    private var pathBinding: Binding<String> {
        Binding(get: { path }, set: { if $0 != path { path = $0; saved = false; failure = nil } })
    }

    private static var envOverride: String? {
        ProcessInfo.processInfo.environment["ALLOY_CLAUDE_PATH"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A toggle's binding: reads the saved setting, and writes through `updateSettings` at once.
    private func flag(_ key: WritableKeyPath<AlloySettings, Bool>) -> Binding<Bool> {
        let workspace = workspace
        return Binding(get: { workspace.settings[keyPath: key] },
                       set: { value in
                           var s = workspace.settings
                           s[keyPath: key] = value
                           apply(s)
                       })
    }

    /// The own-edit toggle, written through `updateSettings` at once.
    private var ownTintBinding: Binding<Bool> {
        let workspace = workspace
        return Binding(get: { workspace.settings.ownEditTint.enabled },
                       set: { value in
                           var s = workspace.settings
                           s.ownEditTint.enabled = value
                           apply(s)
                       })
    }

    /// The tint colour: the picked colour, else the theme's "you" colour. A pick is stored as `#RRGGBB`.
    private var ownTintColor: Binding<Color> {
        let workspace = workspace
        return Binding(get: { Color.ownEditTint(workspace.settings) },
                       set: { color in
                           let c = color.resolve(in: EnvironmentValues())
                           var s = workspace.settings
                           s.ownEditTint.colorHex = ThemeRGBA(r: Double(c.red), g: Double(c.green), b: Double(c.blue)).hex
                           apply(s)
                       })
    }

    private func resetOwnTintColor() {
        var s = workspace.settings
        s.ownEditTint.colorHex = nil
        apply(s)
    }

    private func resetKnowledge() {
        let defaults = AlloySettings()
        var s = workspace.settings
        s.shareKnowledge = defaults.shareKnowledge
        s.shareAcrossProjects = defaults.shareAcrossProjects
        s.askBeforeSharedNotes = defaults.askBeforeSharedNotes
        apply(s)
    }

    private func apply(_ s: AlloySettings) {
        do { try workspace.updateSettings(s); failure = nil; saved = false } catch { failure = "Could not save: \(error.localizedDescription)" }
    }

    private func savePath() {
        var s = workspace.settings
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        s.claudePath = trimmed.isEmpty ? nil : trimmed
        do { try workspace.updateSettings(s); saved = true; failure = nil } catch {
            saved = false
            failure = "Could not save: \(error.localizedDescription)"
        }
    }
}

/// The project search part of Settings: the result cap and the globs every search leaves out. Both save at once.
struct SearchSettingsSection: Component {
    let workspace: Workspace
    /// The excludes as typed, one glob per line; kept here so a trailing newline survives while typing.
    @State var excludes = ""
    @State var loaded = false
    @State var failure: String?

    var content: some ElementGroup {
        let workspace = workspace
        VStack(alignment: .leading, spacing: Pixels(8)) {
            Stepper("Most results: \(workspace.settings.searchMaxResults)", value: maxResults, in: AlloySettings.searchResultRange, step: 1_000)
            .accessibilityIdentifier("settings-search-max-results")
            Text("Never search these (one glob per line)").font(size: 11).foregroundColor(.mutedInk)
            TextEditor("node_modules/**", text: excludesBinding)
                .frame(maxWidth: .infinity, minHeight: Pixels(48), maxHeight: Pixels(120))
                .accessibilityIdentifier("settings-search-excludes")
            if let failure {
                Text(failure).font(size: 12).foregroundColor(.errorInk).accessibilityIdentifier("settings-search-error")
            }
        }
        .onAppear {
            if !loaded { loaded = true; excludes = workspace.settings.searchExcludes.joined(separator: "\n") }
        }
    }

    private var maxResults: Binding<Int> {
        let workspace = workspace
        return Binding(get: { workspace.settings.searchMaxResults }, set: { value in
            var s = workspace.settings
            s.searchMaxResults = min(max(value, AlloySettings.searchResultRange.lowerBound), AlloySettings.searchResultRange.upperBound)
            write(s)
        })
    }

    private var excludesBinding: Binding<String> {
        let workspace = workspace
        return Binding(get: { excludes }, set: { text in
            excludes = text
            var s = workspace.settings
            s.searchExcludes = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            write(s)
        })
    }

    private func write(_ s: AlloySettings) {
        do { try workspace.updateSettings(s); failure = nil } catch { failure = "Could not save: \(error.localizedDescription)" }
    }
}

/// The language servers part of Settings: one row per known server (name, extensions, whether its command is found on
/// this Mac) with an on/off toggle that saves at once. Lookups run off the main actor and start afresh each time
/// Settings opens, so a server installed meanwhile shows up.
struct LanguageServersSection: Component {
    let workspace: Workspace
    let builtIn: [ServerConfig]
    let locator: ServerLocator
    /// Server id -> found; absent until looked up.
    @State var found: [String: Bool] = [:]
    @State var looked = false
    @State var failure: String?

    var content: some ElementGroup {
        let workspace = workspace
        let all = ServerRegistry(builtIn: builtIn, overrides: workspace.settings.languageServers).all
        let servers = all.filter { $0.role == .main }
        let linters = all.filter { $0.role == .linter }
        let choices = Self.formatterChoices(all)
        VStack(alignment: .leading, spacing: Pixels(8)) {
            ForEach(servers, id: \.id) { server in
                serverRow(server, prefix: "settings-lsp")
                if server.id == "rust-analyzer" {
                    Toggle(isOn: clippy(server.id, default: server.clippy)) { Text("Use Clippy").font(size: 12) }
                        .accessibilityIdentifier("settings-lsp-rust-analyzer-clippy")
                }
            }
            if !linters.isEmpty {
                Text("Linters").font(size: 12).foregroundColor(.mutedInk).accessibilityIdentifier("settings-linters-heading")
                ForEach(linters, id: \.id) { linter in
                    serverRow(linter, prefix: "settings-linter")
                }
            }
            if !choices.isEmpty {
                Text("Formatter").font(size: 11).foregroundColor(.mutedInk)
                ForEach(choices, id: \.languageID) { choice in
                    HStack(spacing: Pixels(8)) {
                        Text(verbatim: choice.languageID).font(size: 12)
                        Picker("Formatter", selection: formatter(choice.languageID)) {
                            Text("Automatic").tag("")
                            ForEach(choice.servers, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityIdentifier("settings-lsp-formatter-\(choice.languageID)")
                    }
                }
            }
            Text("Alloy never installs or downloads a server; it runs the ones you have.").font(size: 11).foregroundColor(.mutedInk)
            if let failure {
                Text(verbatim: failure).font(size: 11).foregroundColor(.errorInk).accessibilityIdentifier("settings-lsp-error")
            }
        }
        .onAppear { lookUp(all) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-lsp-section")
    }

    private func serverRow(_ server: ServerConfig, prefix: String) -> some ElementGroup {
        HStack(spacing: Pixels(8)) {
            Toggle(isOn: enabled(server.id, default: server.enabled)) { Text(verbatim: server.name).font(size: 13) }
                .accessibilityIdentifier("\(prefix)-\(server.id)")
            Toggle(isOn: formatOnSave(server.id)) { Text("Format on save").font(size: 11) }
                .accessibilityIdentifier("settings-lsp-format-on-save-\(server.id)")
            Text(verbatim: Self.extensions(server)).font(size: 11).foregroundColor(.mutedInk)
            Spacer()
            Text(verbatim: found[server.id].map { $0 ? "Found" : "Not found" } ?? "\u{2026}").font(size: 11)
                .foregroundColor(found[server.id] == false ? .warningInk : .mutedInk)
                .accessibilityIdentifier("\(prefix)-status-\(server.id)")
        }
    }

    /// Languages with a main server and at least one linter, each with the servers that may format it (main first).
    static func formatterChoices(_ all: [ServerConfig]) -> [(languageID: String, servers: [ServerConfig])] {
        var order: [String] = []
        var byLanguage: [String: [ServerConfig]] = [:]
        for server in all {
            if byLanguage[server.languageID] == nil { order.append(server.languageID) }
            byLanguage[server.languageID, default: []].append(server)
        }
        return order.compactMap { id in
            let servers = byLanguage[id] ?? []
            guard servers.contains(where: { $0.role == .main }), servers.contains(where: { $0.role == .linter }) else { return nil }
            return (id, servers.filter { $0.role == .main } + servers.filter { $0.role == .linter })
        }
    }

    private func formatOnSave(_ id: String) -> Binding<Bool> {
        let workspace = workspace
        return Binding(get: { workspace.settings.languageServers[id]?.formatOnSave ?? false },
                       set: { on in
                           var s = workspace.settings
                           var o = s.languageServers[id] ?? ServerConfigOverride()
                           o.formatOnSave = on
                           s.languageServers[id] = o
                           do { try workspace.updateSettings(s); failure = nil } catch { failure = "Could not save: \(error.localizedDescription)" }
                       })
    }

    private func formatter(_ languageID: String) -> Binding<String> {
        let workspace = workspace
        return Binding(get: { workspace.settings.formatters[languageID] ?? "" },
                       set: { id in
                           var s = workspace.settings
                           if id.isEmpty { s.formatters.removeValue(forKey: languageID) } else { s.formatters[languageID] = id }
                           do { try workspace.updateSettings(s); failure = nil } catch { failure = "Could not save: \(error.localizedDescription)" }
                       })
    }

    private func clippy(_ id: String, default value: Bool) -> Binding<Bool> {
        let workspace = workspace
        return Binding(get: { workspace.settings.languageServers[id]?.clippy ?? value },
                       set: { on in
                           var s = workspace.settings
                           var o = s.languageServers[id] ?? ServerConfigOverride()
                           o.clippy = on
                           s.languageServers[id] = o
                           do { try workspace.updateSettings(s); failure = nil } catch { failure = "Could not save: \(error.localizedDescription)" }
                       })
    }

    static func extensions(_ server: ServerConfig) -> String {
        (server.extensions.map { ".\($0)" } + server.fileNames).joined(separator: " ")
    }

    private func enabled(_ id: String, default value: Bool) -> Binding<Bool> {
        let workspace = workspace
        return Binding(get: { workspace.settings.languageServers[id]?.enabled ?? value },
                       set: { on in
                           var s = workspace.settings
                           var o = s.languageServers[id] ?? ServerConfigOverride()
                           o.enabled = on
                           s.languageServers[id] = o
                           do { try workspace.updateSettings(s); failure = nil } catch { failure = "Could not save: \(error.localizedDescription)" }
                       })
    }

    private func lookUp(_ servers: [ServerConfig]) {
        guard !looked else { return }
        looked = true
        let locator = locator
        let commands = servers.map { ($0.id, $0.command) }
        Task {
            await Task.detached { locator.invalidate() }.value
            var result: [String: Bool] = [:]
            for (id, command) in commands { result[id] = await locator.resolveAsync(command) != nil }
            found = result
        }
    }
}

/// The theme part of Settings: the mode, the theme list(s), load problems and the two buttons. Everything goes through
/// the `ThemeController`, so a pick repaints at once and is saved.
struct ThemeSection: Component {
    let themes: ThemeController
    /// With `close`, enables "Make a theme with Claude…".
    var workspace: Workspace?
    var close: (@MainActor () -> Void)?
    /// A theme choice that could not be saved; shown next to the controls, not in the page's shared error line.
    @State var saveError: String?
    /// The installed theme skill's status; nil until first read (and always nil without an installer).
    @State var skillStatuses: [ThemeSkillTarget: ThemeSkillStatus] = [:]
    /// The targets the skill button acts on; both are ticked until the user unticks one.
    @State var tickedTargets: Set<ThemeSkillTarget> = Set(ThemeSkillTarget.allCases)
    @State var confirmingReplace = false
    @State var skillError: String?
    @State var skillLoaded = false

    var content: some ElementGroup {
        let themes = themes
        let settings = themes.currentSettings
        let library = themes.library
        VStack(alignment: .leading, spacing: Pixels(8)) {
            Picker("Theme mode", selection: modeBinding) {
                Text("One theme").tag(ThemeMode.single)
                Text("Match system").tag(ThemeMode.matchSystem)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("settings-theme-mode")
            if settings.themeMode == .single {
                themeList(library.all, selected: settings.theme, listID: "settings-theme-list", rowPrefix: "theme-row-") {
                    pick(theme: $0)
                }
            } else {
                Text("Light appearance").font(size: 11).foregroundColor(.mutedInk)
                themeList(library.all.filter { $0.file.appearance == .light }, selected: settings.lightTheme,
                          listID: "settings-theme-list-light", rowPrefix: "theme-row-light-") { pick(light: $0) }
                Text("Dark appearance").font(size: 11).foregroundColor(.mutedInk)
                themeList(library.all.filter { $0.file.appearance == .dark }, selected: settings.darkTheme,
                          listID: "settings-theme-list-dark", rowPrefix: "theme-row-dark-") { pick(dark: $0) }
            }
            if let notice = themes.notice {
                Text(verbatim: notice).font(size: 11).foregroundColor(.mutedInk).accessibilityIdentifier("settings-theme-notice")
            }
            ForEach(Array(errorRows(library.errors).enumerated()), id: \.offset) { _, row in
                Text(verbatim: row.text).font(size: 11).foregroundColor(.errorInk).accessibilityIdentifier(row.id)
            }
            if let saveError {
                Text(verbatim: saveError).font(size: 11).foregroundColor(.errorInk).accessibilityIdentifier("settings-theme-save-error")
            }
            HStack(spacing: Pixels(8)) {
                Button("Open themes folder") { themes.openThemesFolder(using: themes.folderOpener) }
                    .accessibilityIdentifier("settings-open-themes")
                if let workspace, let close {
                    Button("Make a theme with \(workspace.defaultAgentName)\u{2026}") {
                        close()
                        Task { await workspace.newThemeSession(description: nil) }
                    }
                    .accessibilityIdentifier("settings-make-theme")
                }
                Button("Back to Dracula") { run { try themes.backToDracula() } }
                    .disabled(settings.themeMode == .single && settings.theme == "dracula" && settings.appearance.isEmpty)
                    .accessibilityIdentifier("settings-back-to-dracula")
            }
            skillControls
        }
        .onAppear { loadSkillStatus() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-theme-section")
    }

    // MARK: Theme skill

    private static let targetLabels: [ThemeSkillTarget: String] = [
        .claudeCode: "Claude Code", .sharedAgents: "Codex, Gemini CLI, OpenCode, Goose",
    ]

    /// The targets with an installer, in a fixed order.
    private var availableTargets: [ThemeSkillTarget] { ThemeSkillTarget.allCases.filter { themes.skillInstallers[$0] != nil } }

    /// The ticked targets' statuses as one: any edited copy asks first, else any missing copy installs.
    private var combinedStatus: ThemeSkillStatus? {
        let ticked = availableTargets.filter { tickedTargets.contains($0) }
        let statuses = ticked.compactMap { skillStatuses[$0] }
        guard !ticked.isEmpty, statuses.count == ticked.count else { return nil }
        if statuses.contains(.different) { return .different }
        return statuses.contains(.notInstalled) ? .notInstalled : .current
    }

    private func tickBinding(_ target: ThemeSkillTarget) -> Binding<Bool> {
        Binding(get: { tickedTargets.contains(target) }, set: { on in
            if on { tickedTargets.insert(target) } else { tickedTargets.remove(target) }
            confirmingReplace = false
        })
    }

    private var skillControls: some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(6)) {
            if skillStatuses.count == availableTargets.count && !availableTargets.isEmpty {
                let status = combinedStatus
                switch status {
                case .different:
                    Button("Update theme skill\u{2026}") { confirmingReplace = true }
                        .accessibilityIdentifier("settings-install-theme-skill")
                case .current:
                    Button("Theme skill installed") {}.disabled(true).accessibilityIdentifier("settings-install-theme-skill")
                case .notInstalled:
                    Button("Install theme skill") { install(confirmed: false) }.accessibilityIdentifier("settings-install-theme-skill")
                case nil:
                    Button("Install theme skill") {}.disabled(true).accessibilityIdentifier("settings-install-theme-skill")
                }
                ForEach(availableTargets, id: \.rawValue) { target in
                    Toggle(isOn: tickBinding(target)) { Text(verbatim: Self.targetLabels[target] ?? target.rawValue).font(size: 12) }
                        .accessibilityIdentifier("settings-theme-skill-target-\(target.rawValue)")
                }
                Text("OpenCode and Goose read both folders; the two copies are identical.").font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("settings-theme-skill-note")
                Text("Lets your agents make Alloy themes in any session, not just /theme.").font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("settings-theme-skill-hint")
                if confirmingReplace && status == .different {
                    VStack(alignment: .leading, spacing: Pixels(6)) {
                        Text("Replace the copy in your skills folder? Changes made to it will be lost.").font(size: 11)
                            .accessibilityIdentifier("settings-theme-skill-confirm")
                        HStack(spacing: Pixels(8)) {
                            Button("Replace") { install(confirmed: true) }.accessibilityIdentifier("settings-theme-skill-replace")
                            Button("Cancel") { confirmingReplace = false }.accessibilityIdentifier("settings-theme-skill-cancel")
                        }
                    }
                }
                if let skillError {
                    Text(verbatim: skillError).font(size: 11).foregroundColor(.errorInk)
                        .accessibilityIdentifier("settings-theme-skill-error")
                }
            }
        }
    }

    private func skillFiles() -> [String: String] { ThemeSkill.files(themesFolder: themes.themesFolderPath) }

    /// Reads every target's status once, off the main actor.
    private func loadSkillStatus() {
        guard !skillLoaded else { return }
        let installers = availableTargets.compactMap { target in themes.skillInstallers[target].map { (target, $0) } }
        guard !installers.isEmpty else { return }
        skillLoaded = true
        let files = skillFiles()
        Task {
            let found: [(ThemeSkillTarget, ThemeSkillStatus)] = await Task.detached {
                installers.map { ($0.0, $0.1.status(files: files)) }
            }.value
            skillStatuses = Dictionary(uniqueKeysWithValues: found)
        }
    }

    /// Writes the skill into each ticked target off the main actor, then shows the new statuses (or the errors). Each
    /// target is written with its own status as `expecting`: only a copy that was edited asks, and a copy that is
    /// already current is left alone.
    private func install(confirmed: Bool) {
        let work = availableTargets.filter { tickedTargets.contains($0) }.compactMap { target -> (ThemeSkillTarget, ThemeSkillInstaller, ThemeSkillStatus)? in
            guard let installer = themes.skillInstallers[target], let status = skillStatuses[target], status != .current else { return nil }
            return (target, installer, status)
        }
        guard !work.isEmpty else { return }
        let files = skillFiles()
        confirmingReplace = false
        Task {
            let results: [(ThemeSkillTarget, Result<ThemeSkillStatus, Error>)] = await Task.detached {
                work.map { target, installer, expecting in
                    do { return (target, .success(try installer.install(files: files, expecting: expecting))) } catch { return (target, .failure(error)) }
                }
            }.value
            var errors: [String] = []
            var asked = false
            for (target, result) in results {
                switch result {
                case .success(let status):
                    skillStatuses[target] = status
                    // Files appeared since the status was read: ask before replacing them.
                    if status == .different { asked = true }
                case .failure(let error): errors.append(error.localizedDescription)
                }
            }
            skillError = errors.isEmpty ? nil : "Could not install the theme skill: " + errors.joined(separator: "; ")
            confirmingReplace = asked && !confirmed
        }
    }

    private func themeList(_ entries: [ThemeEntry], selected: String, listID: String, rowPrefix: String,
                           pick: @escaping @MainActor (String) -> Void) -> some ElementGroup {
        let library = themes.library
        return VStack(alignment: .leading, spacing: Pixels(2)) {
            ForEach(entries, id: \.id) { entry in
                ThemeRow(entry: entry, resolved: library.resolve(entry.id), selected: entry.id == selected,
                         identifier: rowPrefix + entry.id, choose: { pick(entry.id) })
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(listID)
    }

    /// One row per load error. A file's first error is `settings-theme-error-<file>`, later ones `-2`, `-3`...
    private func errorRows(_ errors: [ThemeLoadError]) -> [(text: String, id: String)] {
        var seen: [String: Int] = [:]
        return errors.map { error in
            let n = (seen[error.fileName] ?? 0) + 1
            seen[error.fileName] = n
            return ("\(error.fileName): \(error.message)", "settings-theme-error-\(error.fileName)" + (n > 1 ? "-\(n)" : ""))
        }
    }

    private var modeBinding: Binding<ThemeMode> {
        let themes = themes
        return Binding(get: { themes.currentSettings.themeMode }, set: { mode in run { try themes.choose(mode: mode) } })
    }

    private func pick(theme: String) { run { try themes.request(theme: theme) } }
    private func pick(light: String) { run { try themes.request(light: light) } }
    private func pick(dark: String) { run { try themes.request(dark: dark) } }

    private func run(_ change: () throws -> Void) {
        do { try change(); saveError = nil } catch { saveError = "Could not save the theme: \(error.localizedDescription)" }
    }
}

/// The look part of Settings: island gutter, corner radius, control opacity and blur, and a reset. Each control writes
/// `settings.appearance` through `Workspace.updateSettings`, which repaints at once and saves; nothing here touches
/// the open document or focus.
struct AppearanceSection: Component {
    let themes: ThemeController
    let workspace: Workspace
    @State var failure: String?
    @State var choosingImage = false
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency

    var content: some ElementGroup {
        let style = themes.style
        VStack(alignment: .leading, spacing: Pixels(8)) {
            Toggle(isOn: glassBinding) { Text("Glass").font(size: 13) }
                .accessibilityIdentifier("settings-appearance-glass")
            Text("Off draws solid controls and an opaque window. Lighter on battery and GPU.").font(size: 11).foregroundColor(.mutedInk)
            Toggle(isOn: gradientBinding) { Text("Background gradient").font(size: 13) }
                .accessibilityIdentifier("settings-appearance-background-gradient")
            HStack(spacing: Pixels(8)) {
                Button("Background image…") { choosingImage = true }
                    .accessibilityIdentifier("settings-appearance-background-image")
                if style.backgroundImage != nil {
                    Button("Remove") { removeImage() }
                        .accessibilityIdentifier("settings-appearance-background-image-remove")
                }
            }
            if let image = style.backgroundImage {
                Text(verbatim: image.exists ? image.name : "Image not found: \(image.name)").font(size: 11)
                    .foregroundColor(image.exists ? .mutedInk : .errorInk)
                    .accessibilityIdentifier("settings-appearance-background-image-name")
                if image.exists {
                    sliderRow("Image dim", id: "settings-appearance-image-dim", value: style.backgroundImageDim * 100,
                              range: (AppearanceStyle.imageDimRange.lowerBound * 100)...(AppearanceStyle.imageDimRange.upperBound * 100),
                              unit: "%") { $0.backgroundImageDim = $1 / 100 }
                }
            }
            sliderRow("Gutter", id: "settings-appearance-gutter", value: style.gutter, range: AppearanceStyle.gutterRange,
                      unit: "") { $0.gutter = $1 }
            sliderRow("Corners", id: "settings-appearance-corners", value: style.cornerRadius, range: AppearanceStyle.cornerRadiusRange,
                      unit: "") { $0.cornerRadius = $1 }
            sliderRow("Control opacity", id: "settings-appearance-control-opacity", value: style.controlOpacity * 100,
                      range: (AppearanceStyle.opacityRange.lowerBound * 100)...(AppearanceStyle.opacityRange.upperBound * 100),
                      unit: "%", disabled: !style.glass) { $0.controlOpacity = $1 / 100 }
            sliderRow("See-through", id: "settings-appearance-see-through", value: (1 - style.islandOpacity) * 100,
                      range: (AppearanceStyle.seeThroughRange.lowerBound * 100)...(AppearanceStyle.seeThroughRange.upperBound * 100),
                      unit: "%", disabled: !style.glass) { $0.islandOpacity = 1 - $1 / 100 }
            Text("Control blur").font(size: 11).foregroundColor(.mutedInk)
            Picker("Control blur", selection: blurBinding) {
                Text("Light").tag(ControlBlur.light)
                Text("Medium").tag(ControlBlur.medium)
                Text("Heavy").tag(ControlBlur.heavy)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!style.glass)
            .accessibilityIdentifier("settings-appearance-blur")
            if reduceTransparency {
                Text("Reduce Transparency is on in macOS, so glass is drawn solid.").font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("settings-appearance-reduce-transparency-note")
            }
            if let failure {
                Text(verbatim: failure).font(size: 11).foregroundColor(.errorInk).accessibilityIdentifier("settings-appearance-error")
            }
            Button("Reset to theme") { write { $0 = AppearanceOverrides() } }
                .accessibilityIdentifier("settings-appearance-reset")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-appearance-section")
        .fileImporter(isPresented: $choosingImage, allowedContentTypes: [.image]) { result in
            if case .success(let url) = result { chooseImage(url) }
        }
    }

    /// Copies the chosen file in as the shown theme's background image.
    private func chooseImage(_ url: URL) {
        do { try themes.setBackgroundImage(from: url); failure = nil } catch { failure = "Could not use that image: \(error.localizedDescription)" }
    }

    private func removeImage() {
        do { try themes.removeBackgroundImage(); failure = nil } catch { failure = "Could not save: \(error.localizedDescription)" }
    }

    private func sliderRow(_ title: String, id: String, value: Double, range: ClosedRange<Double>, unit: String, disabled: Bool = false,
                           set: @escaping (inout AppearanceOverrides, Double) -> Void) -> some ElementGroup {
        let binding = Binding<Double>(get: { value }, set: { new in
            if new != value { write(persist: false) { set(&$0, new) } }
        })
        return HStack(spacing: Pixels(8)) {
            Text(verbatim: title).font(size: 13).frame(width: Pixels(120), alignment: .leading)
            Slider(value: binding, in: range, step: 1, onEditingChanged: { editing in
                // Each step repaints live; the file is written once, when the drag ends.
                if !editing { persist() }
            })
                .disabled(disabled)
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
            // A fixed column, so every track ends at the same x whatever the label says ("6" or "100%").
            Text(verbatim: "\(Int(value.rounded()))\(unit)").font(size: 11).foregroundColor(.mutedInk)
                .frame(width: Pixels(40), alignment: .trailing)
        }
    }

    /// The Glass toggle: a top-level setting, saved at once. Nothing but the style changes, so the window repaints live.
    private var glassBinding: Binding<Bool> {
        let workspace = workspace
        return Binding(get: { workspace.settings.glass }, set: { on in
            var s = workspace.settings
            s.glass = on
            do { try workspace.updateSettings(s); failure = nil } catch { failure = "Could not save: \(error.localizedDescription)" }
        })
    }

    /// The Background gradient checkbox: an appearance override (nil follows the theme), saved at once.
    private var gradientBinding: Binding<Bool> {
        let themes = themes
        return Binding(get: { themes.style.backgroundGradient }, set: { on in write { $0.backgroundGradient = on } })
    }

    private var blurBinding: Binding<ControlBlur> {
        let themes = themes
        return Binding(get: { themes.style.controlBlur }, set: { new in write { $0.controlBlur = new } })
    }

    private func persist() {
        do { try workspace.persistSettings(); failure = nil } catch { failure = "Could not save: \(error.localizedDescription)" }
    }

    private func write(persist: Bool = true, _ change: (inout AppearanceOverrides) -> Void) {
        var s = workspace.settings
        change(&s.appearance)
        do { try workspace.updateSettings(s, persist: persist); failure = nil } catch { failure = "Could not save: \(error.localizedDescription)" }
    }
}

/// The sections of the Settings page, in page order. The raw value is the title shown in the section's header and in the
/// index.
enum SettingsSection: String, CaseIterable, Hashable {
    case theme = "Theme"
    case appearance = "Appearance"
    case updates = "Updates"
    case claude = "Claude"
    case editor = "Editor"
    case sharedKnowledge = "Shared knowledge"
    case search = "Search"
    case languageServers = "Language servers"
    case plugins = "Plugins"
    case agents = "Agents"
    case terminal = "Terminal"
    case git = "Git"
    case keyboard = "Keyboard"

    var title: String { rawValue }

    /// The identifier the section's header and its index entry carry (`settings-<id>-heading`, `settings-index-<id>`).
    var slug: String {
        switch self {
        case .sharedKnowledge: "shared-knowledge"
        case .languageServers: "language-servers"
        default: rawValue.lowercased()
        }
    }

    /// The sections shown, in order, given which optional parts are present.
    static func present(themes: Bool, updates: Bool, languageServers: Bool, plugins: Bool, keyboard: Bool) -> [SettingsSection] {
        allCases.filter { section in
            switch section {
            case .theme, .appearance: themes
            case .updates: updates
            case .languageServers: languageServers
            case .plugins: plugins
            case .keyboard: keyboard
            default: true
            }
        }
    }
}

/// The one header style every section shares.
struct SettingsSectionHeader: Component, Equatable {
    let section: SettingsSection

    var content: some ElementGroup {
        Text(section.title).font(size: 12).foregroundColor(.mutedInk)
            .accessibilityIdentifier(Self.identifier(section))
    }

    /// Kept as the headings the sections drew themselves, where they had one.
    static func identifier(_ section: SettingsSection) -> String {
        switch section {
        case .agents, .terminal, .keyboard: "settings-\(section.slug)-heading"
        default: "settings-heading-\(section.slug)"
        }
    }
}

/// The index on the right of the Settings page: one entry per present section; a click scrolls the section to the top,
/// and the entry of the section at the top is drawn in the accent colour.
struct SettingsIndex: Component {
    let sections: [SettingsSection]
    let active: SettingsSection?
    let jump: @MainActor (SettingsSection) -> Void

    var content: some ElementGroup {
        let jump = jump
        VStack(alignment: .leading, spacing: Pixels(2)) {
            ForEach(sections, id: \.self) { section in
                Button { jump(section) } label: {
                    Text(section.title).font(size: 12)
                        .foregroundColor(section == active ? .accent : .mutedInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(section == active ? .isSelected : [])
                .accessibilityIdentifier("settings-index-\(section.slug)")
            }
        }
        .padding(Pixels(12))
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-index")
    }
}
