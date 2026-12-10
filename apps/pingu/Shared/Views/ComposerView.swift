import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct ComposerView: View {
    let mode: ComposerMode
    var runControls = true
    var onSent: () -> Void = {}

    @Environment(AppStore.self) private var store
    @Environment(\.chatColumnWidth) private var columnWidth
    @Environment(\.colorScheme) private var colorScheme
    @State private var text = ""
    @State private var inputHeight: CGFloat = 22
    @State private var newModel: String?
    @State private var newEffort: String?
    @State private var newFast: Bool?
    @State private var showFileImporter = false
    @State private var focusToken = 0
    @State private var sending = false
    /// The voice note being recorded, reviewed or binned.
    @State private var voice = VoiceComposerModel()
    /// The temporary file Quick Look is showing; nil while no preview is open.
    @State private var previewURL: URL?
    #if os(iOS)
    @State private var showPhotoPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    /// Take Photo was chosen with camera access turned off for Pingu.
    @State private var showCameraDenied = false
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif

    private var key: String { mode.draftKey }
    #if DEBUG
    /// Composers `-PinguDebugComposerType` has typed into this launch.
    private static var debugTyped: Set<String> = []
    #endif

    private var thread: ChatThread? {
        if case .thread(let id) = mode { return store.threads[id] }
        return nil
    }

    private var botID: String {
        switch mode {
        case .thread: thread?.bot ?? ""
        case .new(let bot): bot
        case .artifact(let id): store.artifacts.artifact(id)?.bot ?? PinguDefaults.chiefOfStaff
        }
    }

    private var bot: Bot? { store.bot(botID) }
    private var showsRunControls: Bool {
        if case .artifact = mode { return false }
        return runControls
    }
    private var isActive: Bool { thread?.status.isActive ?? false }
    private var attachments: [PendingAttachment] { store.draftAttachments[key] ?? [] }

    private var canSend: Bool {
        !sending && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    /// With nothing typed or attached, the send button is a microphone (as in WhatsApp).
    private var showsMic: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
    }

    private var placeholder: String {
        switch mode {
        case .new, .artifact: "Ask \(bot?.name ?? "the crew")…"
        case .thread: isActive ? "Queue a follow-up…" : "Reply to \(bot?.name ?? "bot")…"
        }
    }

    private var currentModel: String {
        thread?.model ?? newModel ?? bot?.model ?? store.models.first?.id ?? ""
    }

    private var currentEffort: String {
        thread?.effort ?? newEffort ?? bot?.effort ?? "high"
    }

    private var currentFast: Bool {
        thread?.fast ?? newFast ?? bot?.fast ?? false
    }

    var body: some View {
        layout
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    let key = key
                    Task { store.addAttachments(await AttachmentLoader.files(urls: urls), to: key) }
                }
            }
            .quickLookPreview($previewURL)
            // Closing the preview (or opening another) deletes the file it was showing. Nothing deletes
            // it when the composer goes away, as the preview may still be up (full screen on iPhone);
            // whatever is left is swept at the next launch.
            .onChange(of: previewURL) { old, new in
                if let old, old != new { AttachmentPreview.remove(old) }
            }
            .onAppear {
                text = store.drafts[key] ?? ""
                #if os(macOS)
                // Opened from the keyboard in the thread list or the search field: the keyboard stays there.
                if !ComposerTextView.openedFromListKeyboard { focusToken += 1 }
                #else
                focusToken += 1
                #endif
                VoiceComposerModel.current = voice
                voice.onStart = { [store] in store.warmVoiceTranscriber() }
                #if DEBUG
                if let state = UserDefaults.standard.string(forKey: "PinguDebugVoiceState"), !voice.isActive {
                    voice.applyDebugState(state)
                }
                if let script = UserDefaults.standard.string(forKey: "PinguDebugVoiceScript") { VoiceComposerModel.runDebugScript(script) }
                // Draft checks: `-PinguDebugComposerType 't:<thread>=text'` (or `n:<bot>=…`) types the text into
                // that composer once per launch, through the same state typing changes.
                if let typing = UserDefaults.standard.string(forKey: "PinguDebugComposerType"), let split = typing.firstIndex(of: "="),
                   String(typing[..<split]) == key, Self.debugTyped.insert(key).inserted {
                    text += String(typing[typing.index(after: split)...])
                }
                #endif
            }
            // A recording belongs to the thread it was made for; leaving takes nothing with it.
            .onDisappear { voice.teardown() }
            .onChange(of: key) { _, _ in voice.teardown() }
            .onChange(of: voice.mode) { _, new in
                if new == .idle { focusToken += 1 }
            }
            .animation(.snappy, value: voice.notice != nil)
            #if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: .pinguDebugVoiceSend)) { _ in
                if voice.recorder.hasRecording { sendVoice() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .pinguDebugComposerSend)) { _ in
                send()
            }
            .onReceive(NotificationCenter.default.publisher(for: .pinguDebugAttachVideo)) { note in
                guard let path = note.object as? String else { return }
                let key = key
                Task { store.addAttachments(await AttachmentLoader.files(urls: [URL(fileURLWithPath: path)]), to: key) }
            }
            #endif
            .onChange(of: text) { _, value in
                store.drafts[key] = value.isEmpty ? nil : value
            }
            .onChange(of: store.draftRevision) { _, _ in
                text = store.drafts[key] ?? ""
            }
            .onChange(of: store.composerFocusRequest) { _, _ in
                focusToken += 1
            }
            #if os(iOS)
            .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 6,
                          matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                let key = key
                Task {
                    for item in items {
                        if item.supportedContentTypes.contains(where: { VideoImport.isVideo($0) }) {
                            if let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                                store.addAttachments([await VideoImport.attachment(for: movie.file)], to: key)
                            } else {
                                store.showToast("Couldn't load that video.")
                            }
                            continue
                        }
                        if let data = try? await item.loadTransferable(type: Data.self),
                           let attachment = await AttachmentLoader.loadImage(data: data, name: "Photo", type: item.supportedContentTypes.first) {
                            store.addAttachments([attachment], to: key)
                        }
                    }
                    photoItems = []
                }
            }
            // Full screen, not a sheet: the camera's own controls run to the screen's edges.
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker { image in
                    showCamera = false
                    if let image { addPhoto(image) }
                }
                .ignoresSafeArea()
            }
            .alert("Camera access is off", isPresented: $showCameraDenied) {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Turn on Camera for Pingu in Settings to take photos.")
            }
            .onChange(of: focusToken) { _, _ in
                if case .new = mode { focused = true }
            }
            #endif
            #if DEBUG && os(iOS)
            .task { applyDebugState() }
            #endif
    }

    #if DEBUG && os(iOS)
    /// Screenshots: `-PinguDebugComposerText "one\ntwo"` fills the field, `-PinguDebugComposerImages 1`
    /// attaches sample pictures and `-PinguDebugComposerFocus YES` focuses it.
    private func applyDebugState() {
        let defaults = UserDefaults.standard
        if let sample = defaults.string(forKey: "PinguDebugComposerText"), text.isEmpty {
            text = sample.replacingOccurrences(of: "\\n", with: "\n")
        }
        let images = defaults.integer(forKey: "PinguDebugComposerImages")
        if images > 0, attachments.isEmpty { store.addAttachments(PendingAttachment.debugImages(images), to: key) }
        if defaults.bool(forKey: "PinguDebugComposerFocus") { focused = true }
    }
    #endif

    /// The composer's own shape: a glass card on the Mac, a flat panel with a fade above it on iPhone.
    @ViewBuilder
    private var layout: some View {
        #if os(iOS)
        phoneLayout
        #else
        VStack(alignment: .trailing, spacing: 5) {
            VStack(alignment: .leading, spacing: 8) {
                if voice.notice != nil {
                    VoiceDeniedNotice(model: voice)
                }
                if !attachments.isEmpty {
                    attachmentStrip
                }
                if let progress = store.uploadProgress[key] {
                    UploadBar(progress: progress) { store.cancelUpload(key) }
                }
                HStack(alignment: .bottom, spacing: 6) {
                    if voice.isActive {
                        VoiceBar(model: voice)
                    } else {
                        attachButton
                        input
                            .padding(.vertical, 3)
                    }
                    stopButton
                    trailingButton
                }
            }
            .padding(8)
            .background(Color.raisedSurface, in: RoundedRectangle(cornerRadius: Radius.composer, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.composer, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
            if showsRunControls, !voice.isActive {
                HStack(spacing: 0) {
                    modelMenu
                    effortMenu
                    fastToggle
                }
            }
        }
        .frame(maxWidth: columnWidth ?? ChatMetrics.maxColumnWidth)
        .padding(.horizontal, columnWidth == nil ? 24 : 0)
        .padding(.top, 6)
        .padding(.bottom, showsRunControls ? 8 : 16)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            VStack(spacing: 0) {
                LinearGradient(colors: [Color.chatSurface.opacity(0), Color.chatSurface], startPoint: .top, endPoint: .bottom)
                    .frame(height: 24)
                Color.chatSurface
            }
            .padding(.top, -18)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
        #endif
    }

    private var attachmentStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments) { attachment in
                        AttachmentChip(attachment: attachment, isLanding: store.landingIDs.contains(attachment.id), onPreview: {
                            preview(attachment)
                        }, onRemove: {
                            store.removeAttachment(attachment.id, from: key)
                        }, onCompress: { on in
                            store.setCompress(on, attachment: attachment.id, in: key)
                        })
                        .id(attachment.id)
                    }
                }
                .padding(.vertical, 2)
            }
            // A new attachment is scrolled into view, so a capture has a thumbnail to land on.
            .onChange(of: attachments.count) { old, new in
                if new > old, let last = attachments.last { proxy.scrollTo(last.id) }
            }
        }
    }

    #if os(iOS)
    /// The iPhone composer is a bottom panel: attachment thumbnails, then the field with its controls,
    /// on the page colour, with a soft fade above it so the chat scrolls up behind it and out of sight.
    private var phoneLayout: some View {
        VStack(alignment: .leading, spacing: 8) {
            if voice.notice != nil {
                VoiceDeniedNotice(model: voice)
            }
            if !attachments.isEmpty {
                attachmentStrip
                    .padding(.horizontal, 4)
                    .transition(.opacity)
            }
            if let progress = store.uploadProgress[key] {
                UploadBar(progress: progress) { store.cancelUpload(key) }
                    .padding(.horizontal, 8)
            }
            VStack(alignment: .leading, spacing: voice.isActive ? 0 : 6) {
                // The field stays in the tree (and focused) while a note is recorded, so the keyboard doesn't jump
                // under the finger on the mic; it just has no height.
                input
                    .frame(height: voice.isActive ? 0 : nil)
                    .opacity(voice.isActive ? 0 : 1)
                    .allowsHitTesting(!voice.isActive)
                controls
                    // A bar of controls stays one row, so it stops growing before it stops fitting.
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)
            }
            .padding(.horizontal, 14)
            .padding(.top, voice.isActive ? 8 : 12)
            .padding(.bottom, 8)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        }
        .animation(.snappy, value: attachments.isEmpty)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .frame(maxWidth: ChatMetrics.maxColumnWidth + 48)
        .frame(maxWidth: .infinity)
        // Solid down to the bottom of the screen, behind the home indicator and the keyboard.
        .background(alignment: .bottom) { Color(.systemBackground).ignoresSafeArea(edges: .bottom) }
        // Behind the panel, not over it, so the enlarged mic of a recording can rise out of the card without being faded.
        .background(alignment: .top) {
            ComposerFade()
                .frame(height: ComposerMetrics.fadeHeight)
                .offset(y: -ComposerMetrics.fadeHeight)
                .allowsHitTesting(false)
        }
    }

    private var inputLines: ClosedRange<Int> {
        let most = dynamicTypeSize.isAccessibilitySize ? 4 : 8
        return (focused || !attachments.isEmpty) ? 2...most : 1...most
    }
    #endif

    @ViewBuilder
    private var input: some View {
        #if os(macOS)
        ComposerTextView(
            text: $text,
            height: $inputHeight,
            focusToken: focusToken,
            onSubmit: { send() },
            onPasteAttachments: { store.addAttachments($0, to: key) },
            onBacktab: {
                guard store.commandState.showsThreadList else { return false }
                store.listFocusRequest += 1
                return true
            }
        )
        .frame(height: inputHeight)
        .overlay(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.system(size: ChatMetrics.bodySize))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 5)
                    .padding(.top, 3)
                    .allowsHitTesting(false)
            }
        }
        #else
        TextField(placeholder, text: $text, axis: .vertical)
            .lineLimit(inputLines)
            .font(.body)
            .focused($focused)
            .background(ComposerPasteHook { store.addAttachments($0, to: key) })
            .padding(.horizontal, 4)
            .animation(.snappy, value: focused)
        #endif
    }

    private var controls: some View {
        HStack(spacing: 4) {
            if voice.isActive {
                VoiceBar(model: voice)
            } else {
                attachButton
                if showsRunControls {
                    modelMenu
                    effortMenu
                    fastToggle
                }
                Spacer(minLength: 8)
            }
            stopButton
            trailingButton
        }
    }

    @ViewBuilder
    private var stopButton: some View {
            if !voice.isActive, isActive, case .thread(let id) = mode {
                Button {
                    store.stop(id)
                } label: {
                    #if os(iOS)
                    Image(systemName: "stop.fill")
                        .roundGlyph(weight: .bold, textStyle: .footnote)
                        .foregroundStyle(.white)
                        .background(Color.red, in: Circle())
                    #else
                    Image(systemName: "stop.fill")
                        .roundGlyph(macSize: 11, weight: .bold, textStyle: .footnote)
                    #endif
                }
                #if os(macOS)
                .buttonStyle(CircleButtonStyle(fill: .red))
                #else
                .buttonStyle(.plain)
                #endif
                .help("Stop (⌘.)")
                .accessibilityLabel("Stop")
            }
    }

    /// The button at the end of the bar: the microphone when there is nothing to send, send otherwise. While a voice
    /// note is held it stays the microphone (its touch is what is recording); locked or in review it sends the note.
    @ViewBuilder
    private var trailingButton: some View {
        switch voice.mode {
        case .locked, .review:
            VoiceSendButton { sendVoice() }
                .disabled(voice.recorder.preparing || voice.recorder.joinFailed)
        case .idle, .holding, .cancelling, .sending:
            if showsMic || voice.mode != .idle {
                #if os(iOS)
                VoiceMicButton(model: voice, enabled: !sending, onSend: sendVoice)
                #else
                VoiceMicClickButton(model: voice)
                    .disabled(sending)
                #endif
            } else {
                sendButton
            }
        }
    }

    private var sendButton: some View {
        Button(action: { send() }) {
            #if os(iOS)
            // The same 32 pt circle as the other controls: accent when there is something to send.
            Image(systemName: "arrow.up")
                .roundGlyph(weight: .bold)
                .foregroundStyle(.white)
                .background(canSend ? Color.accentFill : Color.secondary.opacity(0.55), in: Circle())
            #else
            Image(systemName: "arrow.up")
                .roundGlyph(macSize: 13, weight: .bold)
            #endif
        }
        #if os(macOS)
        .buttonStyle(CircleButtonStyle())
        #else
        .buttonStyle(.plain)
        #endif
        .disabled(!canSend)
        .help("Send (Return)")
        .accessibilityLabel("Send")
    }

    @ViewBuilder
    private var attachButton: some View {
        #if os(iOS)
        Menu {
            // Only when UIKit offers the camera and a capture device exists (CameraPicker.isAvailable).
            if CameraPicker.isAvailable {
                Button {
                    openCamera()
                } label: {
                    Label("Take Photo", systemImage: "camera")
                }
            }
            Button {
                showPhotoPicker = true
            } label: {
                Label("Photo Library", systemImage: "photo.on.rectangle")
            }
            Button {
                showFileImporter = true
            } label: {
                Label("Files", systemImage: "folder")
            }
        } label: {
            ComposerIcon(systemName: "plus", tint: .secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Attach")
        #else
        Button {
            showFileImporter = true
        } label: {
            Image(systemName: "paperclip")
                .font(.system(size: 14, weight: .medium))
                .frame(width: 28, height: 28)
                .quietControl()
        }
        .buttonStyle(.plain)
        .help("Attach files, or paste or drop them")
        #endif
    }

    #if os(iOS)
    /// Opens the camera, asking for access the first time; with access off, offers Settings instead.
    private func openCamera() {
        Task {
            if await CameraPicker.requestAccess() {
                showCamera = true
            } else {
                showCameraDenied = true
            }
        }
    }

    /// A photo from the camera joins this composer's attachments, as one picked from Photos does.
    private func addPhoto(_ image: UIImage) {
        let key = key
        Task {
            if let attachment = await CameraPicker.attachment(from: image) {
                store.addAttachments([attachment], to: key)
            } else {
                store.showToast("Couldn't add the photo.")
            }
        }
    }
    #endif

    private var modelOptions: [ModelOption] {
        var options = store.models
        if !currentModel.isEmpty, !options.contains(where: { $0.id == currentModel }) {
            options.append(ModelOption(id: currentModel, label: store.modelLabel(currentModel)))
        }
        return options
    }

    private var effortOptions: [String] {
        var options = store.efforts
        if !currentEffort.isEmpty, !options.contains(currentEffort) { options.append(currentEffort) }
        return options
    }

    private var modelMenu: some View {
        Menu {
            Picker("Model", selection: Binding(get: { currentModel }, set: setModel)) {
                ForEach(modelOptions) { option in
                    Text(option.label).tag(option.id)
                }
            }
            .pickerStyle(.inline)
        } label: {
            MenuChip(title: store.modelLabel(currentModel))
        }
        .menuStyle(.button)
        .composerControlStyle()
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Model for this thread")
    }

    private var effortMenu: some View {
        Menu {
            Picker("Reasoning effort", selection: Binding(get: { currentEffort }, set: setEffort)) {
                ForEach(effortOptions, id: \.self) { effort in
                    Text(Labels.effort(effort)).tag(effort)
                }
            }
            .pickerStyle(.inline)
        } label: {
            MenuChip(title: Labels.effort(currentEffort))
        }
        .menuStyle(.button)
        .composerControlStyle()
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Reasoning effort")
    }

    /// Fast mode for this thread: a bolt and "Fast" (bolt only on iPhone, where the bar is narrow),
    /// highlighted while on.
    private var fastToggle: some View {
        Button {
            setFast(!currentFast)
        } label: {
            #if os(iOS)
            ComposerIcon(systemName: currentFast ? "bolt.fill" : "bolt", tint: currentFast ? Color.brand : .secondary)
                .background(currentFast ? AnyShapeStyle(Color.brand.opacity(0.15)) : AnyShapeStyle(.clear), in: Circle())
                .contentShape(Circle())
            #else
            HStack(spacing: 3) {
                Image(systemName: currentFast ? "bolt.fill" : "bolt")
                    .font(.system(size: 10, weight: .semibold))
                Text("Fast").lineLimit(1).fixedSize()
            }
            .font(.system(size: TypeScale.footnote))
            .padding(.horizontal, 7)
            .frame(height: 22)
            .quietControl(on: currentFast)
            #endif
        }
        .composerControlStyle()
        .help("Fast mode for this thread's next runs")
        .accessibilityLabel("Fast mode")
        .accessibilityValue(currentFast ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }

    private func setFast(_ fast: Bool) {
        switch mode {
        case .thread(let id): store.setFast(fast, for: id)
        case .new, .artifact: newFast = fast
        }
    }

    private func setModel(_ model: String) {
        switch mode {
        case .thread(let id): store.setModel(model, for: id)
        case .new, .artifact: newModel = model
        }
    }

    private func setEffort(_ effort: String) {
        switch mode {
        case .thread(let id): store.setEffort(effort, for: id)
        case .new, .artifact: newEffort = effort
        }
    }

    /// Opens the attachment full size in Quick Look (the panel on the Mac, a sheet on iPhone).
    private func preview(_ attachment: PendingAttachment) {
        Task {
            if let url = await AttachmentPreview.write(attachment) {
                previewURL = url
            } else {
                store.showToast("Couldn't open a preview of \(attachment.name).")
            }
        }
    }

    /// Ends the voice note being recorded or reviewed and sends it.
    private func sendVoice() {
        // Not blocked by a send that is still uploading: the note is already recorded and must not be dropped.
        Task {
            switch await voice.takeClip() {
            case .cancelled:
                break
            case .failed(let message):
                store.showToast(message)
            case .clip(let clip):
                guard let note = PendingAttachment.voiceNote(clip) else {
                    store.showToast("Couldn't read the voice note back.")
                    return
                }
                send(voice: note)
            }
        }
    }

    /// Sends the text and attachments, and a voice note if there is one (a voice-only message has no text).
    private func send(voice note: PendingAttachment? = nil) {
        // A voice note always goes (it is already recorded); anything else waits for the previous send.
        guard note != nil || canSend else { return }
        let original = text
        let server = store.serverURLString
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments + (note.map { [$0] } ?? [])
        let body = trimmed.isEmpty ? (note != nil ? "" : "See the attached file\(files.count == 1 ? "" : "s").") : trimmed
        text = ""
        store.drafts[key] = nil
        store.draftAttachments[key] = nil
        sending = true
        let mode = self.mode
        let model = newModel
        let effort = newEffort
        let fast = newFast
        Task {
            let ok: Bool
            switch mode {
            case .thread(let id):
                ok = await store.send(text: body, attachments: files, to: id)
            case .new(let botID):
                ok = await store.createThread(bot: botID, text: body, model: model, effort: effort, fast: fast, attachments: files, uploadKey: mode.draftKey) != nil
            case .artifact(let id):
                ok = await store.sendArtifactChat(id, text: body, attachments: files, uploadKey: mode.draftKey)
            }
            sending = false
            if ok {
                onSent()
            } else {
                if !trimmed.isEmpty { store.restoreDraft(original, for: mode.draftKey, server: server) }
                store.restoreAttachments(files, for: mode.draftKey, server: server)
            }
        }
    }
}

#if os(iOS)
enum ComposerMetrics {
    /// How far above the panel the chat fades out. The chat leaves this much room under its last
    /// message, so the latest message is never caught in the fade.
    static let fadeHeight: CGFloat = 44
}

/// The page colour at the panel, clear at the top, so the chat dissolves instead of ending in a line.
private struct ComposerFade: View {
    var body: some View {
        let page = Color(.systemBackground)
        LinearGradient(
            stops: [
                .init(color: page.opacity(0), location: 0),
                .init(color: page.opacity(0.5), location: 0.5),
                .init(color: page.opacity(0.85), location: 0.8),
                .init(color: page, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}
#endif

private struct MenuChip: View {
    let title: String

    var body: some View {
        #if os(iOS)
        HStack(spacing: 4) {
            Text(title)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .bold))
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .frame(minHeight: side)
        .contentShape(Capsule())
        #else
        Text("\(title) \(Image(systemName: "chevron.down"))")
            .lineLimit(1)
        .font(.system(size: TypeScale.footnote))
        .padding(.horizontal, 7)
        .frame(height: 22)
        .quietControl()
        #endif
    }

    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var side = 32
    #endif
}

/// An icon control in the composer bar (attach, fast): one size and one weight on iPhone.
private struct ComposerIcon: View {
    let systemName: String
    let tint: Color
    @ScaledMetric(relativeTo: .body) private var side = 32

    var body: some View {
        Image(systemName: systemName)
            .font(.callout.weight(.medium))
            .foregroundStyle(tint)
            .frame(width: side, height: side)
            .contentShape(Rectangle())
    }
}

private extension View {
    /// Composer controls read as quiet text and icons: the label's own colour, not the accent.
    @ViewBuilder
    func composerControlStyle() -> some View {
        #if os(iOS)
        buttonStyle(.plain)
        #else
        buttonStyle(.borderless)
        #endif
    }
}

struct AttachmentChip: View {
    let attachment: PendingAttachment
    /// A Mac capture is flying in to land on the thumbnail, so it stays out of sight until it arrives.
    var isLanding = false
    let onPreview: () -> Void
    let onRemove: () -> Void
    var onCompress: (Bool) -> Void = { _ in }

    var body: some View {
        #if os(iOS)
        if let video = attachment.video {
            videoTile(video)
        } else {
            tile
        }
        #else
        HStack(spacing: 8) {
            // Thumbnail and name open the preview; the remove button beside them doesn't.
            Button(action: onPreview) {
                HStack(spacing: 8) {
                    thumbnail
                        .opacity(isLanding ? 0 : 1)
                        #if os(macOS)
                        // Tells the capture where to land.
                        .background(CaptureLandingReporter(attachmentID: attachment.id))
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                            CaptureFeedback.shared.reportLanding(frame: frame, for: attachment.id)
                        }
                        #endif
                    VStack(alignment: .leading, spacing: 1) {
                        Text(attachment.name)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(sizeText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .frame(maxWidth: 140, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Preview \(attachment.name)")
            #if os(macOS)
            .help("Preview")
            #endif

            if attachment.video != nil {
                Toggle("Compress", isOn: compressBinding)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption)
            }

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(attachment.name)")
        }
        .padding(5)
        .padding(.trailing, 4)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        #endif
    }

    #if os(iOS)
    /// A square thumbnail, as in Messages, with a remove button on its corner. Tapping it opens the preview.
    private var tile: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: onPreview) {
                Group {
                    if attachment.isImage, let image = PlatformImage.image(attachment.data) {
                        image
                            .resizable()
                            .scaledToFill()
                    } else {
                        VStack(spacing: 4) {
                            Image(systemName: "doc.fill")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            Text(attachment.name)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .multilineTextAlignment(.center)
                        }
                        .padding(4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary)
                    }
                }
                .frame(width: tileSide, height: tileSide)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            .padding(.trailing, 8)
            .accessibilityLabel("Preview \(attachment.name)")

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.7))
                    .background(Circle().fill(Color(.systemBackground)).padding(2))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: 4, y: -2)
            .accessibilityLabel("Remove \(attachment.name)")
        }
    }

    @ScaledMetric(relativeTo: .body) private var side = 64
    /// Scales with Dynamic Type, but not so far that a few photos fill a small phone's screen.
    private var tileSide: CGFloat { min(side, 96) }

    private func videoTile(_ video: PendingVideo) -> some View {
        ZStack(alignment: .topTrailing) {
            HStack(spacing: 10) {
                Button(action: onPreview) {
                    VideoPoster(poster: video.poster, duration: video.durationSec, compact: true)
                        .frame(width: tileSide, height: tileSide)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Preview \(attachment.name)")

                VStack(alignment: .leading, spacing: 6) {
                    Text(sizeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Toggle("Compress", isOn: compressBinding)
                        .toggleStyle(.button)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .font(.caption.weight(.medium))
                }
                .padding(.trailing, 14)
            }
            .padding(6)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.top, 8)
            .padding(.trailing, 8)
            .animation(.snappy, value: video.compress)

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.7))
                    .background(Circle().fill(Color(.systemBackground)).padding(2))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: 4, y: -2)
            .accessibilityLabel("Remove \(attachment.name)")
        }
    }
    #endif

    private var compressBinding: Binding<Bool> {
        Binding(get: { attachment.video?.compress ?? false }, set: { onCompress($0) })
    }

    private var sizeText: String {
        guard let video = attachment.video else {
            return ByteCountFormatter.string(fromByteCount: attachment.size, countStyle: .file)
        }
        if video.compress, video.durationSec > 0 {
            let estimate = min(video.size, Int64(Double(VideoCompressor.bitRate + 128_000) / 8 * video.durationSec))
            return "≈ " + ByteCountFormatter.string(fromByteCount: estimate, countStyle: .file)
        }
        return ByteCountFormatter.string(fromByteCount: video.size, countStyle: .file)
    }

    private var thumbnail: some View {
        Group {
            if let video = attachment.video {
                VideoPoster(poster: video.poster, duration: nil, compact: true)
            } else if attachment.isImage, let image = PlatformImage.image(attachment.data) {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "doc.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
