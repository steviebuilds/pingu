import SwiftUI

struct NewChatPage: View {
    @Environment(WatchStore.self) private var store

    var body: some View {
        Group {
            if case .recording(let since) = store.voice.phase, store.newChat.stage == .recording {
                TimelineView(.periodic(from: since, by: 0.25)) { context in
                    content(.recording(elapsed: context.date.timeIntervalSince(since), levels: store.voice.recentLevels(NewChatWaveform.bars),
                                       micLooksDead: store.voice.micLooksDead))
                        .onChange(of: context.date) { _, _ in store.voice.sample() }
                }
            } else {
                content(screen)
            }
        }
        .navigationTitle { PageTitle("New chat") }
        .onChange(of: store.voice.phase == .idle) { _, idle in
            if idle { store.newChatRecorderIdle() }
        }
    }

    private func content(_ screen: NewChatScreen) -> some View {
        NewChatContent(screen: screen, who: who, phoneReachable: store.phoneReachable, actions: actions)
    }

    private var who: String {
        let row = store.summary?.cosRows.first
        return "\(row?.emoji ?? "🐧") \(row?.botName ?? "Chief of Staff")"
    }

    private var screen: NewChatScreen {
        switch store.newChat.stage {
        case .idle: return .idle(micJustAllowed: false)
        case .recording:
            switch store.voice.phase {
            case .idle, .starting, .recording: return .starting
            case .ready: return .idle(micJustAllowed: store.voice.micJustAllowed)
            case .finished(_, let duration): return .recorded(duration: duration)
            case .failed(let message): return .micFailed(message, canRetry: store.voice.canRetry)
            }
        case .sending: return .sending
        case .sent(let threadID): return .sent(threadID: threadID)
        case .queued(let message): return .queued(message)
        case .failed(let why, let willRetry): return .failed(why, willRetry: willRetry)
        }
    }

    private var actions: NewChatContent.Actions {
        NewChatContent.Actions(
            talk: {
                if store.newChat.stage == .recording {
                    Task { await store.voice.start() }
                } else {
                    store.recordNewChat()
                }
            },
            stop: { store.sendNewChat() },
            cancel: { store.cancelNewChat() },
            retryMic: { Task { await store.voice.retry() } },
            open: { store.openNewChat() },
            again: { store.resetNewChat() })
    }
}

enum NewChatScreen: Equatable {
    case idle(micJustAllowed: Bool)
    case starting
    case recording(elapsed: TimeInterval, levels: [Double], micLooksDead: Bool)
    case recorded(duration: Double)
    case micFailed(String, canRetry: Bool)
    case sending
    case sent(threadID: String?)
    case queued(String)
    case failed(String, willRetry: Bool)
}

struct NewChatContent: View {
    struct Actions {
        var talk: () -> Void = {}
        var stop: () -> Void = {}
        var cancel: () -> Void = {}
        var retryMic: () -> Void = {}
        var open: () -> Void = {}
        var again: () -> Void = {}
    }

    let screen: NewChatScreen
    let who: String
    let phoneReachable: Bool
    var actions = Actions()

    var body: some View {
        GeometryReader { proxy in
            let big = min(proxy.size.width * 0.48, 88)
            ScrollView {
                VStack(spacing: 8) {
                    switch screen {
                    case .idle(let micJustAllowed):
                        idle(big: big, micJustAllowed: micJustAllowed)
                    case .starting:
                        ProgressView().controlSize(.large).frame(width: big, height: big)
                        Text("Getting the mic ready").font(.footnote).foregroundStyle(.secondary)
                        cancelButton
                    case .recording(let elapsed, let levels, let micLooksDead):
                        recording(big: big, elapsed: elapsed, levels: levels, micLooksDead: micLooksDead)
                    case .recorded(let duration):
                        clock(duration, caption: "Recorded")
                        controls(big: big)
                    case .micFailed(let message, let canRetry):
                        outcome("mic.slash.fill", .orange, title: "Mic didn't start", detail: message, big: big)
                        if canRetry {
                            Button("Try again", action: actions.retryMic).font(.footnote)
                        }
                        cancelButton
                    case .sending:
                        ProgressView().controlSize(.large).frame(width: big * 0.7, height: big * 0.7)
                        Text("Sending…").font(.headline)
                        Text("Starting a chat with \(who)").font(.footnote).foregroundStyle(.secondary)
                    case .sent(let threadID):
                        outcome("checkmark.circle.fill", .green, title: "New chat started",
                                detail: threadID == nil ? "It's on your iPhone and Mac" : nil, big: big)
                        if threadID != nil {
                            Button("Open chat", action: actions.open).buttonStyle(.borderedProminent).tint(.brand)
                            Button(action: actions.again) {
                                Label("New chat", systemImage: "mic.fill").font(.footnote)
                                    .padding(EdgeInsets(top: 8, leading: 12, bottom: 20, trailing: 12))
                                    .contentShape(Rectangle())
                                    .padding(EdgeInsets(top: -8, leading: -12, bottom: -20, trailing: -12))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.brand)
                        } else {
                            againButton
                        }
                    case .queued(let message):
                        outcome("iphone.slash", .orange, title: "Waiting for iPhone", detail: message, big: big)
                        doneButton
                    case .failed(let why, let willRetry):
                        outcome("exclamationmark.triangle.fill", .red, title: willRetry ? "Not sent yet" : "Couldn't send",
                                detail: willRetry ? "\(Self.sentence(why)). Will try again." : Self.sentence(why), big: big)
                        if willRetry { doneButton } else { againButton }
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
    }

    private func idle(big: CGFloat, micJustAllowed: Bool) -> some View {
        VStack(spacing: 8) {
            Text(who).font(.footnote).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            Button(action: actions.talk) {
                Image(systemName: "mic.fill")
                    .font(.system(size: big * 0.4, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: big, height: big)
                    .background(Circle().fill(Color.brand))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Talk to \(who)")
            Text(micJustAllowed ? "Microphone allowed. Tap to talk" : "Tap to talk").font(.footnote)
            if !phoneReachable {
                Label("iPhone away, will send later", systemImage: "iphone.slash")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func recording(big: CGFloat, elapsed: TimeInterval, levels: [Double], micLooksDead: Bool) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                Circle().fill(.red).frame(width: 7, height: 7)
                Text(VoiceNoteSheet.clock(elapsed)).font(.title3.monospacedDigit().weight(.semibold))
                Text("/ 2:00").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            NewChatWaveform(levels: levels)
                .frame(height: 30)
                .padding(.horizontal, 4)
            if micLooksDead {
                HStack(spacing: 6) {
                    Text("Can't hear you yet").font(.caption2).foregroundStyle(.orange)
                    Button("Try again", action: actions.retryMic).font(.caption2).buttonStyle(.plain).foregroundStyle(Color.brand)
                }
            }
            controls(big: big * 0.85)
        }
    }

    private func clock(_ seconds: Double, caption: String) -> some View {
        VStack(spacing: 2) {
            Text(VoiceNoteSheet.clock(seconds)).font(.title3.monospacedDigit().weight(.semibold))
            Text(caption).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func controls(big: CGFloat) -> some View {
        let small = max(30, big * 0.42)
        let reach = max(0, (44 - small) / 2)
        return HStack {
            Button(action: actions.cancel) {
                Image(systemName: "xmark")
                    .font(.system(size: small * 0.4, weight: .bold))
                    .frame(width: small, height: small)
                    .background(Circle().fill(.gray.opacity(0.3)))
                    .padding(reach)
                    .contentShape(Rectangle())
                    .padding(-reach)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Discard")
            Spacer(minLength: 4)
            Button(action: actions.stop) {
                RoundedRectangle(cornerRadius: big * 0.08)
                    .fill(.white)
                    .frame(width: big * 0.32, height: big * 0.32)
                    .frame(width: big, height: big)
                    .background(Circle().fill(.red))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop and send")
            Spacer(minLength: 4)
            Color.clear.frame(width: small, height: small)
        }
        .padding(.horizontal, 4)
    }

    private func outcome(_ symbol: String, _ color: Color, title: String, detail: String?, big: CGFloat) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: min(30, big * 0.34))).foregroundStyle(color)
            Text(title).font(.headline)
            if let detail {
                Text(detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static func sentence(_ text: String) -> String {
        text.hasPrefix("iPhone") ? text : text.prefix(1).uppercased() + text.dropFirst()
    }

    private var cancelButton: some View {
        Button("Cancel", role: .destructive, action: actions.cancel).font(.footnote).buttonStyle(.plain).foregroundStyle(.red)
    }

    private var doneButton: some View {
        Button("Done", action: actions.again).font(.footnote).buttonStyle(.bordered)
    }

    private var againButton: some View {
        Button(action: actions.again) {
            Label("New chat", systemImage: "mic.fill").font(.footnote)
        }
        .buttonStyle(.bordered)
    }
}

struct NewChatWaveform: View {
    static let bars = 24
    let levels: [Double]

    var body: some View {
        let shown = Array(repeating: 0, count: max(0, Self.bars - levels.count)) + levels.suffix(Self.bars)
        GeometryReader { proxy in
            let step = proxy.size.width / CGFloat(Self.bars)
            HStack(alignment: .center, spacing: step * 0.35) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, level in
                    Capsule()
                        .fill(.red)
                        .frame(width: step * 0.65, height: max(3, proxy.size.height * CGFloat(min(1, max(0, level)))))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityHidden(true)
    }
}
