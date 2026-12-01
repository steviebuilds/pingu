import SwiftUI

struct ServerAddressPrompt: View {
    @Environment(AppStore.self) private var store
    @State private var address = ""

    private var typed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ContentUnavailableView {
            Label("Enter your server address", systemImage: "server.rack")
        } description: {
            Text("Pingu connects to your own Pingu server. Enter its address below; you can change it later in Settings.")
        } actions: {
            VStack(spacing: 10) {
                TextField("Server URL", text: $address, prompt: Text(PinguDefaults.serverURLPrompt))
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    #endif
                    .onSubmit(connect)
                    .frame(maxWidth: 320)
                    .accessibilityIdentifier("serverAddressField")
                Button("Connect", action: connect)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.accentFill)
                    .disabled(typed.isEmpty)
            }
        }
    }

    private func connect() {
        guard !typed.isEmpty else { return }
        // external: URL parses "my-server:7470" as scheme "my-server", so a bare host:port needs https:// in front.
        store.setServerURL(typed.contains("://") ? typed : "https://" + typed)
    }
}
