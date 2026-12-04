import Foundation

enum WatchPage: String, Hashable, CaseIterable {
    case cos
    /// Every open question card.
    case questions
    case newChat

    static let chiefOfStaff = "chief-of-staff"

    static func forNotification(questionID: String?) -> WatchPage {
        questionID == nil ? .cos : .questions
    }
}

extension WatchSummary {
    var needsYouRows: [WatchThreadSummary] {
        var seen = Set<String>()
        return (threads + (cos ?? []))
            .filter { $0.needsYou == true && seen.insert($0.id).inserted }
            .sorted { ($0.updatedAt ?? "") > ($1.updatedAt ?? "") }
    }

    /// The rest of the Chief of Staff page: its recent threads that aren't in the top group, newest first.
    var cosRestRows: [WatchThreadSummary] {
        let top = Set(needsYouRows.map(\.id))
        return cosRows.filter { !top.contains($0.id) }
    }

    /// The Chief of Staff's recent threads, newest first: `cos`, or from an older server its rows in `threads`.
    var cosRows: [WatchThreadSummary] {
        (cos ?? threads.filter { $0.bot == WatchPage.chiefOfStaff }).sorted { ($0.updatedAt ?? "") > ($1.updatedAt ?? "") }
    }

    /// The Questions page's cards in the server's order: `questions`, or from an older server the open cards inside the
    /// `threads` rows.
    var questionItems: [WatchQuestionItem] {
        questions ?? threads.flatMap { row in
            (row.questions ?? []).filter(\.isOpen).map { question in
                WatchQuestionItem(threadID: row.id, threadTitle: nil, bot: row.bot, botName: row.botName, emoji: row.emoji,
                                  messageID: nil, askedAt: nil, question: question)
            }
        }
    }

    /// A thread's row, from `threads` or the Chief of Staff's, else made from its first card on the Questions page
    /// (a thread known only there): its bot, name and emoji, so its thread view is headed like any other.
    func row(_ id: String) -> WatchThreadSummary? {
        if let row = threads.first(where: { $0.id == id }) ?? cos?.first(where: { $0.id == id }) { return row }
        return questionItems.first { $0.threadID == id }.map { item in
            WatchThreadSummary(id: id, bot: item.bot, botName: item.botName, emoji: item.emoji)
        }
    }

    /// The thread's title as its cards on the Questions page carry it (rows have none).
    func threadTitle(_ id: String) -> String? {
        questionItems.first { $0.threadID == id && $0.threadTitle != nil }?.threadTitle
    }
}
