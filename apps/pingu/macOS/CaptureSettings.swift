import AppKit
import SwiftUI

/// Settings → Capture: the shortcut and how a capture looks and sounds.
struct CapturePane: View {
    @AppStorage(CaptureShortcut.enabledKey) private var enabled = true
    @AppStorage(CaptureKeyPair.key) private var pair = CaptureKeyPair.option
    @AppStorage(CaptureFeedbackSettings.soundKey) private var sound = CaptureSound.whoosh
    @AppStorage(CaptureFeedbackSettings.flashKey) private var flash = true
    @AppStorage(CaptureFeedbackSettings.animationsKey) private var animations = true

    var body: some View {
        SettingsPaneContainer(title: "Capture") {
            SettingsGroup(title: "Shortcut") {
                SettingsRow("Capture shortcut", description: "Hold both \(pair.keyName) keys in any app to put the window you're looking at in the message box.") {
                    Toggle("Capture shortcut", isOn: $enabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                SettingsRow("Shortcut", description: "The Control pair needs a right Control key, which Apple keyboards lack.") {
                    Picker("Shortcut", selection: $pair) {
                        ForEach(CaptureKeyPair.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .disabled(!enabled)
            }
            SettingsGroup(title: "Feedback") {
                SettingsRow("Sound", description: "Plays when a capture starts.") {
                    Picker("Sound", selection: $sound) {
                        ForEach(CaptureSound.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .disabled(!enabled)
                SettingsRow("Flash", description: "A gentle cue on the window you captured.") {
                    Toggle("Flash", isOn: $flash)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                .disabled(!enabled)
                SettingsRow("Animation", description: "The picture flies into the message box; skipped when Reduce Motion is on.") {
                    Toggle("Animation", isOn: $animations)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                .disabled(!enabled)
            }
        }
        .onChange(of: enabled) { _, _ in CaptureShortcut.shared.apply() }
        .onChange(of: pair) { _, _ in CaptureShortcut.shared.apply() }
        .onChange(of: sound) { _, new in CaptureFeedback.shared.preview(new) }
    }
}

/// Settings → Permissions: what macOS has allowed Pingu to do. Read-only, with a way to System Settings.
struct PermissionsPane: View {
    @State private var screenRecording = CapturePermissions.screenRecording
    @State private var accessibility = CapturePermissions.accessibility

    var body: some View {
        SettingsPaneContainer(title: "Permissions") {
            SettingsGroup {
                SettingsRow("Screen Recording", description: "Required for captures.") {
                    HStack(spacing: 10) {
                        StatusBadge(text: screenRecording ? "Allowed" : "Needed", tone: screenRecording ? .good : .caution)
                        if !screenRecording {
                            Button("Open System Settings", action: CapturePermissions.openScreenRecording)
                        }
                    }
                }
                SettingsRow("Accessibility", description: "Optional. Adds the window's text and page address to a capture.") {
                    HStack(spacing: 10) {
                        StatusBadge(text: accessibility ? "Allowed" : "Not allowed", tone: accessibility ? .good : .neutral)
                        if !accessibility {
                            Button("Open System Settings", action: CapturePermissions.openAccessibility)
                        }
                    }
                }
            }
        }
        .onAppear(perform: refresh)
        // Permissions are granted in System Settings, so look again when Pingu comes back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        screenRecording = CapturePermissions.screenRecording
        accessibility = CapturePermissions.accessibility
    }
}
