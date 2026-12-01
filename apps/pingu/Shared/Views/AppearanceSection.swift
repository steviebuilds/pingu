import SwiftUI

/// Settings → Appearance. The choice applies at once to every window and is remembered on this device.
struct AppearanceSection: View {
    @AppStorage(AppearanceMode.storageKey) private var raw = AppearanceMode.auto.rawValue

    var body: some View {
        Section {
            Picker("Theme", selection: Binding(
                get: { AppearanceMode(rawValue: raw) ?? .auto },
                set: { raw = $0.rawValue }
            )) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Appearance").groupHeader()
        } footer: {
            Text("Auto follows the system setting on this device.")
        }
        .onChange(of: raw) { _, _ in AppearanceMode.stored.apply() }
    }
}
