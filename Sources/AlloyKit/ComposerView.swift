import AlloyCore
import Foundation
import MetalUI

/// What the composer accepts by drop: image bytes of a format MetalUI names, or a file URL.
private enum ComposerDrop: Transferable {
    case image(Data, ContentType)
    case file(URL)

    func exportedContentTypes() -> [ContentType] { [] }
    static func importedContentTypes() -> [ContentType] { [.fileURL, .png, .tiff, .jpeg] }
    func exported(as contentType: ContentType) -> Data? { nil }
    init?(importing data: Data, contentType: ContentType) {
        if contentType == .fileURL {
            guard let url = URL(string: String(decoding: data, as: UTF8.self)), url.isFileURL else { return nil }
            self = .file(url)
        } else {
            guard !data.isEmpty else { return nil }
            self = .image(data, contentType)
        }
    }
}

/// "N queued" beside the toolbar. Reading the queue means reading the transcript, which changes with every streamed
/// chunk; this child holds that read so the composer body (and its text field) is not evaluated per chunk.
struct QueuedCount: Component {
    let session: Session

    var content: some ElementGroup {
        let _ = BodyProbe.hit("QueuedCount")
        let count = session.queued.count
        if count > 0 {
            Text("\(count) queued").foregroundColor(.mutedInk)
                .accessibilityIdentifier("queued-count")
        }
    }
}

/// An ACP agent's Mode and Model pickers, each shown only when the agent offered choices. There is no Effort menu.
struct AgentPickers: Component {
    let session: Session
    let model: ComposerModel
    var style: AppearanceStyle = .defaults

    var content: some ElementGroup {
        let model = model
        if session.modes.count > 1 {
            let mode = Binding<String>(get: { session.permissionMode ?? "" }, set: { model.setAgentMode($0) })
            Picker("Mode", selection: mode) {
                ForEach(session.modes) { m in Text(m.name).tag(m.id) }
            }
            .labelsHidden()
            .buttonBorderShape(style.buttonShape)
            .accessibilityIdentifier("mode-picker")
        }
        if session.modelOptions.count > 1 {
            let current = session.modelOptions.first { $0.id == session.model }?.name ?? session.model ?? "Model"
            Menu {
                for choice in session.modelOptions {
                    Button(choice.name) { model.setModel(choice.id) }
                        .accessibilityIdentifier("model-choice-\(choice.id)")
                }
            } label: {
                Text(verbatim: current).lineLimit(1)
            }
            .buttonBorderShape(style.buttonShape)
            .accessibilityIdentifier("model-menu")
        }
    }
}

/// The toolbar (mode, model, Stop, queued count) above the message field and Send button. Return sends (steering a
/// running turn), ⌥Return queues, ⇧Return adds a line, ⌘Return sends, ⇧Tab cycles the mode, Esc interrupts.
struct ComposerView: Component {
    let workspace: Workspace
    let session: Session
    /// Owned by the session's ``SessionUIStore`` entry, so the draft and any running encode survive a session switch.
    let model: ComposerModel
    /// The look of the pill buttons; part of the identity, so a style change repaints them.
    var style: AppearanceStyle = .defaults
    /// The window's clipboard, read by the paste validator to let a text paste through to the field (G10).
    @Environment(\.clipboard) var clipboard
    @FocusState var fieldFocused: Bool

    var content: some ElementGroup {
        let _ = BodyProbe.hit("ComposerView")
        let workspace = workspace, sessionID = session.id, model = model, session = session
        let working = session.status == .working || session.status == .awaitingPermission
        let mode = Binding<PermissionMode>(get: { model.mode }, set: { model.setMode($0) })
        let draft = Binding<String>(get: { model.draft }, set: { model.draft = $0 })
        let open = Binding<Bool>(get: { model.suggestionsVisible }, set: { _ in })
        let clipboard = clipboard
        let caret = Binding<Range<Int>?>(get: { model.caret }, set: { if model.caret != $0 { model.caret = $0 } })
        let placeholder = ComposerModel.placeholder(for: session)
        let pickerOpen = Binding<Bool>(get: { session.requestModelPicker }, set: { session.requestModelPicker = $0 })
        VStack(alignment: .leading, spacing: Pixels(6)) {
            HStack(spacing: Pixels(8)) {
                if session.backend.isACP {
                    AgentPickers(session: session, model: model, style: style)
                } else {
                    Picker("Mode", selection: mode) {
                        ForEach(PermissionMode.allCases, id: \.self) { m in
                            Text(m.displayName).tag(m)
                        }
                    }
                    .labelsHidden()
                    .buttonBorderShape(style.buttonShape)
                    .accessibilityIdentifier("mode-picker")
                    Menu {
                        Button("Sonnet") { model.setModel("sonnet") }
                            .accessibilityIdentifier("model-choice-sonnet")
                        Button("Opus") { model.setModel("opus") }
                            .accessibilityIdentifier("model-choice-opus")
                        Button("Haiku") { model.setModel("haiku") }
                            .accessibilityIdentifier("model-choice-haiku")
                    } label: {
                        // The friendly name the session row shows ("Opus"), not the raw id.
                        Text(verbatim: ComposerModel.modelLabel(of: session, defaults: workspace.claudeDefaults)).lineLimit(1)
                    }
                    .menuPresented(pickerOpen)   // `/model` with no name opens it (G9)
                    .buttonBorderShape(style.buttonShape)
                    .accessibilityIdentifier("model-menu")
                    Menu {
                        Button("Default") { model.setEffort(nil) }
                            .accessibilityIdentifier("effort-choice-default")
                        Button("Low") { model.setEffort("low") }
                            .accessibilityIdentifier("effort-choice-low")
                        Button("Medium") { model.setEffort("medium") }
                            .accessibilityIdentifier("effort-choice-medium")
                        Button("High") { model.setEffort("high") }
                            .accessibilityIdentifier("effort-choice-high")
                        Button("Extra high") { model.setEffort("xhigh") }
                            .accessibilityIdentifier("effort-choice-xhigh")
                        Button("Max") { model.setEffort("max") }
                            .accessibilityIdentifier("effort-choice-max")
                    } label: {
                        Text(verbatim: Self.effortLabel(session.effort)).lineLimit(1)
                    }
                    .buttonBorderShape(style.buttonShape)
                    .accessibilityIdentifier("effort-menu")
                }
                if working {
                    Button("Stop") { Task { await workspace.interrupt(sessionID) } }
                        .buttonStyle(PillButtonStyle(style: style))
                        .accessibilityIdentifier("stop")
                }
                QueuedCount(session: session).equatable()
            }
            if !model.attachments.isEmpty || model.pending > 0 {
                HStack(spacing: Pixels(8)) {
                    if model.pending > 0 {
                        Text("Encoding image\u{2026}").foregroundColor(.mutedInk)
                            .accessibilityIdentifier("attachment-pending")
                    }
                    ForEach(model.attachments) { attachment in
                        HStack(spacing: Pixels(4)) {
                            Text(Self.chipLabel(attachment)).foregroundColor(.mutedInk)
                                .accessibilityIdentifier("attachment-chip-\(attachment.id.uuidString)")
                            Button("\u{00D7}") { model.removeAttachment(attachment.id) }
                                .accessibilityIdentifier("attachment-remove-\(attachment.id.uuidString)")
                        }
                    }
                }
            }
            HStack(alignment: .bottom, spacing: Pixels(8)) {
                TextField(placeholder, text: draft, selectedOffsets: caret, prompt: Text(placeholder).foregroundColor(.mutedInk), axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .accessibilityIdentifier("composer")
                    .focused($fieldFocused)
                    .onChange(of: fieldFocused) { _, new in model.hasFocus = new }
                    .onChange(of: model.focusRequest) { _, _ in fieldFocused = true }
                    // A session the user just started (⌘N, +): its composer takes the focus.
                    .onChange(of: workspace.composerFocusRequest) { _, id in
                        if id == sessionID { fieldFocused = true; workspace.composerFocusRequest = nil }
                    }
                    .onAppear {
                        if workspace.composerFocusRequest == sessionID { fieldFocused = true; workspace.composerFocusRequest = nil }
                    }
                    // Stop gives the messages it took out of the queue back: they join the draft.
                    .onChange(of: session.recalledMessages.count) { _, _ in model.takeRecalled() }
                    .onAppear { model.takeRecalled() }
                    .onDisappear { model.hasFocus = false }
                    .onKeyPress(phases: [.down, .repeat]) { press in model.handleKey(press) }
                    // ⌘V is offered here before the field (G10). The validator declines whenever the clipboard also holds
                    // text, so text pastes (and a spreadsheet's text+image) still reach the field: text wins.
                    .pasteDestination(for: ImageData.self, action: { images in
                        for image in images { model.attach(imageData: image.data, typeHint: image.contentType.identifier) }
                    }, validator: { clipboard.hasContent(of: .text) ? [] : $0 })
                    // G18: the field grows from one line to eight (wrapped lines count), then scrolls inside.
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(inset(Float(style.composerFieldPaddingHorizontal), Float(style.composerFieldPaddingVertical)))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("composer-box")
                    .suggestionOverlay(isPresented: open, edge: .top, alignment: .leading) {
                        SuggestionList(items: model.suggestions?.items ?? [], selected: model.suggestions?.selected ?? 0) {
                            model.acceptSuggestion(at: $0)
                        }
                    }
                    .composerBox(style: style, focused: fieldFocused)
                // An up arrow in a circle, as tall as the one-line message box so the two line up.
                Button { model.send(priority: model.defaultPriority) } label: {
                    // Resizable, so the circle is exactly that tall: a symbol set by font size is a fraction taller than the size.
                    Image(systemName: "arrow.up.circle.fill")
                        .resizable()
                        .frame(width: Pixels(Float(style.composerFieldOneLineHeight)),
                               height: Pixels(Float(style.composerFieldOneLineHeight)))
                        .foregroundColor(Color(.accent))
                }
                    .buttonStyle(.plain)
                    .help(workspace.remoteReadOnlyReason ?? "Send")
                    .accessibilityLabel("Send")
                    .keyboardShortcut(.return)
                    // A remote window that is offline or taken over sends nothing; the draft is kept.
                    .disabled(workspace.remoteReadOnlyReason != nil)
                    .accessibilityIdentifier("send")
            }
            if let message = model.error {
                Text(message).foregroundColor(.errorInk).accessibilityIdentifier("composer-error")
            }
        }
        .dropDestination(for: ComposerDrop.self) { drops, _ in
            var files: [URL] = []
            for drop in drops {
                switch drop {
                case .image(let data, let type): model.attach(imageData: data, typeHint: type.identifier)
                case .file(let url): files.append(url)
                }
            }
            model.handleDrop(fileURLs: files)
            return true
        }
        .padding(inset(12, 10))
    }

    /// "640×480 · 1.2 MB".
    /// The effort menu's title: "Effort: High" for the current level, or "Effort" for the CLI default.
    static func effortLabel(_ level: String?) -> String {
        switch level {
        case "low": "Effort: Low"
        case "medium": "Effort: Medium"
        case "high": "Effort: High"
        case "xhigh": "Effort: Extra high"
        case "max": "Effort: Max"
        default: "Effort"
        }
    }

    static func chipLabel(_ attachment: ImageAttachment) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(attachment.byteCount), countStyle: .file)
        guard let (w, h) = attachment.pixelSize else { return size }
        return "\(w)\u{00D7}\(h) \u{00B7} \(size)"
    }
}

