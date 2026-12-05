import SwiftUI

/// A thread on the watch: the last few messages in short lines (tap for the full text), its question cards, a voice
/// note, a dictated reply, and Open on iPhone.
struct ThreadView: View {
    let threadID: String
    @Environment(WatchStore.self) private var store
    @State private var expanded: Set<String> = []
    @State private var showingHandoffHint = false
    /// Where the scroll is. Set to a card's id (`question.id`, the store's `scrollTarget`), it's applied at the next
    /// layout, so a card still lands at the top when the load puts the messages in above it.
    @State private var position = ScrollPosition(idType: String.self)

    private var thread: WatchThread? { store.threads[threadID] }
    private var row: WatchThreadSummary? { store.row(threadID) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                messages
                ForEach(store.questions(in: threadID)) { question in
                    QuestionCard(threadID: threadID, question: question).id(question.id)
                }
                if let notice = store.notice {
                    Text(notice).font(.caption2).foregroundStyle(.secondary)
                }
                actions
            }
            .scrollTargetLayout()
        }
        .scrollPosition($position, anchor: .top)
        .onChange(of: store.scrollTarget) { _, target in
            // A question push for this thread while it's already open (a new thread's first target is the task's
            // below, and a thread being replaced on the stack leaves it to the new one). Cleared, so the same card can
            // be the target again; reloaded first, as the open copy may not have the new card yet.
            guard let target, store.path.last == threadID else { return }
            store.scrollTarget = nil
            Task {
                await store.loadThread(threadID)
                withAnimation { position.scrollTo(id: target, anchor: .top) }
            }
        }
        .task(id: threadID) {
            store.notice = nil
            let target = store.scrollTarget
            store.scrollTarget = nil
            // The summary's cards are there before the load; scrolled again once the messages are in above them.
            if let target { position.scrollTo(id: target, anchor: .top) }
            await store.loadThread(threadID)
            if let target { position.scrollTo(id: target, anchor: .top) }
        }
        // No navigation title: anything longer than a word ran under the clock. The bot and title head the scroll instead.
        // Handoff: when the thread is open, the iPhone offers it (App Switcher, or the banner on its Lock Screen).
        .userActivity(WatchAPI.handoffActivityType) { activity in
            activity.title = title ?? "Pingu thread"
            activity.isEligibleForHandoff = true
            activity.addUserInfoEntries(from: [WatchAPI.handoffThreadKey: threadID])
        }
        .sheet(isPresented: Binding(get: { store.voice.phase != .idle && store.newChat.stage != .recording },
                                    set: { if !$0, store.newChat.stage != .recording { store.voice.discard() } })) {
            VoiceNoteSheet(threadID: threadID)
        }
        .alert("Open on iPhone", isPresented: $showingHandoffHint) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Unlock your iPhone and open the App Switcher: this thread is waiting at the bottom.")
        }
    }

    /// The bot's name, from the summary's row when there is one, else its id in words ("chief-of-staff" → "Chief Of Staff").
    private var botName: String {
        if let name = row?.botName, !name.isEmpty { return name }
        let id = thread?.bot ?? row?.bot ?? ""
        return id.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// The fetched thread's title, else the one its question cards carry (a thread known only from the Questions page).
    private var title: String? { thread?.title ?? store.summary?.threadTitle(threadID) }

    @ViewBuilder private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text([row?.emoji, botName].compactMap { $0 }.joined(separator: " "))
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            if let title, !title.isEmpty {
                Text(title).font(.headline).lineLimit(2)
            }
        }
    }

    @ViewBuilder private var messages: some View {
        header
        if let error = store.threadErrors[threadID], thread == nil {
            Label(error, systemImage: "iphone.slash").font(.footnote).foregroundStyle(.secondary)
            if let short = row?.short { Text(short).font(.footnote) }
        }
        ForEach(thread?.messages ?? []) { message in
            MessageLine(message: message, expanded: expanded.contains(message.id)) {
                if expanded.contains(message.id) { expanded.remove(message.id) } else { expanded.insert(message.id) }
            }
        }
    }

    /// Record, dictate a reply, and Open on iPhone.
    @ViewBuilder private var actions: some View {
        HStack(spacing: 6) {
            Button {
                Task { await store.voice.start() }
            } label: {
                Image(systemName: "mic.fill").frame(maxWidth: .infinity)
            }
            .tint(.red)
            .accessibilityLabel("Record a voice note")
            TextFieldLink(prompt: Text("Reply")) {
                Image(systemName: "text.bubble.fill").frame(maxWidth: .infinity)
            } onSubmit: { text in
                store.reply(thread: threadID, text: text)
            }
            .accessibilityLabel("Reply")
        }
        Button {
            showingHandoffHint = true
        } label: {
            Label("Open on iPhone", systemImage: "iphone")
                .font(.footnote)
                .frame(maxWidth: .infinity)
        }
    }
}

struct MessageLine: View {
    let message: WatchThread.Message
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Text(expanded ? message.text : message.short)
                .font(.footnote)
                .foregroundStyle(message.role == "user" ? Color.brand : Color.primary)
                .frame(maxWidth: .infinity, alignment: message.role == "user" ? .trailing : .leading)
                .multilineTextAlignment(message.role == "user" ? .trailing : .leading)
        }
        .buttonStyle(.plain)
    }
}

struct VoiceNoteSheet: View {
    let threadID: String
    @Environment(WatchStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                switch store.voice.phase {
                case .recording(let since):
                    TimelineView(.periodic(from: since, by: 0.25)) { context in
                        VStack(spacing: 4) {
                            Image(systemName: "waveform").font(.title2).foregroundStyle(.red).symbolEffect(.variableColor.iterative)
                            Text(Self.clock(context.date.timeIntervalSince(since)))
                                .font(.title3.monospacedDigit())
                            Text("of 2:00").font(.caption2).foregroundStyle(.secondary)
                        }
                        .onChange(of: context.date) { _, _ in store.voice.sample() }
                    }
                    if store.voice.micLooksDead {
                        Text("Can't hear you yet").font(.footnote).foregroundStyle(.orange)
                        retryButton
                    }
                case .finished(_, let duration):
                    Text(Self.clock(duration)).font(.title3.monospacedDigit())
                    Text("Recorded").font(.caption2).foregroundStyle(.secondary)
                case .starting:
                    ProgressView()
                case .ready:
                    Text(store.voice.micJustAllowed ? "Microphone allowed" : "Tap Record to start").font(.footnote)
                    Button {
                        Task { await store.voice.start() }
                    } label: {
                        Label("Record", systemImage: "mic.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                case .failed(let message):
                    Text(message).font(.footnote).multilineTextAlignment(.center)
                    if store.voice.canRetry { retryButton }
                case .idle:
                    EmptyView()
                }
                if canSend {
                    if !store.phoneReachable {
                        Text("iPhone not reachable. The note will send when it's back.")
                            .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    Button {
                        send()
                    } label: {
                        Label("Send", systemImage: "arrow.up.circle.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.brand)
                }
                Button(isFailed ? "Close" : "Discard", role: .destructive) {
                    store.voice.discard()
                    dismiss()
                }
                .font(.footnote)
            }
        }
    }

    private var retryButton: some View {
        Button("Try again") {
            Task { await store.voice.retry() }
        }
        .font(.footnote)
    }

    private var isFailed: Bool { if case .failed = store.voice.phase { true } else { false } }

    private var canSend: Bool {
        switch store.voice.phase {
        case .recording, .finished: true
        default: false
        }
    }

    private func send() {
        guard let note = store.voice.finish() else {
            store.notice = "Nothing was recorded"
            return
        }
        store.sendVoice(thread: threadID, file: note.file, duration: note.duration, levels: note.levels, diag: note.diag)
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
