import AppKit
import SwiftUI

struct MenuBarLabel: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Not from the cache: the count is news only once the server has answered.
        let count = store.hasLoadedOnce ? store.inboxCount : 0
        HStack(spacing: 3) {
            if NSImage(named: "MenuBarGlyph") != nil {
                Image("MenuBarGlyph")
            } else {
                Image(systemName: "bird.fill")
            }
            if count > 0 {
                Text("\(count)")
                    .monospacedDigit()
            }
        }
        .onAppear {
            // The label lives as long as the app, so it can reopen the window
            // after it's been closed (notification clicks, Dock clicks).
            let open = openWindow
            if store.showMainWindow == nil {
                store.showMainWindow = {
                    open(id: "main")
                    NSApplication.shared.activate()
                }
            }
        }
    }
}

struct MenuBarPanel: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @State private var question = ""
    @State private var sending = false
    @State private var sent: ChatThread?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                PinguMarkView(size: 24)
                Text("Pingu").font(.headline)
                Spacer()
                connectionBadge
            }

            HStack(spacing: 8) {
                TextField("Ask Chief of Staff…", text: $question)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($fieldFocused)
                    .onSubmit(send)
                    .disabled(sending)
                Button(action: send) {
                    if sending {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .bold))
                    }
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .tint(Color.accentFill)
                .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            if let sent {
                Button {
                    open(sent.id)
                } label: {
                    Label("Sent to Chief of Staff. Open thread", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                }
                .buttonStyle(.link)
            }

            Divider()

            Button(action: openChief) {
                HStack {
                    Text("Needs you")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if store.inboxCount > 0 {
                        Text("\(store.inboxCount)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open the Chief of Staff's threads")

            let needYou = Array(store.inboxThreads.prefix(8))
            if needYou.isEmpty {
                Text("Nothing needs you.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 2) {
                    ForEach(needYou) { thread in
                        MenuThreadRow(thread: thread) { open(thread.id) }
                    }
                }
            }

            Divider()

            HStack {
                Button("Open Pingu") { openMain() }
                Spacer()
                SettingsLink { Text("Settings…") }
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
        .padding(14)
        .frame(width: 360)
        .onAppear { fieldFocused = true }
    }

    @ViewBuilder
    private var connectionBadge: some View {
        if store.serverUpdating {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("Server updating…").font(.caption).foregroundStyle(.secondary)
            }
        } else if store.connectionProblem != nil {
            Label("Offline", systemImage: "bolt.horizontal.circle")
                .font(.caption)
                .foregroundStyle(Color.cautionText)
        } else if store.connection == .connected {
            Circle().fill(.green).frame(width: 8, height: 8).help("Connected")
        } else if store.needsServerURL {
            Text("No server").font(.caption).foregroundStyle(.secondary).help("Enter the server address in Settings")
        } else {
            ProgressView().controlSize(.mini)
        }
    }

    private func send() {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        sending = true
        Task {
            if let thread = await store.createThread(bot: PinguDefaults.chiefOfStaff, text: text, model: nil, effort: nil, attachments: [], select: false) {
                sent = thread
                question = ""
            }
            sending = false
        }
    }

    private func openMain() {
        openWindow(id: "main")
        NSApplication.shared.activate()
    }

    private func open(_ id: String) {
        openMain()
        store.openThread(id)
    }

    private func openChief() {
        openMain()
        store.selectSidebar(.bot(PinguDefaults.chiefOfStaff))
    }
}

private struct MenuThreadRow: View {
    let thread: ChatThread
    let action: () -> Void
    @Environment(AppStore.self) private var store
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                BotAvatar(botID: thread.bot, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if thread.needsYou {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                        }
                        Text(thread.displayTitle)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(RelativeTime.short(thread.updatedAt))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(Labels.previewLine(thread.preview))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(hovering ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
