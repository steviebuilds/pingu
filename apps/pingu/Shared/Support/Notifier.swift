import Foundation
@preconcurrency import UserNotifications
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Local notifications and the app badge. Push (APNs) is a later phase.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    var onOpenThread: ((String) -> Void)?
    /// False when that thread is on screen in a focused window, so its banner is skipped.
    var shouldPresent: ((String) -> Bool)?
    /// Badge number carried by a push that arrived while the app was running.
    var onRemoteBadge: ((Int) -> Void)?
    private var lastPosted: [String: Date] = [:]

    private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }

    func activate() {
        center.delegate = self
    }

    func registerForRemoteNotifications() {
        #if os(macOS)
        NSApplication.shared.registerForRemoteNotifications()
        #else
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }

    func requestAuthorization() {
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    func post(thread: ChatThread, botName: String) {
        // One banner per thread per few seconds, even if several updates arrive together.
        if let last = lastPosted[thread.id], Date().timeIntervalSince(last) < 5 { return }
        lastPosted[thread.id] = Date()

        let content = UNMutableNotificationContent()
        content.title = thread.needsYou ? "\(botName) needs you" : botName
        content.subtitle = thread.displayTitle
        content.body = Self.clean(thread.preview ?? "")
        content.sound = .default
        content.threadIdentifier = thread.id
        content.userInfo = ["threadId": thread.id]
        if thread.needsYou, ["heartbeat", "schedule"].contains(thread.source ?? ""), Self.isAlarmTitle(thread.displayTitle) {
            content.interruptionLevel = .timeSensitive
        }
        let request = UNNotificationRequest(identifier: "\(thread.id)-\(Int(Date().timeIntervalSince1970))", content: content, trigger: nil)
        center.add(request, withCompletionHandler: nil)
    }

    func clear(threadID: String) {
        center.getDeliveredNotifications { notes in
            let ids = notes.filter { $0.request.content.threadIdentifier == threadID }.map(\.request.identifier)
            if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    func setBadge(_ count: Int) {
        #if os(macOS)
        NSApplication.shared.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
        #else
        center.setBadgeCount(count, withCompletionHandler: nil)
        #endif
    }

    /// Matches the server's ALARM_TITLE: "🚨 " then capitals and spaces, then a colon.
    nonisolated static func isAlarmTitle(_ title: String) -> Bool {
        title.range(of: "^🚨 [A-Z][A-Z ]*:", options: .regularExpression) != nil
    }

    nonisolated static func clean(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "\n", with: " ")
        for token in ["**", "__", "`", "#"] { s = s.replacingOccurrences(of: token, with: "") }
        return s.trimmingCharacters(in: .whitespaces)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let content = notification.request.content
        let threadID = Self.threadID(from: content)
        let isRemote = notification.request.trigger is UNPushNotificationTrigger
        let badge = content.badge?.intValue
        let reply = SendableBox(completionHandler)
        Task { @MainActor in
            let notifier = Notifier.shared
            if isRemote, let badge { notifier.onRemoteBadge?(badge) }
            let show = threadID.map { notifier.shouldPresent?($0) ?? true } ?? true
            reply.value(show ? [.banner, .list, .sound] : [])
        }
    }

    nonisolated private static func threadID(from content: UNNotificationContent) -> String? {
        if let id = content.userInfo["threadId"] as? String, !id.isEmpty { return id }
        return content.threadIdentifier.isEmpty ? nil : content.threadIdentifier
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        #if os(iOS)
        // A button on a question push (an option, "Not now" or "Reply…"): done in the background, without opening.
        let userInfo = response.notification.request.content.userInfo
        if let action = QuestionNotification.action(identifier: response.actionIdentifier, userInfo: userInfo,
                                                     userText: (response as? UNTextInputNotificationResponse)?.userText) {
            let done = SendableBox(completionHandler)
            Task { @MainActor in
                await PhoneQuestionActions.perform(action)
                done.value()
            }
            return
        }
        #endif
        let threadID = Self.threadID(from: response.notification.request.content)
        Task { @MainActor in
            if let threadID { Notifier.shared.onOpenThread?(threadID) }
        }
        completionHandler()
    }
}

#if os(iOS)
extension Notifier {
    /// A notification button whose call failed: a plain alert that opens the thread, so the answer can be given there.
    func postActionFailure(_ action: QuestionNotification.Action, message: String) {
        let content = UNMutableNotificationContent()
        switch action {
        case .answer(let threadID, let qid, _, let label):
            content.title = "Couldn't answer \(qid)"
            content.body = "\(label): \(message)"
            content.userInfo = ["threadId": threadID]
            content.threadIdentifier = threadID
        case .snooze(let threadID, let qid):
            content.title = "Couldn't snooze \(qid)"
            content.body = message
            content.userInfo = ["threadId": threadID]
            content.threadIdentifier = threadID
        case .close(let threadID, let qid):
            content.title = "Couldn't close \(qid)"
            content.body = message
            content.userInfo = ["threadId": threadID]
            content.threadIdentifier = threadID
        case .reply(let threadID, _, _):
            content.title = "Couldn't send your reply"
            content.body = message
            content.userInfo = ["threadId": threadID]
            content.threadIdentifier = threadID
        }
        content.sound = .default
        center.add(UNNotificationRequest(identifier: "action-failed-\(UUID().uuidString)", content: content, trigger: nil), withCompletionHandler: nil)
    }
}
#endif

/// Carries a non-Sendable callback across to the main actor; it's only called once, there.
private struct SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
