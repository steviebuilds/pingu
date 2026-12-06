import SwiftUI

enum ChatItem: Identifiable {
    /// `header` marks the first bot item of a run, which shows the bot's name.
    case message(ChatMessage, header: Bool)
    case activity(id: String, items: [ChatMessage], live: Bool, header: Bool, date: Date)

    var id: String {
        switch self {
        case .message(let message, _): message.id
        case .activity(let id, _, _, _, _): "activity-\(id)"
        }
    }
}

enum ChatItemBuilder {
    static func build(_ messages: [ChatMessage], active: Bool) -> [ChatItem] {
        var items: [ChatItem] = []
        var segment: [ChatMessage] = []

        func flush(isLast: Bool) {
            guard !segment.isEmpty else { return }
            let activities = segment.filter { $0.role == .activity }
            var placedActivities = false
            var headerShown = false
            for message in segment {
                switch message.role {
                case .activity:
                    if !placedActivities {
                        items.append(.activity(id: message.id, items: activities, live: isLast && active, header: !headerShown, date: message.createdAt))
                        placedActivities = true
                        headerShown = true
                    }
                case .assistant:
                    guard !message.text.isEmpty else { continue }
                    items.append(.message(message, header: !headerShown))
                    headerShown = true
                default:
                    items.append(.message(message, header: false))
                }
            }
            segment.removeAll()
        }

        for message in messages {
            if message.role == .user {
                flush(isLast: false)
                items.append(.message(message, header: false))
            } else {
                segment.append(message)
            }
        }
        flush(isLast: true)
        return items
    }

    /// The assistant message currently receiving text, if any.
    static func streamingMessageID(_ messages: [ChatMessage], active: Bool) -> String? {
        guard active, let last = messages.last, last.role == .assistant, !last.text.isEmpty else { return nil }
        return last.id
    }

    /// Show "Thinking…" while a run is going and nothing else on screen shows progress.
    static func showsTyping(_ messages: [ChatMessage], active: Bool) -> Bool {
        guard active else { return false }
        guard let last = messages.last else { return true }
        switch last.role {
        case .assistant: return last.text.isEmpty
        case .activity: return false
        default: return true
        }
    }

    static func shownHelpers(_ thread: ChatThread?) -> ThreadHelpers? {
        guard let thread, thread.status == .running, let helpers = thread.helpers, !helpers.items.isEmpty else { return nil }
        return helpers
    }
}

struct ChatItemView: View {
    let item: ChatItem
    let botID: String
    let botName: String
    let streamingID: String?
    /// Each question id's newest message in the thread (`QuestionOwners`): a card elsewhere is an older ask.
    var questionOwners: [String: String] = [:]

    var body: some View {
        switch item {
        case .message(let message, let header):
            VStack(alignment: .leading, spacing: 8) {
                if header { RunHeader(botID: botID, name: botName, date: message.createdAt) }
                switch message.role {
                case .user:
                    if message.botSender != nil {
                        ReportMessageView(message: message)
                            .equatable()
                            .reactionMenu(message, copyText: message.reportBody.text)
                        if !message.reactions.isEmpty { ReactionBar(message: message) }
                    } else if let kind = message.systemKind {
                        SystemMessageView(message: message, kind: kind)
                            .equatable()
                            .reactionMenu(message)
                        if !message.reactions.isEmpty { ReactionBar(message: message) }
                    } else {
                        UserMessageView(message: message)
                            .padding(.top, 6)
                    }
                case .assistant:
                    AssistantMessageView(message: message, streaming: message.id == streamingID,
                                         supersededQuestions: QuestionOwners.superseded(in: message, owners: questionOwners))
                        .equatable()
                case .error:
                    ErrorMessageView(message: message)
                case .activity:
                    ActivityGroupView(activities: [message], live: false)
                case .unknown:
                    Text(message.text).foregroundStyle(.secondary)
                }
            }
        case .activity(_, let activities, let live, let header, let date):
            VStack(alignment: .leading, spacing: 8) {
                if header { RunHeader(botID: botID, name: botName, date: date) }
                ActivityGroupView(activities: activities, live: live)
            }
        }
    }
}

/// Which message holds the live card for each question id: the newest one that asks it (contract §3).
enum QuestionOwners {
    static func build(_ messages: [ChatMessage]) -> [String: String] {
        var owners: [String: String] = [:]
        for message in messages {
            for question in message.meta?.questions ?? [] { owners[question.id] = message.id }
        }
        return owners
    }

    static func superseded(in message: ChatMessage, owners: [String: String]) -> Set<String> {
        guard let questions = message.meta?.questions else { return [] }
        return Set(questions.map(\.id).filter { id in owners[id].map { $0 != message.id } ?? false })
    }
}

struct RunHeader: View {
    let botID: String
    let name: String
    let date: Date
    /// The avatar follows Dynamic Type a little, so it doesn't shrink beside large text.
    @ScaledMetric(relativeTo: .subheadline) private var avatarSize: CGFloat = 22

    var body: some View {
        HStack(spacing: 8) {
            BotAvatar(botID: botID, size: min(avatarSize, 36))
            Text(name)
                .font(.subheadline.weight(.semibold))
            Text(date.formatted(date: .omitted, time: .shortened))
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }
}
