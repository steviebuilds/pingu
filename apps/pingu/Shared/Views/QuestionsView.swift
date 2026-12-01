import SwiftUI

/// Every open question card across the threads (`GET /api/questions`), in the server's order, then the snoozed ones
/// folded away under "Not now". Each card answers exactly as it does in its thread; its source line opens the thread at it.
struct QuestionsView: View {
    @Environment(AppStore.self) private var store
    #if DEBUG
    // Screenshots: `-PinguDebugSnoozedOpen YES` starts with the "Not now" section expanded; on the Mac the
    // `qsnoozed on|off` hook opens and closes it.
    @State private var snoozedShown = UserDefaults.standard.bool(forKey: "PinguDebugSnoozedOpen")
    #else
    @State private var snoozedShown = false
    #endif

    var body: some View {
        let open = store.openQuestionItems
        let snoozed = store.snoozedQuestionItems
        Group {
            if open.isEmpty && snoozed.isEmpty {
                ContentUnavailableView("No open questions", systemImage: "checkmark.bubble")
            } else {
                #if os(macOS)
                // The page fills the window right of the sidebar (`ContentColumn`); the cards keep a reading width
                // in the middle of it.
                GeometryReader { proxy in
                    let layout = MacQuestionsLayout(pageWidth: proxy.size.width)
                    ScrollView {
                        VStack(alignment: .leading, spacing: MacQuestionsLayout.rowSpacing) {
                            if open.isEmpty { noOpenQuestions }
                            cards(open, columns: layout.columns)
                            if !snoozed.isEmpty {
                                snoozedSection(snoozed, columns: layout.columns)
                            }
                        }
                        .frame(width: layout.contentWidth)
                        .padding(.vertical, 20)
                        .frame(maxWidth: .infinity)
                        .animation(.default, value: open.map(\.id))
                    }
                }
                #else
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if open.isEmpty { noOpenQuestions }
                        cards(open)
                        if !snoozed.isEmpty {
                            snoozedSection(snoozed)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .animation(.default, value: open.map(\.id))
                }
                #endif
            }
        }
        #if DEBUG && os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: .pinguDebugSnoozedSection)) { note in
            snoozedShown = note.object as? Bool ?? !snoozedShown
        }
        #endif
        .refreshable { await store.loadQuestions() }
        .task { await store.loadQuestions() }
    }

    private var noOpenQuestions: some View {
        Text("No open questions")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 12)
    }

    @ViewBuilder
    private func snoozedSection(_ items: [QuestionItem], columns: Int = 1) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.snappy) { snoozedShown.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(snoozedShown ? 90 : 0))
                    Text("Not now (\(items.count))")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Not now, \(items.count) \(items.count == 1 ? "question" : "questions")")
            .accessibilityValue(snoozedShown ? "Expanded" : "Collapsed")

            if snoozedShown {
                cards(items, columns: columns)
            }
        }
        .padding(.top, 4)
    }

    /// The cards in the server's order. iPhone: rows of the one list. Mac: one column, or two filled left to right
    /// with each row's cards top-aligned. It is one grid whatever the count, so a card keeps its identity (its
    /// focus, a recording in progress) when the window is resized across the breakpoint.
    @ViewBuilder
    private func cards(_ items: [QuestionItem], columns: Int = 1) -> some View {
        #if os(macOS)
        let column = GridItem(.flexible(), spacing: MacQuestionsLayout.columnSpacing, alignment: .top)
        LazyVGrid(columns: Array(repeating: column, count: columns), alignment: .leading, spacing: MacQuestionsLayout.rowSpacing) {
            ForEach(items) { item in
                QuestionItemView(item: item)
            }
        }
        #else
        ForEach(items) { item in
            QuestionItemView(item: item)
        }
        #endif
    }
}

#if os(macOS)
/// How the Mac's Questions page sets out its cards in the width it has: one centred column up to 680 pt, or two
/// columns of up to 560 pt once each can be at least 480 pt wide.
private struct MacQuestionsLayout {
    static let margin: CGFloat = 24
    static let singleMax: CGFloat = 680
    static let gridColumnMin: CGFloat = 480
    static let gridColumnMax: CGFloat = 560
    static let columnSpacing: CGFloat = 20
    static let rowSpacing: CGFloat = 18

    let columns: Int
    let contentWidth: CGFloat

    init(pageWidth: CGFloat) {
        let room = max(0, pageWidth - 2 * Self.margin)
        if (room - Self.columnSpacing) / 2 >= Self.gridColumnMin {
            columns = 2
            contentWidth = min(room, 2 * Self.gridColumnMax + Self.columnSpacing)
        } else {
            columns = 1
            contentWidth = min(room, Self.singleMax)
        }
    }
}
#endif

#if DEBUG
extension Notification.Name {
    /// Opens (object `true`), closes (`false`) or toggles the Questions page's "Not now" section.
    static let pinguDebugSnoozedSection = Notification.Name("PinguDebugSnoozedSection")
}
#endif

/// One card with its source line above it: the bot's avatar, its name and the thread's title.
private struct QuestionItemView: View {
    @Environment(AppStore.self) private var store
    let item: QuestionItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                store.openQuestion(item)
            } label: {
                HStack(spacing: 6) {
                    BotAvatar(botID: item.bot, size: 18)
                    Text(item.botName ?? store.botName(item.bot))
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                    Text("·").foregroundStyle(.tertiary)
                    Text(item.threadTitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if item.question.state == .snoozed, let until = item.question.snoozeUntil {
                        Text("· back \(QuestionDue.label(until))")
                            .foregroundStyle(.secondary)
                            .layoutPriority(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .font(.subheadline)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open the thread at this question")
            .accessibilityLabel("\(item.botName ?? store.botName(item.bot)), \(item.threadTitle). Open the thread at this question")

            QuestionCardView(question: item.question, threadID: item.threadId)
        }
    }
}
