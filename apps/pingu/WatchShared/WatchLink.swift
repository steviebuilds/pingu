import Foundation
@preconcurrency import UserNotifications

/// What the watch and the iPhone say to each other over WatchConnectivity. Everything is a plist dictionary
/// (strings, numbers, arrays, Data); larger shapes travel as JSON in `data`. The watch never talks to the server:
/// the phone makes every HTTP call.
enum WatchLink {
    enum Kind: String {
        /// Watch → phone. Reply `data`: `WatchSummary` JSON.
        case summary
        /// Watch → phone, `threadId`. Reply `data`: `WatchThread` JSON.
        case thread
        case answer
        /// Watch → phone, `threadId`, `qid`, `until` (seconds since 1970).
        case snooze
        case close
        /// Watch → phone, `threadId`, `text`: a normal message.
        case reply
        case voice
        case voiceChunk
        /// Phone → watch, after a queued request (`transferUserInfo`) or a voice note: `requestId`, `ok`, `error`.
        case result
    }

    static let kind = "kind"
    static let requestID = "requestId"
    static let threadID = "threadId"
    static let qid = "qid"
    static let index = "index"
    /// The option text the tapped button showed. The phone posts the index only if the server's option still matches.
    static let label = "label"
    /// On a free answer: send it as a normal message when the question is gone (404) or already answered (409).
    static let fallback = "fallback"
    static let text = "text"
    static let until = "until"
    static let durationSec = "durationSec"
    static let levels = "levels"
    static let data = "data"
    static let ok = "ok"
    static let error = "error"
    /// Set on an answer reply when the server said the question was already answered (409).
    static let already = "already"
    static let count = "count"
    static let diag = "diag"
    static let sent = "sent"
    static let bot = "bot"

    static func kind(of message: [String: Any]) -> Kind? {
        (message[kind] as? String).flatMap(Kind.init(rawValue:))
    }

    static func failure(_ text: String) -> [String: Any] { [ok: false, error: text] }
}

/// A thread as the watch shows it: the last few messages in short lines and its open questions.
struct WatchThread: Codable, Hashable, Sendable {
    struct Message: Codable, Hashable, Sendable, Identifiable {
        var id: String
        var role: String
        /// One line, at most 100 characters.
        var short: String
        /// At most 1500 characters, shown when the line is tapped.
        var text: String
    }

    var id: String
    var bot: String
    var title: String
    var messages: [Message]
    /// The newest card per question id, open ones and the latest answered ones.
    var questions: [WatchQuestion]

    static let maxMessages = 6
    static let maxText = 1500
    static let maxShort = 100

    /// Builds the watch's copy from `GET /api/threads/:id`.
    init(_ detail: WatchServerThreadDetail) {
        id = detail.thread.id
        bot = detail.thread.bot
        title = detail.thread.title ?? "Thread"
        let spoken = detail.messages.filter { $0.role == "user" || $0.role == "assistant" }
        messages = spoken.suffix(Self.maxMessages).compactMap { message in
            let body = WatchText.clean(message.meta?.body ?? message.text ?? "")
            guard !body.isEmpty else { return nil }
            return Message(id: message.id, role: message.role, short: WatchText.short(body, limit: Self.maxShort),
                           text: String(body.prefix(Self.maxText)))
        }
        // The newest card wins when an id is asked again.
        var seen = Set<String>()
        var newestFirst: [WatchQuestion] = []
        for message in detail.messages.reversed() {
            for question in (message.meta?.questions ?? []).reversed() where !seen.contains(question.id) {
                seen.insert(question.id)
                newestFirst.append(question)
            }
        }
        questions = Array(newestFirst.filter { $0.isOpen || $0.isAnswered }.prefix(6).reversed()).map { $0.trimmed(context: 300) }
    }
}

extension WatchQuestion {
    /// The watch's copy, small enough for WatchConnectivity: capped title, options and answer, a reason only on the
    /// recommended option, and the context cut to `context` characters (dropped when nil).
    func trimmed(context limit: Int?) -> WatchQuestion {
        var copy = self
        copy.title = String(title.prefix(300))
        copy.context = limit.flatMap { limit in context.map { String($0.prefix(limit)) } }
        copy.answer = answer.map { String($0.prefix(200)) }
        copy.options = options.prefix(8).map { option in
            var trimmed = option
            trimmed.text = String(option.text.prefix(200))
            trimmed.reason = option.isRecommended ? option.reason.map { String($0.prefix(160)) } : nil
            return trimmed
        }
        return copy
    }
}

enum WatchText {
    /// Plain text: markdown marks and fenced blocks out, runs of blank lines collapsed.
    static func clean(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "```[\\s\\S]*?```", with: "", options: .regularExpression)
        for token in ["**", "__", "`"] { s = s.replacingOccurrences(of: token, with: "") }
        s = s.replacingOccurrences(of: "(?m)^#+\\s*", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The first line, cut at a word to `limit` characters with an ellipsis.
    static func short(_ text: String, limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard line.count > limit else { return line }
        let cut = line.prefix(limit - 1)
        let word = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return word.trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// A notification action on a question push, and the category that carries its buttons.
/// Action ids: `ans|<qid>|<index>`, `snooze|<qid>`, `reply|<qid>`.
enum QuestionNotification {
    static let categoryPrefix = "pingu.q."
    static let keepCategories = 20
    /// Marks the recommended option on a button. A star reads at a glance on a watch button and survives truncation
    /// on the iPhone, where "(recommended)" at the end would be cut off.
    static let recommendedMark = "★ "
    static let notNowTitle = "Not now"
    static let closeTitle = "Close"
    static let replyTitle = "Reply…"
    static let fixedButtons = [notNowTitle, closeTitle, replyTitle]

    enum Action: Equatable {
        /// `label` is the option text from the push itself: the only text this button may answer with.
        case answer(threadID: String, qid: String, index: Int, label: String)
        case snooze(threadID: String, qid: String)
        case close(threadID: String, qid: String)
        case reply(threadID: String, qid: String, text: String)
    }

    static func answerID(qid: String, index: Int) -> String { "ans|\(qid)|\(index)" }
    static func snoozeID(qid: String) -> String { "snooze|\(qid)" }
    static func closeID(qid: String) -> String { "close|\(qid)" }
    static func replyID(qid: String) -> String { "reply|\(qid)" }

    /// `pingu.q.<qid>.<hash of qid and option texts>`: a new category whenever the options change, so a button
    /// can never show an old option's text.
    static func categoryID(for question: WatchQuestion) -> String {
        let source = ([question.id] + question.options.map { "\($0.index)=\(plain($0.text))" } + fixedButtons).joined(separator: "\u{1F}")
        return categoryPrefix + question.id + "." + fnv1a(source)
    }

    /// Reads a tapped action. nil for the default tap, dismiss, or anything that doesn't match the push's own question
    /// (an option index the push doesn't list is refused rather than guessed).
    static func action(identifier: String, userInfo: [AnyHashable: Any], userText: String?) -> Action? {
        let parts = identifier.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let threadID = WatchAPI.threadID(fromPush: userInfo),
              let question = WatchAPI.question(fromPush: userInfo), question.id == parts[1] else { return nil }
        switch parts[0] {
        case "ans":
            guard parts.count == 3, let index = Int(parts[2]), let option = question.option(at: index) else { return nil }
            return .answer(threadID: threadID, qid: question.id, index: index, label: option.text)
        case "snooze":
            return .snooze(threadID: threadID, qid: question.id)
        case "close":
            return .close(threadID: threadID, qid: question.id)
        case "reply":
            let text = (userText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : .reply(threadID: threadID, qid: question.id, text: text)
        default:
            return nil
        }
    }

    static func snoozeUntil(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let hour = calendar.component(.hour, from: now)
        if hour < 15, let evening = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now) { return evening }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86_400)
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }

    static let optionsChangedMessage = "The options changed. Open the thread."

    /// Whether a button's label still names the server's option. The push and the watch carry shortened copies (the
    /// server's `truncate` strips markdown, collapses spaces and may cut at a word with "…"; the watch keeps 200
    /// characters), so a cut label matches by prefix and a whole one must match exactly.
    static func label(_ label: String, matches current: String) -> Bool {
        var stem = plain(label)
        let current = plain(current)
        let cut = stem.hasSuffix("…") || stem.hasSuffix("...") || stem.count >= 200
        guard cut else { return !stem.isEmpty && current == stem }
        if stem.hasSuffix("…") { stem.removeLast() } else if stem.hasSuffix("...") { stem.removeLast(3) }
        stem = stem.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".,;:")))
        return !stem.isEmpty && current.hasPrefix(stem)
    }

    private static func plain(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
        for token in ["**", "__", "~~", "`"] { s = s.replacingOccurrences(of: token, with: "") }
        s = s.replacingOccurrences(of: "|", with: " ")
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// 32-bit FNV-1a as 8 hex digits: stable across launches, unlike `hashValue`.
    static func fnv1a(_ text: String) -> String {
        var hash: UInt32 = 2_166_136_261
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return String(format: "%08x", hash)
    }
}

/// The notification category for one question: a button per option (recommended first, starred), "Not now" and
/// "Reply…". The iPhone's service extension registers it for each push; the watch registers the same ones for the
/// open questions it knows, so a forwarded push finds its buttons there too.
enum QuestionCategories {
    private static let orderKey = "PinguQuestionCategoryOrder"

    static func category(for question: WatchQuestion) -> UNNotificationCategory {
        // Background actions (no .foreground): the iPhone answers without opening, and the watch doesn't launch.
        var actions: [UNNotificationAction] = question.orderedOptions.map { option in
            let title = (option.isRecommended ? QuestionNotification.recommendedMark : "") + option.text
            return UNNotificationAction(identifier: QuestionNotification.answerID(qid: question.id, index: option.index), title: title, options: [])
        }
        actions.append(UNNotificationAction(identifier: QuestionNotification.snoozeID(qid: question.id), title: QuestionNotification.notNowTitle, options: []))
        actions.append(UNNotificationAction(identifier: QuestionNotification.closeID(qid: question.id), title: QuestionNotification.closeTitle, options: []))
        actions.append(UNTextInputNotificationAction(identifier: QuestionNotification.replyID(qid: question.id), title: QuestionNotification.replyTitle, options: [],
                                                     textInputButtonTitle: "Send", textInputPlaceholder: "Reply"))
        return UNNotificationCategory(identifier: QuestionNotification.categoryID(for: question), actions: actions,
                                      intentIdentifiers: [], options: [])
    }

    /// Every category that isn't a question's, plus the newest `keepCategories` question ones (the new ones last).
    static func merge(_ existing: Set<UNNotificationCategory>, adding categories: [UNNotificationCategory]) -> Set<UNNotificationCategory> {
        let defaults = UserDefaults.standard
        let added = Set(categories.map(\.identifier))
        var order = (defaults.stringArray(forKey: orderKey) ?? []).filter { !added.contains($0) }
        order += categories.map(\.identifier)
        order = Array(order.suffix(QuestionNotification.keepCategories))
        defaults.set(order, forKey: orderKey)
        let keep = Set(order)
        var result = existing.filter { !$0.identifier.hasPrefix(QuestionNotification.categoryPrefix) || (keep.contains($0.identifier) && !added.contains($0.identifier)) }
        for category in categories where keep.contains(category.identifier) { result.insert(category) }
        return result
    }

    /// Registers the categories for these questions on this device, unless they're all there already.
    static func register(_ questions: [WatchQuestion]) {
        let box = CategoryBox(questions.map(category(for:)))
        guard !box.value.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { existing in
            let known = Set(existing.map(\.identifier))
            guard box.value.contains(where: { !known.contains($0.identifier) }) else { return }
            center.setNotificationCategories(merge(existing, adding: box.value))
        }
    }

    private struct CategoryBox: @unchecked Sendable {
        let value: [UNNotificationCategory]
        init(_ value: [UNNotificationCategory]) { self.value = value }
    }
}
