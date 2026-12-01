import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

private enum IconChoice {
    case unchanged
    case photo(PreparedAvatar)
    case emoji(String)
    /// Drop the photo; an emoji, or else the default icon, shows instead.
    case removePhoto
    /// No photo and no emoji.
    case defaultIcon

    var isUnchanged: Bool {
        if case .unchanged = self { return true }
        return false
    }
}

/// Bot Settings: rename a bot and change its icon (a photo or an emoji). Opened from the sidebar's
/// context menu (right-click on the Mac, long-press on iPhone).
struct BotSettingsView: View {
    let bot: Bot
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    /// The bot's name as the field last took it from the store. While the field still shows it, the name
    /// counts as untouched: a rename from another device replaces it, and Save doesn't send it.
    @State private var shownName: String
    @State private var choice = IconChoice.unchanged
    @State private var existingPhoto: AvatarBitmap?
    @State private var emojiOpen = false
    @State private var emojiText = ""
    /// The last emoji typed or pasted was over the server's 32 bytes and was cleared.
    @State private var emojiTooLong = false
    @State private var preparing = false
    @State private var saving = false
    @State private var failure: String?
    @FocusState private var nameFocused: Bool
    #if os(macOS)
    /// Holds focus when the sheet opens, so the name isn't focused and selected until it is clicked.
    @FocusState private var titleFocused: Bool
    /// The title only holds focus until the sheet opens, so Tab never lands on it afterwards.
    @State private var parkFocus = true
    /// The sheet's own window, so the file panel can open as a sheet on it.
    @State private var hostWindow = HostWindow()
    #else
    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem?
    #endif

    static let nameLimit = 40
    private static let commonEmoji = [
        "🦊", "🐱", "🐶", "🐼", "🐨", "🦁", "🐯", "🐸", "🐵", "🦉",
        "🐙", "🦄", "🐝", "🦋", "🐢", "🦈", "🚀", "⭐", "🔥", "💡",
        "🎯", "🧠", "🤖", "👾", "🎨", "📈", "🛠️", "📬", "🌱", "🌈",
    ]

    init(bot: Bot) {
        self.bot = bot
        _name = State(initialValue: bot.name)
        _shownName = State(initialValue: bot.name)
        _existingPhoto = State(initialValue: bot.avatarVersion.flatMap { BotAvatarCache.shared.cached(botID: bot.id, version: $0) })
    }

    // MARK: What the preview shows

    private var botHasEmoji: Bool { !(bot.emoji ?? "").isEmpty && bot.emoji != BotIcon.defaultEmoji }

    private var previewEmoji: String? {
        switch choice {
        case .emoji(let emoji): emoji
        case .defaultIcon: nil
        case .unchanged, .photo, .removePhoto: bot.emoji
        }
    }

    private var previewPhoto: AvatarBitmap? {
        switch choice {
        case .photo(let photo): photo.bitmap
        case .unchanged: bot.avatarVersion == nil ? nil : existingPhoto
        case .emoji, .removePhoto, .defaultIcon: nil
        }
    }

    private var showsPhoto: Bool {
        switch choice {
        case .photo: true
        case .unchanged: bot.avatarVersion != nil
        case .emoji, .removePhoto, .defaultIcon: false
        }
    }

    private var showsEmoji: Bool {
        guard let emoji = previewEmoji else { return false }
        return !emoji.isEmpty && emoji != BotIcon.defaultEmoji
    }

    // MARK: Saving

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var nameEdited: Bool { trimmedName != shownName }

    private var hasChanges: Bool { (nameEdited && trimmedName != bot.name) || !choice.isUnchanged }

    /// The server counts Unicode code points, not characters.
    private var nameFits: Bool { trimmedName.unicodeScalars.count <= Self.nameLimit }

    private var canSave: Bool {
        !saving && !preparing && !trimmedName.isEmpty && nameFits && hasChanges
    }

    private func save() {
        guard canSave else { return }
        // Worked out against the bot as it is now: another device may have changed it since the sheet opened.
        let live = store.bot(bot.id) ?? bot
        let liveHasPhoto = live.avatarVersion != nil
        let liveHasEmoji = !(live.emoji ?? "").isEmpty && live.emoji != BotIcon.defaultEmoji
        var emoji = PatchField<String>.unchanged
        var avatar = PatchField<PreparedAvatar>.unchanged
        var iconChanged = false
        switch choice {
        case .unchanged:
            break
        case .photo(let photo):
            avatar = .set(photo)
            iconChanged = true
        case .emoji(let value):
            if value != live.emoji {
                emoji = .set(value)
                iconChanged = true
            }
            if liveHasPhoto {
                avatar = .clear
                iconChanged = true
            }
        case .removePhoto:
            if liveHasPhoto {
                avatar = .clear
                iconChanged = true
            }
        case .defaultIcon:
            if liveHasEmoji {
                emoji = .clear
                iconChanged = true
            }
            if liveHasPhoto {
                avatar = .clear
                iconChanged = true
            }
        }
        let newName = !nameEdited || trimmedName == live.name ? nil : trimmedName
        if newName == nil, !iconChanged {
            dismiss()
            return
        }
        saving = true
        failure = nil
        Task {
            do {
                try await store.updateBot(id: bot.id, name: newName, emoji: emoji, avatar: avatar)
                dismiss()
            } catch {
                failure = AppStore.describe(error)
                saving = false
            }
        }
    }

    // MARK: Picking

    private func pickEmoji(_ emoji: String) {
        emojiText = emoji
        choice = (emoji == bot.emoji && bot.avatarVersion == nil) ? .unchanged : .emoji(emoji)
    }

    /// The server takes an emoji of at most this many UTF-8 bytes.
    static let emojiByteLimit = 32

    /// The last emoji in what was typed or pasted, in the form the server accepts: a lone symbol that
    /// shows as an emoji by default has no trailing variation selector.
    private static func lastEmoji(in text: String) -> String? {
        guard let last = text.last(where: \.isEmojiSymbol) else { return nil }
        var scalars = Array(last.unicodeScalars)
        if scalars.count == 2, scalars[1].value == 0xFE0F, scalars[0].properties.isEmojiPresentation {
            scalars.removeLast()
        }
        var emoji = ""
        emoji.unicodeScalars.append(contentsOf: scalars)
        return emoji
    }

    private func useDefaultIcon() {
        emojiText = ""
        choice = (bot.avatarVersion != nil || botHasEmoji) ? .defaultIcon : .unchanged
    }

    /// The Mac picks a file; iPhone picks from the photo library.
    private func chooseFile() {
        #if os(macOS)
        // The menu is still closing when its action runs; the panel opens on the next turn.
        DispatchQueue.main.async { openPhotoPanel() }
        #else
        showPhotoPicker = true
        #endif
    }

    private func removePhoto() {
        choice = bot.avatarVersion != nil ? .removePhoto : .unchanged
    }

    /// Crops and resizes off the main actor, then shows the result as the pending icon.
    private func prepare(_ read: @escaping @Sendable () throws -> Data) {
        preparing = true
        failure = nil
        Task {
            do {
                let photo = try await Task.detached(priority: .userInitiated) { try AvatarPreparer.prepare(read()) }.value
                emojiText = ""
                choice = .photo(photo)
            } catch {
                failure = error.localizedDescription
            }
            preparing = false
        }
    }

    #if os(macOS)
    /// An open panel as a sheet on this sheet, so it belongs to the right window and is ours to report on.
    private func openPhotoPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a photo for this bot"
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            importPhoto(.success(url))
        }
        if let window = hostWindow.window ?? NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    private func importPhoto(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            prepare {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try Data(contentsOf: url)
            }
        case .failure(let error):
            failure = error.localizedDescription
        }
    }
    #endif

    // MARK: Views

    var body: some View {
        content
            .task(id: bot.avatarVersion) {
                guard let version = bot.avatarVersion else {
                    existingPhoto = nil
                    return
                }
                existingPhoto = await store.loadAvatar(botID: bot.id, version: version) ?? existingPhoto
            }
            #if os(macOS)
            .background(WindowReader(host: hostWindow))
            #else
            .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                photoItem = nil
                preparing = true
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self) else {
                        failure = "Couldn't read that photo."
                        preparing = false
                        return
                    }
                    prepare { data }
                }
            }
            #endif
            #if DEBUG && os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: .pinguDebugPickPhoto)) { note in
                if let path = note.object as? String { importPhoto(.success(URL(fileURLWithPath: path))) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .pinguDebugFocusName)) { _ in nameFocused = true }
            .onReceive(NotificationCenter.default.publisher(for: .pinguDebugBotSheet)) { note in
                // `emoji:<text>` types into the emoji field (opening it), `name:<text>` into the name, `save` presses Save.
                guard let command = note.object as? String else { return }
                if command == "save" { save() }
                if command.hasPrefix("emoji:") {
                    // The field must be on screen first, or setting its text doesn't count as a change.
                    let text = String(command.dropFirst(6))
                    emojiOpen = true
                    Task { try? await Task.sleep(for: .milliseconds(400)); emojiText = text }
                }
                if command.hasPrefix("name:") { name = String(command.dropFirst(5)) }
            }
            #endif
            .onChange(of: bot.name) { _, live in
                if !nameEdited { name = live }
                shownName = live
            }
            .onChange(of: name) { _, value in
                // Whole characters come off the end until the code-point count fits.
                guard value.unicodeScalars.count > Self.nameLimit else { return }
                var shorter = value
                while shorter.unicodeScalars.count > Self.nameLimit { shorter.removeLast() }
                name = shorter
            }
            .interactiveDismissDisabled(saving)
            #if DEBUG
            .task { await debugSetup() }
            #endif
    }

    @ViewBuilder
    private var content: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            form
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.accentFill)
                    .disabled(!canSave)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
        .frame(width: 360)
        .onAppear { titleFocused = true }
        .onChange(of: nameFocused) { _, focused in if focused { parkFocus = false } }
        #else
        NavigationStack {
            ScrollView { form }
                .scrollBounceBehavior(.basedOnSize)
                .navigationTitle("Bot Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }.disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if saving {
                            ProgressView()
                        } else {
                            Button("Save") { save() }.disabled(!canSave)
                        }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        #endif
    }

    private var form: some View {
        VStack(spacing: 16) {
            #if os(macOS)
            Text("Bot Settings").font(.headline)
                .focusable(parkFocus)
                .focusEffectDisabled()
                .focused($titleFocused)
                .accessibilityAddTraits(.isHeader)
            #endif
            avatarButton
            if emojiOpen { emojiPicker }
            nameField
            if let failure {
                Text(failure)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        #if os(macOS)
        .padding(EdgeInsets(top: 22, leading: 24, bottom: 18, trailing: 24))
        #else
        .padding(EdgeInsets(top: 12, leading: 20, bottom: 20, trailing: 20))
        #endif
    }

    @ViewBuilder
    private var nameField: some View {
        #if os(macOS)
        // A plain "Name:" row like any macOS sheet. Nothing is focused on open, so no ring and no selection until it is clicked.
        Form {
            TextField("Name:", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onSubmit { save() }
                .disabled(saving)
        }
        .formStyle(.columns)
        #else
        VStack(alignment: .leading, spacing: 6) {
            Text("Name").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .submitLabel(.done)
                .onSubmit { save() }
                .disabled(saving)
        }
        #endif
    }

    /// The icon with its pencil badge.
    private var avatarArtwork: some View {
        ZStack(alignment: .bottomTrailing) {
            BotArtwork(botID: bot.id, emoji: previewEmoji, image: previewPhoto, size: 88)
                .overlay { if preparing { ProgressView().padding(26).background(.ultraThinMaterial, in: Circle()) } }
            Image(systemName: "pencil.circle.fill")
                .font(.system(size: 26))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, Color.accentFill)
                .background(Circle().fill(.background).padding(2))
                .offset(x: 4, y: 4)
        }
        .frame(width: 88, height: 88)
    }

    #if os(macOS)
    /// The icon and badge are the menu's label, so a click anywhere on either opens it. (A see-through label
    /// under `.borderlessButton` shrinks to a few points at the centre, which is all that used to respond.)
    private var avatarButton: some View {
        Menu { iconMenuItems } label: {
            avatarArtwork.padding(4).contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(saving)
        .accessibilityLabel("Change icon")
    }
    #else
    /// A see-through menu sits over the icon; on iPhone its label keeps its size.
    private var avatarButton: some View {
        avatarArtwork.overlay { iconMenu }
    }
    #endif

    @ViewBuilder
    private var iconMenuItems: some View {
        Button { chooseFile() } label: { Label("Choose Photo…", systemImage: "photo") }
        Button {
            withAnimation(.snappy) { emojiOpen = true }
        } label: { Label("Choose Emoji…", systemImage: "face.smiling") }
        if showsPhoto {
            Button { removePhoto() } label: { Label("Remove Photo", systemImage: "trash") }
        }
        if showsPhoto || showsEmoji {
            Button { useDefaultIcon() } label: { Label("Use Default Icon", systemImage: "arrow.uturn.backward") }
        }
    }

    #if os(iOS)
    private var iconMenu: some View {
        Menu { iconMenuItems } label: {
            Color.clear.frame(width: 88, height: 88).contentShape(Circle())
        }
        .menuIndicator(.hidden)
        .disabled(saving)
        .accessibilityLabel("Change icon")
    }
    #endif

    private var emojiPicker: some View {
        VStack(spacing: 10) {
            TextField("Type or paste an emoji", text: $emojiText)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.center)
                .onChange(of: emojiText) { _, text in
                    let found = Self.lastEmoji(in: text)
                    let emoji = found.flatMap { $0.utf8.count <= Self.emojiByteLimit ? $0 : nil } ?? ""
                    // Clearing the field below comes back here with no text: the note stays until something else is typed.
                    if !text.isEmpty { emojiTooLong = found != nil && emoji.isEmpty }
                    if emoji != text { emojiText = emoji }
                    if emoji.isEmpty {
                        if case .emoji = choice { choice = .unchanged }
                    } else if case .emoji(let current) = choice, current == emoji {
                        return
                    } else {
                        pickEmoji(emoji)
                    }
                }
            if emojiTooLong {
                Text("That emoji is too long to use as an icon. Try a simpler one, such as one without a skin tone or several people.")
                    .font(.caption)
                    .foregroundStyle(Color.cautionText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 6), spacing: 4) {
                ForEach(Self.commonEmoji, id: \.self) { emoji in
                    let selected: Bool = { if case .emoji(let current) = choice { return current == emoji }; return false }()
                    Button { pickEmoji(emoji) } label: {
                        Text(emoji)
                            .font(.title2)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .background(selected ? Color.brand.opacity(0.25) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(emoji)
                }
            }
        }
        .disabled(saving)
        .transition(.opacity)
    }

    #if DEBUG
    /// Screenshots: `-PinguDebugBotPendingPhoto <path>` starts with that photo picked, and
    /// `-PinguDebugBotEmojiOpen YES` with the emoji grid open.
    private func debugSetup() async {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "PinguDebugBotEmojiOpen") { emojiOpen = true }
        if let path = defaults.string(forKey: "PinguDebugBotPendingPhoto") {
            prepare { try Data(contentsOf: URL(fileURLWithPath: path)) }
        }
    }
    #endif
}

#if os(macOS)
/// Holds a view's window; a class so that filling it in doesn't redraw the view.
final class HostWindow {
    weak var window: NSWindow?
}

/// Finds the window a view is in (the Bot Settings sheet, a question card's field).
struct WindowReader: NSViewRepresentable {
    let host: HostWindow

    func makeNSView(context: Context) -> NSView { Reader(host: host) }

    func updateNSView(_ view: NSView, context: Context) {}

    /// Fills the host in whenever the view moves to a window, so a view laid out before it has one still finds it.
    private final class Reader: NSView {
        let host: HostWindow

        init(host: HostWindow) {
            self.host = host
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            host.window = window
        }
    }
}
#endif

private extension Character {
    /// True for an emoji (a flag, a keycap or a skin-toned person count as one), not for a plain digit or letter.
    var isEmojiSymbol: Bool {
        unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }
    }
}

#if DEBUG && os(macOS)
extension Notification.Name {
    /// Debug hooks `pickphoto <path>` and `focusname`, for testing Bot Settings without a person at the Mac.
    static let pinguDebugPickPhoto = Notification.Name("PinguDebugPickPhoto")
    static let pinguDebugFocusName = Notification.Name("PinguDebugFocusName")
    /// Debug hook `botsheet <command>`.
    static let pinguDebugBotSheet = Notification.Name("PinguDebugBotSheet")
}
#endif
