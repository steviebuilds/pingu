import SwiftUI
@preconcurrency import UserNotifications
import WatchKit

final class PinguWatchDelegate: NSObject, WKApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching() {
        UNUserNotificationCenter.current().delegate = self
        WatchStore.shared.activate()
        #if DEBUG
        WatchDebugScript.runIfEnabled(store: WatchStore.shared)
        #endif
    }

    /// A button on a mirrored question push, when watchOS gives it to the watch app: relayed to the iPhone, which makes
    /// the call. The option text comes from the push's own question, never from anywhere else.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        let action = QuestionNotification.action(identifier: response.actionIdentifier, userInfo: content.userInfo,
                                                 userText: (response as? UNTextInputNotificationResponse)?.userText)
        let threadID = WatchAPI.threadID(fromPush: content.userInfo)
        let questionID = WatchAPI.question(fromPush: content.userInfo)?.id
        let done = DoneBox(completionHandler)
        Task { @MainActor in
            if let action {
                await WatchStore.shared.perform(action)
            } else if response.actionIdentifier == UNNotificationDefaultActionIdentifier, let threadID {
                WatchStore.shared.open(fromNotification: threadID, questionID: questionID)
            }
            done.value()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

private struct DoneBox: @unchecked Sendable {
    let value: () -> Void
    init(_ value: @escaping () -> Void) { self.value = value }
}

@main
struct PinguWatchApp: App {
    @WKApplicationDelegateAdaptor(PinguWatchDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = WatchStore.shared

    var body: some Scene {
        WindowGroup {
            // The pages swipe sideways with page dots. One stack holds them all, so an open thread covers the pages
            // (no dots, no sideways swipe) and back returns to the page it was opened from.
            NavigationStack(path: $store.path) {
                TabView(selection: $store.page) {
                    ChiefOfStaffView().tag(WatchPage.cos)
                    QuestionsPageView().tag(WatchPage.questions)
                    NewChatPage().tag(WatchPage.newChat)
                }
                .tabViewStyle(.page)
                .navigationDestination(for: String.self) { id in ThreadView(threadID: id) }
            }
            .environment(store)
            .tint(.brand)
            .onOpenURL { store.openLink($0) }
            #if DEBUG
            .overlay { if WidgetPreviewHost.enabled { WidgetPreviewHost().ignoresSafeArea() } }
            #endif
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // The only automatic fetch: the first time the app is in front, and each return from the background (not
            // a wrist raise from the dimmed screen), at most every 30 s.
            if phase == .background { store.leftForBackground = true }
            if phase == .active, store.leftForBackground || !store.hasRequestedSummary {
                store.leftForBackground = false
                store.refreshIfStale()
            }
            store.voice.scenePhaseChanged(to: phase)
            if phase == .active {
                store.flushVoiceOutbox()
                store.linkSceneActive()
            }
        }
    }
}

extension Color {
    static let brand = Color("AccentColor")
}
