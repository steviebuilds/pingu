import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Light, Dark or Auto (follow the system). Stored per device in UserDefaults.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case auto, light, dark

    static let storageKey = "appearance"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Auto"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// For `.preferredColorScheme`; nil means follow the system.
    var colorScheme: ColorScheme? {
        switch self {
        case .auto: nil
        case .light: .light
        case .dark: .dark
        }
    }

    /// The saved choice; Auto when nothing (or something unknown) is saved.
    static var stored: AppearanceMode {
        UserDefaults.standard.string(forKey: storageKey).flatMap(AppearanceMode.init(rawValue:)) ?? .auto
    }

    /// Applies the mode to every window of the app, including ones SwiftUI doesn't own
    /// (menu bar panel, Settings, sheets, alerts). Auto clears the override so the system wins again.
    @MainActor
    func apply() {
        #if os(macOS)
        NSApp?.appearance = switch self {
        case .auto: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
        #else
        let style: UIUserInterfaceStyle = switch self {
        case .auto: .unspecified
        case .light: .light
        case .dark: .dark
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows { window.overrideUserInterfaceStyle = style }
        }
        #endif
    }
}
