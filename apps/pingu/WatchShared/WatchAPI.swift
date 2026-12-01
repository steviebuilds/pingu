import Foundation

enum WatchAPI {
    // MARK: Paths (the iPhone reads these as raw JSON for the watch)

    static let summaryPath = "/api/watch"

    static func threadPath(_ threadID: String, limit: Int? = 10) -> String {
        let path = "/api/threads/\(segment(threadID))"
        guard let limit else { return path }
        return path + "?limit=\(limit)"
    }

    /// Percent-encodes one path segment (`Q?1` → `Q%3F1`).
    static func segment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? value
    }

    // MARK: Push payload

    /// Top-level keys of a needs-you push with questions: `threadId`, `q` (the first open question, a `WatchQuestion`
    /// with no context and a reason only on the recommended option) and `qCount` (the thread's open questions).
    /// The server sends `aps.category = "pingu.q"` and `aps.mutable-content = 1`; the service extension swaps in a
    /// per-question category. A push too big for APNs comes without `q`, `qCount` and the category, as a plain alert.
    static let pushThreadKey = "threadId"
    static let pushQuestionKey = "q"
    static let pushQuestionCountKey = "qCount"
    static let pushCategory = "pingu.q"

    static func questionCount(fromPush userInfo: [AnyHashable: Any]) -> Int {
        (userInfo[pushQuestionCountKey] as? NSNumber)?.intValue ?? (question(fromPush: userInfo) == nil ? 0 : 1)
    }

    /// The question a push carries, or nil when it has none or it doesn't decode.
    static func question(fromPush userInfo: [AnyHashable: Any]) -> WatchQuestion? {
        guard let raw = userInfo[pushQuestionKey], JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let question = try? JSONDecoder().decode(WatchQuestion.self, from: data),
              question.options.count >= 2 else { return nil }
        return question
    }

    static func threadID(fromPush userInfo: [AnyHashable: Any]) -> String? {
        (userInfo[pushThreadKey] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: Handoff

    /// The watch advertises this when a thread is open; the iPhone app continues it by opening the thread.
    static let handoffActivityType = (Bundle.main.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String])?.first ?? "pingu.thread"
    static let handoffThreadKey = "threadId"
}

// MARK: - Shapes

/// One option of a question card. `index` is the bot's order and never changes once stored.
struct WatchQuestionOption: Codable, Hashable, Sendable, Identifiable {
    var index: Int
    var text: String
    var recommended: Bool?
    var reason: String?

    var id: Int { index }
    var isRecommended: Bool { recommended == true }
}

/// A question card (`message.meta.questions[]`, the push's `q`, and inside `GET /api/watch`).
struct WatchQuestion: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var title: String
    var context: String?
    var due: String?
    var business: String?
    var options: [WatchQuestionOption]
    /// "open" | "answered" | "snoozed". Missing (a push) means open.
    var state: String?
    var answer: String?
    var answeredAt: String?
    var snoozeUntil: String?
    var closedAt: String?

    var isOpen: Bool { (state ?? "open") == "open" || (state == "snoozed" && snoozeEnded) }
    var isAnswered: Bool { state == "answered" }
    var isClosed: Bool { state == "closed" }

    private var snoozeEnded: Bool {
        guard let date = ISO8601DateFormatter.pinguWatchDate(snoozeUntil) else { return true }
        return date <= Date()
    }

    /// Recommended first, then the rest in the bot's order. Buttons always carry their own index.
    var orderedOptions: [WatchQuestionOption] {
        let first = options.first(where: \.isRecommended)
        return (first.map { [$0] } ?? []) + options.filter { $0.index != first?.index }
    }

    func option(at index: Int) -> WatchQuestionOption? { options.first { $0.index == index } }

    /// The business's display name (contract §1), as the iPhone and Mac cards show it (`Question.businessName`).
    var businessName: String? {
        guard let business, !business.isEmpty else { return nil }
        if business.count <= 3 { return business.uppercased() }
        return business.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

/// One row of `GET /api/watch`.
struct WatchThreadSummary: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var bot: String
    var botName: String?
    var emoji: String?
    /// At most 100 characters, made by the server.
    var short: String?
    var needsYou: Bool?
    var unread: Bool?
    var updatedAt: String?
    var openQuestions: Int?
    var questions: [WatchQuestion]?

    var openCount: Int { openQuestions ?? (questions ?? []).filter(\.isOpen).count }
}

/// One open card in `GET /api/watch`'s `questions`: the item shape of `GET /api/questions`.
struct WatchQuestionItem: Codable, Hashable, Sendable, Identifiable {
    var threadID: String
    var threadTitle: String?
    var bot: String
    var botName: String?
    var emoji: String?
    var messageID: String?
    var askedAt: String?
    var question: WatchQuestion

    /// The store's card key (`threadId|qid`).
    var id: String { "\(threadID)|\(question.id)" }

    enum CodingKeys: String, CodingKey {
        case threadID = "threadId", threadTitle, bot, botName, emoji, messageID = "messageId", askedAt, question
    }
}

struct WatchSummary: Codable, Hashable, Sendable {
    var openQuestions: Int?
    var threads: [WatchThreadSummary]
    var cos: [WatchThreadSummary]?
    var questions: [WatchQuestionItem]?
}

/// `GET /api/threads/:id`, only the fields the watch needs.
struct WatchServerThreadDetail: Decodable {
    struct Thread: Decodable {
        var id: String
        var bot: String
        var title: String?
        var openQuestions: Int?
    }
    struct Message: Decodable {
        struct Meta: Decodable {
            var body: String?
            var questions: [WatchQuestion]?
        }
        var id: String
        var role: String
        var text: String?
        var meta: Meta?
    }
    var thread: Thread
    var messages: [Message]
    var hasMore: Bool?
}

extension ISO8601DateFormatter {
    /// Server timestamps, with or without fractional seconds.
    static let pinguWatch: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func pinguWatchDate(_ string: String?) -> Date? {
        guard let string else { return nil }
        return pinguWatch.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }
}
