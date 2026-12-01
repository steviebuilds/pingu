import SwiftUI

/// A question card: the title, then one button per option (recommended first, starred, its reason underneath),
/// "Not now" and a free answer. Tapping marks it answered straight away; the phone's reply confirms it. The same card
/// in a thread and on the Questions page, so an answer takes the same path from both.
struct QuestionCard: View {
    let threadID: String
    let question: WatchQuestion
    var caption: String?
    /// On the Questions page the caption opens the card's thread.
    var opensThread = false
    @Environment(WatchStore.self) private var store
    /// A note dictated before picking an option ("Note, then answer"); kept if the send fails.
    @State private var note: String?

    var body: some View {
        let status = store.cardStatus(thread: threadID, question: question)
        VStack(alignment: .leading, spacing: 6) {
            if opensThread {
                NavigationLink(value: threadID) {
                    HStack(spacing: 4) {
                        Text(captionText).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open the thread: \(captionText)")
            } else {
                Text(captionText).font(.caption2).foregroundStyle(.secondary)
            }
            Text(question.title).font(.footnote.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            switch status {
            case .answered(let label):
                Label(label, systemImage: "checkmark.circle.fill").font(.footnote).foregroundStyle(Color.brand)
            case .queued(let label):
                Label("\(label) · sends when your iPhone is near", systemImage: "clock").font(.caption2).foregroundStyle(.secondary)
            case .snoozed:
                Label("Not now", systemImage: "moon.zzz").font(.caption2).foregroundStyle(.secondary)
            case .closed:
                Label("Closed", systemImage: "xmark.circle").font(.caption2).foregroundStyle(.secondary)
            case .sending(let label):
                HStack(spacing: 4) {
                    ProgressView().frame(width: 16, height: 16)
                    Text(label).font(.caption2).foregroundStyle(.secondary)
                }
            case .failed(let message):
                Text(message).font(.caption2).foregroundStyle(.red)
                options
            case nil:
                options
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.08)))
    }

    private var captionText: String {
        caption ?? [question.id, question.businessName].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private var options: some View {
        if let note {
            VStack(alignment: .leading, spacing: 2) {
                Label("Your note", systemImage: "text.bubble").font(.caption2).foregroundStyle(.secondary)
                Text(note).font(.footnote).foregroundStyle(Color.brand).fixedSize(horizontal: false, vertical: true)
                Text("Tap an answer to send it with this").font(.caption2).foregroundStyle(.secondary)
            }
        }
        ForEach(question.orderedOptions) { option in
            if option.isRecommended {
                Button { store.answer(thread: threadID, question: question, option: option, note: note) } label: { OptionLabel(option: option) }
                    .buttonStyle(.borderedProminent)
                    .tint(.brand)
            } else {
                Button { store.answer(thread: threadID, question: question, option: option, note: note) } label: { OptionLabel(option: option) }
                    .buttonStyle(.bordered)
            }
        }
        if let note {
            Button("Send note only") { store.answer(thread: threadID, question: question, text: note) }
                .font(.caption2)
            Button("Clear note", role: .destructive) { self.note = nil }
                .font(.caption2)
        } else {
            HStack(spacing: 6) {
                Button("Not now") { store.snooze(thread: threadID, question: question) }
                    .font(.caption2)
                Button("Close") { store.close(thread: threadID, question: question) }
                    .font(.caption2)
                    .accessibilityLabel("Close question")
            }
            TextFieldLink(prompt: Text("Your answer")) {
                Text("Other…").font(.caption2).frame(maxWidth: .infinity)
            } onSubmit: { text in
                store.answer(thread: threadID, question: question, text: text)
            }
            TextFieldLink(prompt: Text("Note for your answer")) {
                Label("Note, then answer", systemImage: "mic").font(.caption2).frame(maxWidth: .infinity)
            } onSubmit: { text in
                let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !words.isEmpty { note = words }
            }
        }
    }
}

struct OptionLabel: View {
    let option: WatchQuestionOption

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text((option.isRecommended ? QuestionNotification.recommendedMark : "") + option.text)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            if option.isRecommended, let reason = option.reason, !reason.isEmpty {
                Text(reason).font(.caption2).foregroundStyle(.white.opacity(0.75)).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
