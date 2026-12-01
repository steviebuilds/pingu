import SwiftUI

#if os(iOS)
// The iPhone / iPad settings screen. The Mac has its own window: macOS/MacSettingsView.swift.

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @State private var urlText = ""
    @State private var checking = false
    @State private var checkResult: String?
    @State private var checkOK = false

    var body: some View {
        Form {
            Section {
                TextField("Server URL", text: $urlText, prompt: Text(PinguDefaults.serverURLPrompt))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .onSubmit(save)
                // One action per row, the way Settings lists them.
                Button("Save and Reconnect", action: save)
                    .disabled(urlText.trimmingCharacters(in: .whitespaces) == store.serverURLString)
                if !PinguDefaults.serverURL.isEmpty {
                    Button("Use Default") {
                        urlText = PinguDefaults.serverURL
                        save()
                    }
                    .disabled(store.serverURLString == PinguDefaults.serverURL)
                }
                Button {
                    Task { await check() }
                } label: {
                    HStack {
                        Text("Test Connection")
                        Spacer()
                        if checking { ProgressView() }
                    }
                }
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 8, height: 8)
                        Text(statusText)
                            .foregroundStyle(.secondary)
                    }
                }
                if let checkResult {
                    Label(checkResult, systemImage: checkOK ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(checkOK ? Color.positiveText : Color.red)
                        .font(.callout)
                }
            } header: {
                Text("Server").groupHeader()
            } footer: {
                Text("The app talks to the Pingu server on \(store.serverName) over Tailscale. No tokens: Tailscale says who you are.")
            }

            AppearanceSection()

            Section {
                Toggle("Notify me when a bot needs me", isOn: Binding(
                    get: { store.notificationsEnabled },
                    set: { store.setNotificationsEnabled($0) }
                ))
                LabeledContent("Push") {
                    Text(store.pushStatus.description)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            } header: {
                Text("Notifications").groupHeader()
            }

            Section {
                LabeledContent("App version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–")
                LabeledContent("Server version", value: store.health?.version ?? "–")
                if let user = store.health?.user {
                    LabeledContent("Signed in as", value: user)
                }
            } header: {
                Text("About").groupHeader()
            }
        }
        .formStyle(.grouped)
        .screenTitle("Settings", large: true)
        .onAppear {
            urlText = store.serverURLString
            Task { await check() }
        }
    }

    private var statusColor: Color {
        if store.needsServerURL { .secondary } else if store.serverUpdating { .yellow } else if store.connectionProblem != nil { .orange } else if store.connection == .connected { .green } else { .yellow }
    }

    private var statusText: String {
        if store.needsServerURL { return "No server address yet" }
        if store.serverUpdating { return "Server updating…" }
        if let problem = store.connectionProblem { return problem }
        switch store.connection {
        case .connected:
            if let health = store.health {
                return "Connected via \(health.via ?? "server")"
            }
            return "Connected"
        case .idle, .connecting, .offline: return store.connectionProblem ?? "Connecting…"
        }
    }

    private func save() {
        store.setServerURL(urlText)
        urlText = store.serverURLString
        checkResult = nil
        Task { await check() }
    }

    private func check() async {
        checking = true
        defer { checking = false }
        switch await store.checkHealth() {
        case .success(let health):
            checkOK = health.ok && (health.authorized ?? true)
            if health.authorized == false {
                checkResult = "Server reached, but \(health.user ?? "this device") isn't allowed."
            } else {
                checkResult = "Server \(health.version ?? "") is up" + (health.user.map { " · \($0)" } ?? "")
            }
        case .failure(let error):
            checkOK = false
            checkResult = AppStore.describe(error)
        }
    }
}
#endif
