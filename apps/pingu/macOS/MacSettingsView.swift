import AppKit
import SwiftUI

/// The panes of the Mac Settings window, in sidebar order.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general, appearance, notifications, bots, capture, permissions, about

    static let storageKey = "settingsPane"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .notifications: "Notifications"
        case .bots: "Bots"
        case .capture: "Capture"
        case .permissions: "Permissions"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .notifications: "bell.badge"
        case .bots: "person.2"
        case .capture: "camera.viewfinder"
        case .permissions: "hand.raised"
        case .about: "info.circle"
        }
    }

    /// Words the sidebar search matches besides the title: the pane's row titles and descriptions.
    var keywords: String {
        switch self {
        case .general: "server url address connection status test reconnect default tailscale signed in account user identity"
        case .appearance: "theme auto light dark colour color mode system"
        case .notifications: "alerts push banner needs you failed run replies quiet menu bar icon"
        case .bots: "bot crew chief of staff leads name rename icon avatar photo picture emoji"
        case .capture: "shortcut hold option control keys key sound whoosh click flash animation reduce motion window message box"
        case .permissions: "screen recording accessibility allowed needed system settings privacy text page address"
        case .about: "version build app server"
        }
    }

    func matches(_ query: String) -> Bool {
        let terms = query.lowercased().split(separator: " ")
        let haystack = (title + " " + keywords).lowercased()
        return terms.allSatisfy { haystack.contains($0) }
    }
}

/// The Mac Settings window: a sidebar of sections on the left and one pane on the right, like System Settings.
struct MacSettingsView: View {
    @Environment(AppStore.self) private var store
    @AppStorage(SettingsPane.storageKey) private var storedPane = SettingsPane.general.rawValue
    @State private var query = ""
    @State private var connection = ConnectionCheck()
    @FocusState private var sidebarFocused: Bool

    /// The pane the user last chose, remembered between launches.
    private var stored: SettingsPane { SettingsPane(rawValue: storedPane) ?? .general }
    /// The pane on show. While a search hides the remembered pane, the first match is shown instead,
    /// without overwriting the remembered one; clearing the search brings it back.
    private var selected: SettingsPane {
        visible.contains(stored) ? stored : (visible.first ?? stored)
    }
    private var visible: [SettingsPane] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? SettingsPane.allCases : SettingsPane.allCases.filter { $0.matches(trimmed) }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
        } detail: {
            pane
                .navigationTitle(selected.title)
        }
        .toolbar(removing: .sidebarToggle)
        .toolbar(removing: .title)
        // Return in the search chooses the pane on show (the first match) and puts the keyboard in the list, as the
        // thread search does. Here, not on the list: the split view draws the search field outside the list.
        .onSubmit(of: .search) {
            storedPane = selected.rawValue
            sidebarFocused = true
        }
        .background(SettingsWindowSetup())
        .frame(minWidth: 720, idealWidth: 900, maxWidth: .infinity, minHeight: SettingsWindowMetrics.minLayoutHeight, idealHeight: 640, maxHeight: .infinity)
        // A fresh check is only the latest word until the live connection says something new. Cleared here,
        // not in the General pane, so a stale "Connected" can't survive a visit to another pane.
        .onChange(of: store.connection) { _, _ in connection.outcome = nil }
        .onChange(of: store.serverUpdating) { _, _ in connection.outcome = nil }
        .onChange(of: store.connectionProblem) { _, _ in connection.outcome = nil }
        .onAppear {
            connection.refresh(store: store)
            // The list, not the URL field, holds the keyboard focus, so nothing is selected and ↑ / ↓ work at once.
            DispatchQueue.main.async { sidebarFocused = true }
        }
    }

    private var sidebar: some View {
        List(selection: Binding<SettingsPane?>(
            get: { selected },
            set: { if let pane = $0 { storedPane = pane.rawValue } }
        )) {
            group("Pingu", [.general, .appearance, .notifications, .bots])
            group("This Mac", [.capture, .permissions])
            group(nil, [.about])
        }
        .focused($sidebarFocused)
        .searchable(text: $query, placement: .sidebar, prompt: "Search")
        .overlay {
            if visible.isEmpty { ContentUnavailableView.search(text: query) }
        }
    }

    @ViewBuilder
    private func group(_ name: String?, _ panes: [SettingsPane]) -> some View {
        let shown = panes.filter(visible.contains)
        if !shown.isEmpty {
            Section {
                ForEach(shown) { pane in
                    Label(pane.title, systemImage: pane.symbol).tag(pane)
                }
            } header: {
                if let name { Text(name) }
            }
        }
    }

    @ViewBuilder
    private var pane: some View {
        switch selected {
        case .general: GeneralPane(connection: connection)
        case .appearance: AppearancePane()
        case .notifications: NotificationsPane()
        case .bots: BotsPane()
        case .capture: CapturePane()
        case .permissions: PermissionsPane()
        case .about: AboutPane()
        }
    }
}

// MARK: - Building blocks

/// A pane: a bold title, then its content, scrolling when the window is short.
struct SettingsPaneContainer<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                Text(title)
                    .font(.title2.weight(.bold))
                content
            }
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 32)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The title sits level with the traffic lights; longer panes scroll up under the title bar.
        .ignoresSafeArea(.container, edges: .top)
    }
}

/// The Settings window's size limits. SwiftUI sets the window's minimum content height to the frame's
/// minimum plus the title bar, so the frame asks for the difference and the window ends up at 480.
enum SettingsWindowMetrics {
    static let minContentHeight: CGFloat = 480
    static let titleBarHeight: CGFloat = 52
    static var minLayoutHeight: CGFloat { minContentHeight - titleBarHeight }
}

/// Keeps the Settings window resizable (SwiftUI's Settings window has come up fixed-size and resets it as
/// panes change) and in the unified toolbar style. Watches only while the window is open: it re-checks after
/// each window update and when the window becomes key, and lets go when the window closes or the view leaves it.
private struct SettingsWindowSetup: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Anchor() }
    func updateNSView(_ view: NSView, context: Context) { (view as? Anchor)?.arm() }

    private final class Anchor: NSView {
        /// Watches the style mask for as long as the view is in its window. SwiftUI resets the mask when the
        /// window is closed and reopened (the window object is reused and nothing else says so, least of all
        /// when it doesn't become key), so this is what puts `.resizable` back.
        private var maskObservation: NSKeyValueObservation?
        /// The per-update watch (toolbar style, anything else SwiftUI resets mid-flight); runs only while the
        /// window is open and is dropped when it closes.
        private var watchTokens: [NSObjectProtocol] = []
        private weak var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { disarm() } else { arm() }
        }

        deinit {
            watchTokens.forEach(NotificationCenter.default.removeObserver)
        }

        /// Idempotent: sets the window up now and makes sure it is being watched.
        func arm() {
            guard let window else { return }
            apply()
            let center = NotificationCenter.default
            if observedWindow !== window {
                disarm()
                observedWindow = window
                maskObservation = window.observe(\.styleMask, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.arm() }
                }
            }
            if watchTokens.isEmpty {
                watchTokens.append(center.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                })
                watchTokens.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.stopWatching() }
                })
            }
        }

        private func stopWatching() {
            watchTokens.forEach(NotificationCenter.default.removeObserver)
            watchTokens = []
        }

        /// The view left its window: let go of everything.
        private func disarm() {
            stopWatching()
            maskObservation?.invalidate()
            maskObservation = nil
            observedWindow = nil
        }

        private func apply() {
            guard let window else { return }
            if window.toolbarStyle != .unified { window.toolbarStyle = .unified }
            if !window.styleMask.contains(.resizable) { window.styleMask.insert(.resizable) }
        }
    }
}

/// A small heading with its rows beneath, a hairline between them and none around.
struct SettingsGroup<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let title {
                Text(title)
                    .font(.headline)
                    .padding(.bottom, 2)
            }
            VStack(spacing: 0) {
                Group(subviews: content) { subviews in
                    ForEach(Array(subviews.enumerated()), id: \.offset) { index, subview in
                        if index > 0 { Divider() }
                        subview
                    }
                }
            }
        }
    }
}

/// One setting: its name and a short description on the left, the control on the right.
struct SettingsRow<Detail: View, Control: View>: View {
    let title: String
    var alignment: VerticalAlignment = .center
    @ViewBuilder var detail: Detail
    @ViewBuilder var control: Control

    var body: some View {
        HStack(alignment: alignment, spacing: 24) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                detail
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            // The control keeps its size; the description gives way and wraps.
            control.layoutPriority(1)
        }
        .padding(.vertical, 14)
    }
}

extension SettingsRow where Detail == Text {
    init(_ title: String, description: String, alignment: VerticalAlignment = .center, @ViewBuilder control: () -> Control) {
        self.init(title: title, alignment: alignment, detail: { Text(description) }, control: control)
    }
}

/// A read-only value that can't be mistaken for a control.
struct StatusBadge: View {
    enum Tone { case good, caution, neutral }
    let text: String
    var tone: Tone = .neutral

    var body: some View {
        Text(text)
            .font(.callout.weight(.medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(background, in: Capsule())
    }

    private var foreground: Color {
        switch tone {
        case .good: .positiveText
        case .caution: .cautionText
        case .neutral: .secondary
        }
    }

    private var background: Color {
        switch tone {
        case .good: Color.green.opacity(0.16)
        case .caution: Color.orange.opacity(0.16)
        case .neutral: Color.secondary.opacity(0.14)
        }
    }
}

// MARK: - Connection check

/// The result of "Test" and the server URL being edited. Lives in the window, so switching panes keeps both.
@MainActor
@Observable
final class ConnectionCheck {
    enum Outcome: Equatable {
        case ok(version: String?)
        case notAllowed(String)
        case failed(String)
    }

    var urlText = ""
    var checking = false
    var outcome: Outcome?
    /// The URL last copied from the store; the text field counts as edited when it differs.
    private var baseline = ""
    /// Bumped by every check and every save; an older check's answer is dropped.
    private var generation = 0

    /// On every appearance: look at the server again, and show the store's URL unless the user is mid-edit.
    func refresh(store: AppStore) {
        if urlText == baseline { urlText = store.serverURLString }
        baseline = store.serverURLString
        Task { await run(store: store) }
    }

    func save(store: AppStore) {
        generation += 1
        store.setServerURL(urlText)
        urlText = store.serverURLString
        baseline = urlText
        outcome = nil
        Task { await run(store: store) }
    }

    func run(store: AppStore) async {
        generation += 1
        let mine = generation
        checking = true
        let result = await store.checkHealth()
        // A newer check or a save has started since; its answer is the one to show, and it clears `checking`.
        guard mine == generation else { return }
        checking = false
        switch result {
        case .success(let health):
            if health.authorized == false {
                outcome = .notAllowed(health.user ?? "this Mac")
            } else if health.ok {
                outcome = .ok(version: health.version)
            } else {
                outcome = .failed("The server answered, but says it isn't ready.")
            }
        case .failure(let error):
            outcome = .failed(AppStore.describe(error))
        }
    }
}

// MARK: - Panes

private struct GeneralPane: View {
    @Environment(AppStore.self) private var store
    @Bindable var connection: ConnectionCheck

    private var typed: String { connection.urlText.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        SettingsPaneContainer(title: "General") {
            SettingsGroup(title: "Server") {
                SettingsRow("Server URL", description: "The Pingu server this app connects to.", alignment: .top) {
                    VStack(alignment: .trailing, spacing: 10) {
                        TextField("Server URL", text: $connection.urlText, prompt: Text(PinguDefaults.serverURLPrompt))
                            .textFieldStyle(.roundedBorder)
                            .labelsHidden()
                            .autocorrectionDisabled()
                            .frame(minWidth: 220, idealWidth: 300, maxWidth: 300)
                            .onSubmit(save)
                        HStack(spacing: 8) {
                            if !PinguDefaults.serverURL.isEmpty {
                                Button("Use Default") {
                                    connection.urlText = PinguDefaults.serverURL
                                    save()
                                }
                                .disabled(store.serverURLString == PinguDefaults.serverURL && typed == PinguDefaults.serverURL)
                            }
                            Button("Save and Reconnect", action: save)
                                .buttonStyle(.borderedProminent)
                                .tint(Color.accentFill)
                                .disabled(typed == store.serverURLString)
                        }
                    }
                }
                SettingsRow(title: "Connection") {
                    HStack(spacing: 7) {
                        Circle().fill(status.dot).frame(width: 8, height: 8)
                        Text(status.text).foregroundStyle(status.colour)
                    }
                } control: {
                    Button {
                        Task { await connection.run(store: store) }
                    } label: {
                        if connection.checking {
                            ProgressView().controlSize(.small).frame(width: 34)
                        } else {
                            Text("Test").frame(width: 34)
                        }
                    }
                    .disabled(connection.checking)
                }
            }
            SettingsGroup(title: "Account") {
                SettingsRow("Signed in as", description: "Tailscale tells the server who you are.") {
                    Text(store.health?.user ?? "–")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func save() { connection.save(store: store) }

    /// One status: the fresh check when there is one, otherwise what the store knows.
    private var status: (dot: Color, text: String, colour: Color) {
        if connection.checking { return (.secondary, "Checking…", .secondary) }
        switch connection.outcome {
        case .failed(let message): return (.red, message, .red)
        case .notAllowed(let user): return (.red, "Reached the server, but \(user) isn't allowed", .red)
        case .ok(let version): return (.green, connected(version), .positiveText)
        case nil: break
        }
        if store.needsServerURL { return (.secondary, "No server address yet", .secondary) }
        if store.serverUpdating { return (.yellow, "Server updating…", .secondary) }
        if let problem = store.connectionProblem { return (.orange, problem, .cautionText) }
        if store.connection == .connected { return (.green, connected(store.health?.version), .positiveText) }
        return (.yellow, "Connecting…", .secondary)
    }

    private func connected(_ version: String?) -> String {
        version.map { "Connected · server \($0)" } ?? "Connected"
    }
}

private struct AppearancePane: View {
    @AppStorage(AppearanceMode.storageKey) private var raw = AppearanceMode.auto.rawValue

    var body: some View {
        SettingsPaneContainer(title: "Appearance") {
            SettingsGroup {
                SettingsRow("Theme", description: "Auto follows the system setting on this Mac.") {
                    Picker("Theme", selection: Binding(
                        get: { AppearanceMode(rawValue: raw) ?? .auto },
                        set: { raw = $0.rawValue }
                    )) {
                        ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
        }
        .onChange(of: raw) { _, _ in AppearanceMode.stored.apply() }
    }
}

/// Every bot the server lists, each with a button that opens its Bot Settings (name and icon) as a sheet on this
/// window, so Settings stays where it is.
private struct BotsPane: View {
    @Environment(AppStore.self) private var store
    @State private var editing: EditedBot?

    private struct EditedBot: Identifiable {
        let id: String
    }

    var body: some View {
        SettingsPaneContainer(title: "Bots") {
            SettingsGroup {
                ForEach(store.bots) { bot in
                    HStack(spacing: 12) {
                        BotAvatar(botID: bot.id, size: 32)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(bot.name)
                            if let description = bot.description, !description.isEmpty {
                                Text(description)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)
                        Button("Bot Settings…") { editing = EditedBot(id: bot.id) }
                            .layoutPriority(1)
                    }
                    .padding(.vertical, 10)
                }
            }
        }
        .sheet(item: $editing) { edited in
            if let bot = store.bot(edited.id) {
                BotSettingsView(bot: bot)
            } else {
                // The bot has gone from the server's list: close rather than show a blank sheet.
                Color.clear.onAppear { editing = nil }
            }
        }
    }
}

private struct NotificationsPane: View {
    @Environment(AppStore.self) private var store
    @AppStorage("showMenuBarExtra") private var showMenuBar = true

    var body: some View {
        SettingsPaneContainer(title: "Notifications") {
            SettingsGroup {
                SettingsRow("Alerts", description: "A banner and a push when a bot needs you or a run fails. Plain replies arrive quietly.") {
                    Toggle("Alerts", isOn: Binding(
                        get: { store.notificationsEnabled },
                        set: { store.setNotificationsEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                SettingsRow("Push", description: pushDescription) {
                    StatusBadge(text: pushLabel, tone: pushTone)
                }
                SettingsRow("Menu bar icon", description: "Keeps Pingu one click away when its window is closed.") {
                    Toggle("Menu bar icon", isOn: $showMenuBar)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }
        }
    }

    private var pushLabel: String {
        switch store.pushStatus {
        case .off: "Off"
        case .waitingForToken: "Waiting for Apple"
        case .registering: "Registering…"
        case .registered: "On"
        case .serverNotReady: "Not confirmed"
        case .failed: "Not registered"
        }
    }

    private var pushTone: StatusBadge.Tone {
        switch store.pushStatus {
        case .registered: .good
        case .serverNotReady, .failed: .caution
        case .off, .waitingForToken, .registering: .neutral
        }
    }

    private var pushDescription: String {
        switch store.pushStatus {
        case .failed(let message): "Alerts still arrive while Pingu is open. \(message)"
        case .serverNotReady: "Registered, but the server hasn't confirmed it can send yet."
        default: "Lets the server alert this Mac even when Pingu is closed."
        }
    }
}

private struct AboutPane: View {
    @Environment(AppStore.self) private var store

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "–"
        guard let build = info?["CFBundleVersion"] as? String else { return version }
        return "\(version) (\(build))"
    }

    var body: some View {
        SettingsPaneContainer(title: "About") {
            SettingsGroup {
                SettingsRow("App version", description: "This copy of Pingu.") {
                    Text(appVersion).foregroundStyle(.secondary).textSelection(.enabled)
                }
                SettingsRow("Server version", description: "The Pingu server you're connected to.") {
                    Text(store.health?.version ?? "–").foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
    }
}
