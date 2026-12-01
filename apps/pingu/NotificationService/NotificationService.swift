import Foundation
@preconcurrency import UserNotifications

/// Turns a question push into an actionable notification: it registers a category made for that one question (one
/// button per option, "Not now" and "Reply…"; `QuestionCategories` in WatchShared) and points the notification at it,
/// so the buttons always match the options the push carries. Pushes without a question pass through unchanged.
final class NotificationService: UNNotificationServiceExtension {
    /// The content handler, called once: by the category callback or by the expiry, whichever comes first.
    private let once = OnceHandler()

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        guard let question = WatchAPI.question(fromPush: request.content.userInfo),
              let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        once.set(contentHandler, fallback: request.content)
        let category = QuestionCategories.category(for: question)
        let center = UNUserNotificationCenter.current()
        let delivered = SendableContent(content)
        let once = once
        center.getNotificationCategories { existing in
            center.setNotificationCategories(QuestionCategories.merge(existing, adding: [category]))
            delivered.value.categoryIdentifier = category.identifier
            // Read them back once: by the time this answers, the new category is registered, so the alert that
            // shows next already has its buttons.
            center.getNotificationCategories { _ in once.deliver(delivered.value) }
        }
    }

    override func serviceExtensionTimeWillExpire() {
        // Out of time: show it as it came, without buttons, rather than late.
        once.deliverFallback()
    }
}

/// Calls the content handler at most once, from whichever thread gets there first.
private final class OnceHandler: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((UNNotificationContent) -> Void)?
    private var fallback: UNNotificationContent?

    func set(_ handler: @escaping (UNNotificationContent) -> Void, fallback: UNNotificationContent) {
        lock.lock()
        self.handler = handler
        self.fallback = fallback
        lock.unlock()
    }

    func deliver(_ content: UNNotificationContent) {
        take()?(content)
    }

    func deliverFallback() {
        lock.lock()
        let content = fallback
        lock.unlock()
        if let content, let handler = take() { handler(content) }
    }

    private func take() -> ((UNNotificationContent) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        let handler = self.handler
        self.handler = nil
        return handler
    }
}

private struct SendableContent: @unchecked Sendable {
    let value: UNMutableNotificationContent
    init(_ value: UNMutableNotificationContent) { self.value = value }
}
