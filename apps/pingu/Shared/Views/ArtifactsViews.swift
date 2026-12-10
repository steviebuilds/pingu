import SwiftUI

struct ArtifactsListView: View {
    @Environment(AppStore.self) private var store
    @State private var newTitle = ""

    var body: some View {
        @Bindable var artifacts = store.artifacts
        List(selection: $artifacts.selection) {
            if let error = artifacts.error, !artifacts.list.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Couldn't refresh: \(error)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Retry") { Task { await artifacts.load() } }
                        .buttonStyle(.borderless)
                }
            }
            #if os(iOS)
            Section {
                rows
            }
            #else
            rows
            #endif
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .overlay { emptyState }
        .refreshable { await artifacts.load() }
        .task(id: store.connection == .connected) { await artifacts.load() }
        .alert("New Artifact", isPresented: $artifacts.naming) {
            TextField("Title", text: $newTitle)
            Button("Cancel", role: .cancel) { newTitle = "" }
            Button("Create") {
                let title = newTitle
                newTitle = ""
                Task { await artifacts.create(title: title) }
            }
        }
    }

    private var rows: some View {
        ForEach(store.artifacts.list) { artifact in
            ArtifactRow(artifact: artifact)
                .selectableRow(artifact.id)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        let artifacts = store.artifacts
        if store.needsServerURL {
            ServerAddressPrompt()
        } else if !artifacts.loaded {
            if let problem = store.connectionProblem {
                ContentUnavailableView {
                    Label("Can't load artifacts", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Retry") { store.reconnectNow() }
                }
            } else {
                LoadingStateView(title: store.serverUpdating ? "Server updating…" : (store.connection != .connected ? "Connecting…" : nil))
            }
        } else if artifacts.list.isEmpty {
            if artifacts.unsupported {
                ContentUnavailableView(
                    "Server update pending",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Artifacts will appear once the Pingu server is updated.")
                )
            } else if artifacts.error != nil {
                ContentUnavailableView {
                    Label("Can't load artifacts", systemImage: "wifi.exclamationmark")
                } description: {
                    Text("The server's answer couldn't be read. Try again in a moment.")
                } actions: {
                    Button("Retry") { Task { await artifacts.load() } }
                }
            } else {
                ContentUnavailableView("No artifacts", systemImage: "doc.richtext")
            }
        }
    }
}

struct ArtifactRow: View {
    let artifact: Artifact
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            #if os(iOS)
            if !dynamicTypeSize.isAccessibilitySize {
                RowIcon(systemName: artifact.isBoard ? "rectangle.3.group" : "doc.richtext")
            }
            #else
            Image(systemName: artifact.isBoard ? "rectangle.3.group" : "doc.richtext")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Color.brand)
                .frame(width: 28, height: 28)
            #endif
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(artifact.displayTitle)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(RelativeTime.short(artifact.updatedAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(Self.previewLine(artifact.preview))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
            }
        }
        .padding(.vertical, 3)
    }

    static func previewLine(_ preview: String) -> String {
        preview
            .split(whereSeparator: \.isNewline)
            .map { line -> String in
                var text = line.trimmingCharacters(in: .whitespaces)
                for marker in ["#", "- [ ] ", "- [x] ", "- ", "* ", "> "] {
                    while text.hasPrefix(marker) { text = String(text.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces) }
                }
                return text
            }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .replacingOccurrences(of: #"(\*\*|__|~~|`)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?<![\w*])\*(?=\S)([^*]+?)(?<=\S)\*(?![\w*])"#, with: "$1", options: .regularExpression)
    }
}

struct ArtifactsPlaceholderView: View {
    var body: some View {
        #if os(macOS)
        QuietEmptyState(title: "Pick an artifact", systemImage: "doc.richtext")
        #else
        ContentUnavailableView("Pick an artifact", systemImage: "doc.richtext")
        #endif
    }
}

struct ArtifactDetailView: View {
    let artifactID: String
    @Environment(AppStore.self) private var store
    @State private var editor: ArtifactEditorModel

    init(artifactID: String) {
        self.artifactID = artifactID
        _editor = State(initialValue: AppStore.shared.artifacts.editor(for: artifactID))
    }

    private var artifact: Artifact? { store.artifacts.artifact(artifactID) }
    private var title: String { artifact?.displayTitle ?? "Artifact" }

    private var subtitle: String {
        if editor.phase == .gone { return "Deleted" }
        if editor.conflict != nil || editor.lastError != nil { return "Not saved" }
        if editor.saving || editor.dirty { return "Saving…" }
        guard let artifact else { return "" }
        if artifact.isBoard { return "Live board" }
        return "Edited \(RelativeTime.short(artifact.updatedAt))"
    }

    var body: some View {
        @Bindable var artifacts = store.artifacts
        layout
            .screenTitle(title)
            #if os(macOS)
            .navigationSubtitle(subtitle)
            #endif
            .toolbar {
                #if os(macOS)
                ToolbarItem(placement: .automatic) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 14.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(subtitle)
                            .font(.system(size: TypeScale.footnote))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.leading, 6)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible)
                #else
                ToolbarItem(placement: .principal) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityAddTraits(.isHeader)
                }
                #endif
                if ShareToolbarButton.available(artifact, store: store), let artifact {
                    ToolbarItem(placement: .primaryAction) { ShareToolbarButton(artifact: artifact) }
                    #if os(macOS)
                    .sharedBackgroundVisibility(.hidden)
                    #endif
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        withAnimation(.snappy) { artifacts.chatShown.toggle() }
                    } label: {
                        Label("Chat", systemImage: "bubble.left.and.bubble.right")
                            .symbolVariant(artifacts.chatShown ? .fill : .none)
                    }
                    #if os(macOS)
                    .buttonStyle(PlainIconButtonStyle())
                    #endif
                    .help(artifacts.chatShown ? "Hide chat" : "Show chat")
                }
                #if os(macOS)
                .sharedBackgroundVisibility(.hidden)
                #endif
            }
            #if os(iOS)
            .sheet(isPresented: $artifacts.chatShown) {
                NavigationStack {
                    ArtifactChatPanel(artifactID: artifactID)
                        .ignoresSafeArea(.container, edges: .horizontal)
                        .navigationTitle("Chat")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { artifacts.chatShown = false }
                            }
                        }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .horizontal)
                .presentationDetents([.medium, .large])
                .environment(store)
            }
            #endif
            .shareSheet(for: artifactID)
            .task(id: artifactID) {
                store.artifacts.openEditor = editor
                editor.visible = true
                if artifact?.isBoard != true, editor.phase != .ready { await editor.load() }
            }
            .onDisappear {
                editor.visible = false
                editor.flush()
                if store.artifacts.openEditor === editor { store.artifacts.openEditor = nil }
            }
    }

    @ViewBuilder
    private var layout: some View {
        #if os(macOS)
        HStack(spacing: 0) {
            mainPane
            if store.artifacts.chatShown {
                Divider()
                ArtifactChatPanel(artifactID: artifactID)
                    .frame(width: 360)
                    .transition(.move(edge: .trailing))
            }
        }
        #else
        mainPane
        #endif
    }

    @ViewBuilder
    private var mainPane: some View {
        if let artifact, artifact.isBoard {
            BoardPane(artifact: artifact).id(artifact.viewUrl ?? artifact.id)
        } else {
            editorPane
        }
    }

    private var editorPane: some View {
        VStack(spacing: 0) {
            if editor.conflict != nil {
                ArtifactConflictBanner(editor: editor)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            ZStack {
                ArtifactEditorWebView(model: editor)
                    .opacity(editor.phase == .ready && editor.contentShown ? 1 : 0)
                    .allowsHitTesting(editor.phase == .ready)
                switch editor.phase {
                case .loading:
                    ProgressView()
                case .failed(let message):
                    ContentUnavailableView {
                        Label("Can't open \(title)", systemImage: "doc.richtext")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Retry") { Task { await editor.load() } }
                    }
                case .ready:
                    if !editor.contentShown { ProgressView() }
                case .gone:
                    ContentUnavailableView("Deleted", systemImage: "trash", description: Text("\(title) was deleted."))
                }
            }
        }
        .animation(.snappy, value: editor.conflict != nil)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ArtifactConflictBanner: View {
    let editor: ArtifactEditorModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                message
                Spacer(minLength: 8)
                actions
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            VStack(alignment: .leading, spacing: 10) {
                message
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    actions
                }
            }
            .padding(14)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var message: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("Changed elsewhere")
                .fontWeight(.medium)
                .lineLimit(1)
        }
        .fixedSize()
    }

    @ViewBuilder
    private var actions: some View {
        Button("Use theirs") { editor.useTheirs() }
            .buttonStyle(.glass)
            .fixedSize()
        Button("Keep mine") { editor.keepMine() }
            .buttonStyle(.glassProminent)
            .fixedSize()
    }
}

struct ArtifactChatPanel: View {
    let artifactID: String
    @Environment(AppStore.self) private var store

    var body: some View {
        let artifact = store.artifacts.artifact(artifactID)
        if let threadID = artifact?.chatThreadId {
            ChatView(threadID: threadID, embedded: true)
                .id(threadID)
        } else {
            let bot = artifact?.bot ?? PinguDefaults.chiefOfStaff
            VStack(spacing: 8) {
                BotAvatar(botID: bot, size: 44)
                Text(store.botName(bot))
                    .font(.headline)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ComposerView(mode: .artifact(artifactID))
            }
        }
    }
}
