import AppKit
import SwiftUI

final class PinguAppDelegate: NSObject, NSApplicationDelegate {
    private var appearanceObserver: NSObjectProtocol?
    private var presenceMonitor: PresenceMonitor?

    func applicationWillFinishLaunching(_ notification: Notification) {
        OverlayScrollers.apply()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // NSApp.appearance covers every window, including Settings and the menu bar panel.
        // `.preferredColorScheme` alone doesn't reliably go back to the system setting on the Mac.
        var applied = AppearanceMode.stored
        applied.apply()
        appearanceObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let mode = AppearanceMode.stored
                guard mode != applied else { return }
                applied = mode
                mode.apply()
            }
        }
        AppStore.shared.start()
        presenceMonitor = PresenceMonitor(store: AppStore.shared)
        presenceMonitor?.start()
        CaptureShortcut.shared.onTrigger = { CaptureCoordinator.shared.capture() }
        CaptureShortcut.shared.apply()
        ComposerTextView.watchPresses()
        #if DEBUG
        DebugHooks.installIfEnabled(store: AppStore.shared)
        #endif
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AppStore.shared.didRegisterForPush(token: deviceToken)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AppStore.shared.didFailToRegisterForPush(error)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let artifacts = AppStore.shared.artifacts
        guard artifacts.hasEditors else { return .terminateNow }
        Task { @MainActor in
            await artifacts.flushAll(within: 3)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppStore.shared.artifacts.persistAll()
        presenceMonitor?.stopForQuit()
        AppStore.shared.saveCacheNow()
        AppStore.shared.saveDraftsNow()
    }

    /// Closing the window keeps Pingu in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { AppStore.shared.showMainWindow?() }
        return true
    }
}

@main
struct PinguMacApp: App {
    @NSApplicationDelegateAdaptor(PinguAppDelegate.self) private var appDelegate
    @State private var store = AppStore.shared
    @AppStorage("showMenuBarExtra") private var showMenuBar = true

    init() {
        // Faster tooltips everywhere else in the app (the rail has its own hover labels).
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 200])
    }

    var body: some Scene {
        Window("Pingu", id: "main") {
            RootView()
                .environment(store)
                .frame(minWidth: 900, minHeight: 540)
        }
        .defaultSize(width: 1240, height: 800)
        .commands { PinguCommands(store: store) }

        MenuBarExtra(isInserted: $showMenuBar) {
            MenuBarPanel()
                .environment(store)
        } label: {
            MenuBarLabel()
                .environment(store)
        }
        .menuBarExtraStyle(.window)

        Settings {
            MacSettingsView()
                .environment(store)
        }
        .defaultSize(width: 900, height: 640)
        .windowResizability(.contentMinSize)
    }
}
