import SwiftUI

/// The Questions page: every open card across the threads, answered right here with the thread view's own card. A card
/// leaves once the iPhone confirms the answer (or Not now); one still sending, queued or failed stays with its status.
/// A stack rather than a List, as in the thread view: a List row holding several buttons can fire them all.
struct QuestionsPageView: View {
    @Environment(WatchStore.self) private var store

    var body: some View {
        let items = store.questionItems
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                PageStatus()
                ForEach(items) { item in
                    QuestionCard(threadID: item.threadID, question: item.question, caption: Self.caption(item), opensThread: true)
                        .transition(.asymmetric(insertion: .opacity, removal: .opacity.combined(with: .scale(scale: 0.85))))
                }
                if store.summary != nil && items.isEmpty {
                    PageEmptyLine(text: "No open questions", systemImage: "checkmark.circle")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                UpdatedFooter()
            }
            .animation(.default, value: items.map(\.id))
        }
        .pageEndCheck()
        .navigationTitle { PageTitle("Questions") }
        .refreshable { await store.refresh() }
    }

    static func caption(_ item: WatchQuestionItem) -> String {
        let who = [item.emoji, item.botName ?? item.bot].compactMap { $0 }.joined(separator: " ")
        return [who, item.question.businessName].compactMap { $0 }.joined(separator: " · ")
    }
}
