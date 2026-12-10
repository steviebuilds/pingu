import SwiftUI

#if os(iOS)
struct SidebarView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        List(selection: selection) {
            Section {
                HStack(spacing: RowLayout.spacing) {
                    RowIcon(systemName: "questionmark.bubble")
                    Text("Questions")
                    Spacer(minLength: 4)
                    CountBadge(count: store.questionsOpenCount, prominent: true)
                }
                .selectableRow(SidebarItem.questions)
            }

            if let chief = store.chiefBot {
                Section {
                    botRow(chief)
                }
            }

            if !store.leadBots.isEmpty {
                Section {
                    if store.leadsExpanded {
                        ForEach(store.leadBots) { bot in
                            botRow(bot)
                        }
                    }
                } header: {
                    leadsHeader
                }
            }

            Section {
                let routinesUnread = store.routinesHaveUnread
                HStack(spacing: RowLayout.spacing) {
                    RowIcon(systemName: "clock.arrow.circlepath")
                    Text("Routines")
                    if routinesUnread {
                        Spacer(minLength: 8)
                        Circle()
                            .fill(Color.brand)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue(routinesUnread ? "Unread runs" : "")
                .selectableRow(SidebarItem.routines)
                HStack(spacing: RowLayout.spacing) {
                    RowIcon(systemName: "doc.richtext")
                    Text("Artifacts")
                }
                .selectableRow(SidebarItem.artifacts)
                HStack(spacing: RowLayout.spacing) {
                    RowIcon(systemName: "archivebox")
                    Text("Archived")
                }
                .selectableRow(SidebarItem.archived)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Pingu")
        .modifier(HomeTitle())
        // The compose button sits in the bottom inset, so the list scrolls its last row clear of it.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if store.chiefBot != nil {
                    // The inset sizes its content to fit and centres it, so take the column's width here.
                    NewChiefThreadButton()
                        .padding(.trailing, 20)
                        .containerRelativeFrame(.horizontal, alignment: .trailing)
                        .padding(.bottom, 8)
                }
                ConnectionFooter()
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                SettingsProfileButton()
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }

    private var leadsAccessibilityLabel: String {
        var parts = ["Leads, \(store.leadBots.count)"]
        if !store.leadsExpanded {
            parts += BotSidebarRow.counts(needYou: store.leadsNeedsYouCount, unread: store.leadsUnreadOnlyCount)
            if store.leadsRunning { parts.append("running") }
        }
        return parts.joined(separator: ", ")
    }

    /// "Leads  4 >": a header row that opens and closes the list. While the leads are out of sight
    /// a running dot stands in for the ones on their avatars; the chevron is the one tinted control on the screen.
    private var leadsHeader: some View {
        Button {
            withAnimation(.snappy) { store.setLeadsExpanded(!store.leadsExpanded) }
        } label: {
            HStack(spacing: 8) {
                Text("Leads").groupHeader(prominent: true)
                Spacer(minLength: 4)
                if !store.leadsExpanded, store.leadsRunning { RunningDot() }
                if !store.leadsExpanded, store.leadsNeedsYouCount > 0 {
                    CountBadge(count: store.leadsNeedsYouCount, prominent: true)
                } else {
                    Text("\(store.leadBots.count)")
                        .groupHeader(prominent: true)
                        .monospacedDigit()
                }
                Image(systemName: "chevron.right")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(Color.brand)
                    .rotationEffect(.degrees(store.leadsExpanded ? 90 : 0))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(leadsAccessibilityLabel)
        .accessibilityValue(store.leadsExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(store.leadsExpanded ? "Hides the leads" : "Shows the leads")
    }
}

/// Shared spacing between a row's icon column and its text.
enum RowLayout {
    static let spacing: CGFloat = 12
}

/// The round button at the top right, like TestFlight's profile picture, that opens Settings: on the
/// home, and on iPhone also on a thread list, so Settings is one tap away there too.
struct SettingsProfileButton: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        Button {
            store.showingSettings = true
        } label: {
            ProfileAvatar()
        }
        .accessibilityLabel("Settings")
    }
}

private struct ProfileAvatar: View {
    var body: some View {
        Image(systemName: "person.fill")
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(
                LinearGradient(
                    colors: [Color.accentFill.mix(with: .white, by: 0.06), Color.accentFill],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                in: Circle()
            )
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

/// The round compose button at the bottom right: one tap opens a new Chief of Staff thread with
/// the keyboard up, from wherever the home was scrolled to.
private struct NewChiefThreadButton: View {
    @Environment(AppStore.self) private var store
    @ScaledMetric(relativeTo: .title2) private var scaled: CGFloat = 56
    private var size: CGFloat { min(scaled, 72) }

    var body: some View {
        Button {
            store.startNewThread(bot: PinguDefaults.chiefOfStaff)
        } label: {
            Image(systemName: "square.and.pencil")
                .font(.title2.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(Color.accentFill).interactive(), in: Circle())
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .accessibilityLabel("New thread with Chief of Staff")
    }
}

extension SidebarView {
    /// Closing Leads removes the open lead's row, and AppKit then writes nil to the selection.
    /// That would close the open thread, so a nil is ignored while a hidden lead is selected. A write of the value
    /// already there is dropped, so the list echoing a selection made in code doesn't start another update.
    fileprivate var selection: Binding<SidebarItem?> {
        Binding(
            get: { store.sidebarSelection },
            set: { newValue in
                if newValue == store.sidebarSelection { return }
                if newValue == nil, !store.leadsExpanded, case .bot(let botID)? = store.sidebarSelection, store.isLead(botID) { return }
                store.sidebarSelection = newValue
            }
        )
    }

    fileprivate func botRow(_ bot: Bot) -> some View {
        BotSidebarRow(bot: bot, running: store.isBotRunning(bot.id), needYou: store.needsYouCount(bot: bot.id),
                      unread: store.unreadOnlyCount(bot: bot.id))
            .selectableRow(SidebarItem.bot(bot.id))
            .contextMenu { Button("Bot Settings…", systemImage: "slider.horizontal.3") { store.editBot(bot.id) } }
    }
}

struct BotSidebarRow: View {
    let bot: Bot
    let running: Bool
    var needYou = 0
    var unread = 0

    var body: some View {
        HStack(spacing: RowLayout.spacing) {
            RowAvatar(botID: bot.id, running: running)
            Text(bot.name)
                .accessibilityValue((Self.counts(needYou: needYou, unread: unread) + (running ? ["running"] : [])).joined(separator: ", "))
            Spacer(minLength: 4)
            CountBadge(count: needYou, prominent: true)
                .accessibilityHidden(true)
        }
    }

    /// "2 need you", "5 unread": the words for a bot's counts.
    static func counts(needYou: Int, unread: Int) -> [String] {
        var parts: [String] = []
        if needYou > 0 { parts.append("\(needYou) need\(needYou == 1 ? "s" : "") you") }
        if unread > 0 { parts.append("\(unread) unread") }
        return parts
    }
}
private struct HomeTitle: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        if sizeClass == .compact {
            // The system's own "large title on the top row" (TestFlight's "Apps" row): leading,
            // level with the profile button, Dynamic Type and VoiceOver handled for us.
            content.toolbarTitleDisplayMode(.inlineLarge)
        } else {
            content.navigationBarTitleDisplayMode(.large)
        }
    }
}


#endif

struct CountBadge: View {
    let count: Int
    let prominent: Bool

    var body: some View {
        if count > 0 {
            Text("\(count)")
                #if os(macOS)
                .font(.system(size: 10.5, weight: .semibold))
                .padding(.horizontal, 5)
                .frame(minWidth: 16, minHeight: 16)
                #else
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                #endif
                .monospacedDigit()
                .foregroundStyle(prominent ? Color.white : Color.secondary)
                .background(prominent ? AnyShapeStyle(Color.accentFill) : AnyShapeStyle(.quaternary), in: Capsule())
        }
    }
}

struct ConnectionFooter: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        if store.serverUpdating {
            // A deploy is under way: calm and brief, never a failure. The thread list stays as it was.
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Server updating…").font(.callout).foregroundStyle(.secondary)
                    Text("Bots will carry on after the update.").font(.caption).foregroundStyle(.tertiary)
                }
                Spacer()
            }
            .padding(12)
        } else if let problem = store.connectionProblem {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .foregroundStyle(.orange)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Offline").font(.callout.weight(.semibold))
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button("Retry") { store.reconnectNow() }
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
            .padding(12)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(10)
        } else if store.isConnecting {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Connecting…").font(.callout).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(12)
        }
    }
}
