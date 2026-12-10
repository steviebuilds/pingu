import SwiftUI

private extension AppStore {
    var routinesNote: String { "Read-only. Schedules are managed on \(serverName) by scripts/install-timers.sh." }
}

/// Content column for the Routines destination.
struct RoutinesListView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var store = store
        List(selection: $store.routineSelection) {
            if let error = store.routinesError, !store.routines.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Couldn't refresh: \(error)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Retry") { Task { await store.loadRoutines(force: true) } }
                        .buttonStyle(.borderless)
                }
            }
            #if os(iOS)
            // One card of routines with the note as its footer.
            Section {
                ForEach(store.routines) { routine in
                    RoutineRow(routine: routine)
                        .selectableRow(routine.id)
                }
            } footer: {
                if !store.routines.isEmpty { Text(store.routinesNote) }
            }
            #else
            ForEach(store.routines) { routine in
                RoutineRow(routine: routine)
                    .selectableRow(routine.id)
            }
            if !store.routines.isEmpty {
                Text(store.routinesNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
                    .listRowSeparator(.hidden)
            }
            #endif
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .overlay { emptyState }
        .refreshable { await store.loadRoutines(force: true) }
        #if os(macOS)
        // On the iPhone, pull to refresh does this.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await store.loadRoutines(force: true) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(PlainIconButtonStyle())
                .help("Refresh routines (⌘R)")
            }
            .sharedBackgroundVisibility(.hidden)
        }
        #endif
    }

    @ViewBuilder
    private var emptyState: some View {
        if store.needsServerURL {
            ServerAddressPrompt()
        } else if !store.routinesLoaded {
            // Loader first; the error only once the connection has really failed.
            if let problem = store.connectionProblem {
                ContentUnavailableView {
                    Label("Can't load routines", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Retry") { store.reconnectNow() }
                }
            } else {
                LoadingStateView(title: store.serverUpdating ? "Server updating…" : (store.connection != .connected ? "Connecting…" : nil))
            }
        } else if store.routines.isEmpty {
            if store.routinesUnsupported {
                // An older server answers 404: calm, not an error.
                ContentUnavailableView(
                    "Server update pending",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Routines will appear once the Pingu server is updated.")
                )
            } else if let error = store.routinesError {
                ContentUnavailableView {
                    Label("Can't load routines", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(error)
                } actions: {
                    Button("Retry") { Task { await store.loadRoutines(force: true) } }
                }
            } else {
                ContentUnavailableView("No routines", systemImage: "clock.arrow.circlepath", description: Text("Nothing is scheduled on the server."))
            }
        }
    }
}

struct RoutineRow: View {
    let routine: Routine
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // The unread dot of the thread rows, in a column kept only while the server lists runs (1.30.0).
            if store.listsRuns(routine) {
                Circle()
                    .fill(store.routineHasUnread(routine) ? Color.brand : Color.clear)
                    .frame(width: 8, height: 8)
                    .padding(.top, 6)
                    .padding(.trailing, -4)
                    .accessibilityLabel(store.routineHasUnread(routine) ? "Unread runs" : "")
                    .accessibilityHidden(!store.routineHasUnread(routine))
            }
            #if os(iOS)
            if !dynamicTypeSize.isAccessibilitySize {
                RowAvatar(botID: routine.bot)
                    .padding(.top, 1)
            }
            #else
            BotAvatar(botID: routine.bot, size: 28)
                .padding(.top, 1)
            #endif
            // Fixed height per mode: macOS List doesn't re-measure rows whose text grows later.
            VStack(alignment: .leading, spacing: 3) {
                Text(routine.name)
                    .fontWeight(.medium)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                Text(routine.description)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    #if os(iOS)
                    .lineLimit(2)
                    #else
                    .lineLimit(2, reservesSpace: true)
                    #endif
                HStack(spacing: 4) {
                    Image(systemName: routine.active ? "clock" : "pause.circle")
                    #if os(iOS)
                    Text((routine.active ? routine.schedule : "Not scheduled") + " · " + store.botName(routine.bot))
                    #else
                    Text(routine.active ? routine.schedule : "Not scheduled")
                    #endif
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    runTimes(now: context.date)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                #if os(macOS)
                Text(store.botName(routine.bot))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                #endif
            }
        }
        #if os(macOS)
        .padding(.vertical, 4)
        #endif
        .opacity(routine.active ? 1 : 0.65)
    }

    /// Always two lines, so every row has the same height whatever the width.
    private func runTimes(now: Date) -> some View {
        let next = routine.active ? routine.nextRun.map { RoutineTime.short($0, now: now) } : nil
        let last = routine.lastRun.map { RoutineTime.short($0, now: now) }
        #if os(iOS)
        return Text("Next: \(next ?? "—") · Last: \(last ?? "never")")
            .monospacedDigit()
            .lineLimit(2)
        #else
        return VStack(alignment: .leading, spacing: 1) {
            Text("Next: \(next ?? "—")")
            Text("Last: \(last ?? "never")")
        }
        .monospacedDigit()
        .lineLimit(1)
        #endif
    }
}

/// Detail column for the selected routine.
struct RoutineDetailView: View {
    let routineID: String
    @Environment(AppStore.self) private var store

    var body: some View {
        let routine = store.routines.first(where: { $0.id == routineID })
        Group {
            if let routine {
                // Relative times ("in 25m") stay current while the page is open.
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    details(routine, now: context.date)
                }
                .screenTitle(routine.name)
            } else {
                ContentUnavailableView("Routine not found", systemImage: "clock.arrow.circlepath", description: Text("It may have been removed on the server."))
            }
        }
        // Its recent runs, once the server is one that lists them; SSE keeps them current from there.
        .task(id: (routine?.unread != nil) ? routineID : nil) {
            if routine?.unread != nil { await store.loadRoutineRuns(routineID) }
        }
    }

    private func details(_ routine: Routine, now: Date) -> some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 14) {
                    BotAvatar(botID: routine.bot, size: 48)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(routine.name).font(.title2.weight(.semibold))
                        Text("Starts \(store.botName(routine.bot))")
                            .foregroundStyle(.secondary)
                        if !routine.description.isEmpty {
                            Text(routine.description)
                                .padding(.top, 4)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
            }

            if store.listsRuns(routine) {
                recentRuns(routine, now: now)
            }

            Section {
                if routine.active {
                    LabeledContent("Schedule", value: routine.schedule)
                } else {
                    LabeledContent("Schedule") {
                        Text("Not scheduled").foregroundStyle(Color.cautionText)
                    }
                    if !routine.schedule.isEmpty {
                        LabeledContent("Intended", value: routine.schedule)
                    }
                }
                LabeledContent("Time zone", value: routine.timeZone ?? "Same in every time zone")
                if let onCalendar = routine.onCalendar, !onCalendar.isEmpty {
                    LabeledContent("OnCalendar") {
                        Text(onCalendar).monospaced().textSelection(.enabled)
                    }
                }
                runRow("Next run", date: routine.active ? routine.nextRun : nil, now: now, missing: "None")
                runRow("Last run", date: routine.lastRun, now: now, missing: "Never")
            } header: {
                Text("Schedule").groupHeader()
            }

            Section {
                LabeledContent("Kind", value: kindLabel(routine.kind))
                if let follows = routine.follows, !follows.isEmpty {
                    LabeledContent("Follows") {
                        Text(follows).monospaced().textSelection(.enabled)
                    }
                }
            } header: {
                Text("What it does").groupHeader()
            } footer: {
                if store.listsRuns(routine), routine.prompt?.isEmpty ?? true { note }
            }

            if let prompt = routine.prompt, !prompt.isEmpty {
                Section {
                    Text(prompt).textSelection(.enabled)
                } header: {
                    Text("Prompt").groupHeader()
                } footer: {
                    if store.listsRuns(routine) { note }
                }
            }

            if !store.listsRuns(routine) {
                lastThread(routine)
            }
        }
        .formStyle(.grouped)
    }

    private var note: some View {
        Text(store.routinesNote).padding(.top, footerInset)
    }

    /// The routine's runs, newest first (server 1.30.0). Promoted ones carry the list they moved to.
    @ViewBuilder
    private func recentRuns(_ routine: Routine, now: Date) -> some View {
        let runs = store.routineRuns(routine.id)
        Section {
            if runs.isEmpty {
                if store.routineRunsLoading.contains(routine.id) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading runs…").foregroundStyle(.secondary)
                    }
                } else {
                    Text("No runs to show").foregroundStyle(.secondary)
                    Text(routine.kind == .script
                         ? "This script only starts a thread when it finds something."
                         : "Runs that end with nothing to report are deleted.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(runs) { run in
                    #if os(iOS)
                    NavigationLink(value: RoutineRunRoute(threadID: run.id)) {
                        RoutineRunRow(run: run, routine: routine, now: now)
                    }
                    #else
                    Button {
                        store.openRun(run.id, routine: routine.id)
                    } label: {
                        HStack(spacing: 8) {
                            RoutineRunRow(run: run, routine: routine, now: now)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    #endif
                }
            }
        } header: {
            Text("Recent runs").groupHeader()
        }
    }

    /// Before server 1.30.0: the last thread the routine started, opened in its bot's list.
    private func lastThread(_ routine: Routine) -> some View {
            Section {
                if routine.lastThreadId != nil {
                    Button {
                        store.openLastThread(of: routine)
                    } label: {
                        Label("Open last thread", systemImage: "arrow.right.circle")
                    }
                    if let at = routine.lastThreadAt {
                        LabeledContent("Started", value: RoutineTime.full(at))
                    }
                } else if let at = routine.lastThreadAt {
                    // The thread was deleted: most script runs end with nothing to report.
                    LabeledContent("Last thread", value: RoutineTime.full(at))
                    Text("Closed with nothing to report.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text("No thread yet").foregroundStyle(.secondary)
                    if routine.kind == .script {
                        Text("This script only starts a thread when it finds something.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Last thread").groupHeader()
            } footer: {
                note
            }
    }

    @ViewBuilder
    private func runRow(_ title: String, date: Date?, now: Date, missing: String) -> some View {
        LabeledContent(title) {
            if let date {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(RoutineTime.full(date))
                    Text(RoutineTime.short(date, now: now)).font(.caption).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.trailing)
            } else {
                Text(missing).foregroundStyle(.secondary)
            }
        }
    }

    private var footerInset: CGFloat {
        #if os(macOS)
        6
        #else
        0
        #endif
    }

    private func kindLabel(_ kind: RoutineKind) -> String {
        switch kind {
        case .prompt: "Sends a prompt to the bot"
        case .script: "Runs a script (no model)"
        case .unknown: "Unknown"
        }
    }
}

/// A run pushed on its routine's page (iPhone).
struct RoutineRunRoute: Hashable {
    let threadID: String
}

/// One of a routine's recent runs: unread dot, title, when it started and its preview. The bot's avatar shows when a
/// run was started for another bot (heartbeat jobs for the leads); a promoted run says which list it moved to.
struct RoutineRunRow: View {
    let run: ChatThread
    let routine: Routine
    let now: Date
    @Environment(AppStore.self) private var store

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(run.unread ? Color.brand : Color.clear)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
            if run.bot != routine.bot {
                BotAvatar(botID: run.bot, size: 22)
                    .padding(.top, 1)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if run.needsYou {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                    }
                    Text(run.displayTitle)
                        .fontWeight(run.unread || run.needsYou ? .semibold : .regular)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if run.status == .running {
                        RowSpinner()
                    }
                    Text(RelativeTime.short(run.createdAt, now: now))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                let preview = Labels.previewLine(run.preview)
                if !preview.isEmpty {
                    Text(preview)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if run.promoted {
                    Text("In \(store.botName(run.bot))")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.brand)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.brand.opacity(0.12)))
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(run.unread ? "Unread" : "")
    }
}

struct RoutinesPlaceholderView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        #if os(macOS)
        QuietEmptyState(title: "Pick a routine", systemImage: "clock.arrow.circlepath")
        #else
        ContentUnavailableView("Pick a routine", systemImage: "clock.arrow.circlepath", description: Text(store.routinesNote))
        #endif
    }
}
