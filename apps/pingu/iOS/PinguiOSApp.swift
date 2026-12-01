import SwiftUI
import UIKit

final class PinguiOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Set the notification delegate before launch finishes so a tapped
        // notification that launched the app still opens its thread.
        AppStore.shared.start()
        // A request from the watch wakes the app in the background; the session must be live to take it.
        WatchRelay.shared.activate()
        #if DEBUG
        DebugSnapshots.runIfEnabled(store: AppStore.shared)
        #endif
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AppStore.shared.didRegisterForPush(token: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AppStore.shared.didFailToRegisterForPush(error)
    }
}

@main
struct PinguiOSApp: App {
    @UIApplicationDelegateAdaptor(PinguiOSAppDelegate.self) private var appDelegate
    @State private var store = AppStore.shared
    @AppStorage(AppearanceMode.storageKey) private var appearance = AppearanceMode.auto.rawValue

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                // The scheme covers the first frame; the window override also reaches sheets and
                // alerts, and clearing it (Auto) hands control back to the system.
                .preferredColorScheme((AppearanceMode(rawValue: appearance) ?? .auto).colorScheme)
                .onChange(of: appearance, initial: true) { _, _ in AppearanceMode.stored.apply() }
                // "Open on iPhone" on the watch: Handoff brings the thread the watch has open.
                .onContinueUserActivity(WatchAPI.handoffActivityType) { activity in
                    if let id = activity.userInfo?[WatchAPI.handoffThreadKey] as? String, !id.isEmpty { store.openThread(id) }
                }
        }
        .commands { PinguCommands(store: store) }
    }
}
