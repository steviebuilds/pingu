import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@Observable
@MainActor
final class ShareSheetState {
    static let shared = ShareSheetState()
    var artifactID: String?
}

@Observable
@MainActor
final class ShareLinksModel {
    let artifactID: String
    private(set) var links: [ShareLink] = []
    private(set) var loaded = false
    private(set) var error: String?
    private(set) var working = false
    private(set) var lastCopied: String?
    var days = 7
    @ObservationIgnored var api: () -> APIClient = { AppStore.shared.api }

    static let choices = [1, 7, 30]

    init(artifactID: String) {
        self.artifactID = artifactID
    }

    func load() async {
        do {
            links = try await api().shareLinks(artifactID)
            error = nil
        } catch {
            self.error = AppStore.describe(error)
        }
        loaded = true
    }

    func create() async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            let made = try await api().createShareLink(artifactID, days: days, label: nil)
            Self.copy(made.url)
            lastCopied = made.share.id
            AppStore.shared.showToast("Link copied. Read-only, for \(Self.phrase(days)).")
            await load()
        } catch {
            AppStore.shared.showToast("Couldn't make a link: \(AppStore.describe(error))")
        }
    }

    func revoke(_ link: ShareLink) async {
        do {
            try await api().revokeShareLink(link.id)
            links.removeAll { $0.id == link.id }
            AppStore.shared.showToast("Link revoked")
        } catch {
            AppStore.shared.showToast("Couldn't revoke the link: \(AppStore.describe(error))")
        }
        await load()
    }

    func revokeAll() async {
        do {
            try await api().revokeShareLinks(artifactID)
            links = []
            AppStore.shared.showToast("All links revoked")
        } catch {
            AppStore.shared.showToast("Couldn't revoke the links: \(AppStore.describe(error))")
        }
        await load()
    }

    func debugState() -> [String: Any] {
        ["artifact": artifactID, "loaded": loaded, "days": days, "links": links.map { "\($0.id) \($0.label) expires=\($0.expiresAt) uses=\($0.useCount)" }, "error": error ?? ""]
    }

    static func phrase(_ days: Int) -> String { days == 1 ? "1 day" : "\(days) days" }

    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

struct ShareToolbarButton: View {
    let artifact: Artifact
    @Environment(AppStore.self) private var store

    var body: some View {
        Button {
            ShareSheetState.shared.artifactID = artifact.id
        } label: {
            Label("Share Link", systemImage: artifact.activeShares > 0 ? "link.circle.fill" : "link")
        }
        #if os(macOS)
        .buttonStyle(PlainIconButtonStyle())
        #endif
        .help(artifact.activeShares > 0 ? "Share link (\(artifact.activeShares) active)" : "Share a read-only link")
    }

    static func available(_ artifact: Artifact?, store: AppStore) -> Bool {
        guard let artifact else { return false }
        return store.health?.sharing == true && artifact.shareable
    }
}

struct ShareSheetHost: ViewModifier {
    let artifactID: String
    @Environment(AppStore.self) private var store

    func body(content: Content) -> some View {
        let _ = ShareSheetState.shared.artifactID
        return content.sheet(isPresented: Binding(
            get: { ShareSheetState.shared.artifactID == artifactID },
            set: { if !$0, ShareSheetState.shared.artifactID == artifactID { ShareSheetState.shared.artifactID = nil } }
        )) {
            ShareLinksSheet(artifactID: artifactID)
                .environment(store)
        }
    }
}

extension View {
    func shareSheet(for artifactID: String) -> some View { modifier(ShareSheetHost(artifactID: artifactID)) }
}

struct ShareLinksSheet: View {
    let artifactID: String
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var model: ShareLinksModel
    @State private var confirmRevokeAll = false

    init(artifactID: String) {
        self.artifactID = artifactID
        _model = State(initialValue: ShareLinksModel(artifactID: artifactID))
    }

    private var artifact: Artifact? { store.artifacts.artifact(artifactID) }

    var body: some View {
        #if os(macOS)
        macSheet
        #else
        phoneSheet
        #endif
    }

    #if os(macOS)
    private var macSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Share \(artifact?.displayTitle ?? "Artifact")")
                    .font(.system(size: TypeScale.prose, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Color.hairline.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    SheetRow("Expires after") {
                        Picker("Expires after", selection: $model.days) {
                            ForEach(ShareLinksModel.choices, id: \.self) { days in
                                Text(ShareLinksModel.phrase(days)).tag(days)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    Color.hairline.frame(height: 1)
                    SheetRow("New link", detail: "Anyone with the link can view \(artifact?.isBoard == true ? "this board" : "this document") in a browser, read-only, until it expires or you revoke it.") {
                        Button {
                            Task { await model.create() }
                        } label: {
                            Label(model.working ? "Making link…" : "Copy New Link", systemImage: "link.badge.plus")
                        }
                        .disabled(model.working)
                    }
                    Color.hairline.frame(height: 1)
                    HStack {
                        Text("Active links")
                            .font(.system(size: TypeScale.footnote, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if model.links.count > 1 {
                            Button("Revoke All", role: .destructive) { confirmRevokeAll = true }
                                .buttonStyle(QuietButtonStyle())
                                .foregroundStyle(.red)
                        }
                    }
                    .frame(minHeight: 28)
                    .padding(.top, 18)
                    .padding(.bottom, 8)
                    linksCard
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .background(Color.chatSurface)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 420, idealHeight: 480)
        .confirmationDialog("Revoke every link to \(artifact?.displayTitle ?? "this artifact")?", isPresented: $confirmRevokeAll, titleVisibility: .visible) {
            Button("Revoke All", role: .destructive) { Task { await model.revokeAll() } }
        } message: {
            Text("Anyone holding one of these links loses access at once.")
        }
        .task(id: artifact?.activeShares) { await model.load() }
        .onAppear { ShareLinksDebug.open = model }
    }

    private var linksCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.loaded {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            } else if let error = model.error, model.links.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(.secondary)
                    .padding(14)
            } else if model.links.isEmpty {
                Text("No active links")
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(.secondary)
                    .padding(14)
            } else {
                ForEach(Array(model.links.enumerated()), id: \.element.id) { index, link in
                    if index > 0 { Color.hairline.frame(height: 1) }
                    ShareLinkRow(link: link, fresh: link.id == model.lastCopied) {
                        Task { await model.revoke(link) }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
    }
    #endif

    private var phoneSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Expires after", selection: $model.days) {
                        ForEach(ShareLinksModel.choices, id: \.self) { days in
                            Text(ShareLinksModel.phrase(days)).tag(days)
                        }
                    }
                    .pickerStyle(.segmented)
                    Button {
                        Task { await model.create() }
                    } label: {
                        Label(model.working ? "Making link…" : "Copy New Link", systemImage: "link.badge.plus")
                    }
                    .disabled(model.working)
                } header: {
                    Text("New link")
                } footer: {
                    Text("Anyone with the link can view \(artifact?.isBoard == true ? "this board" : "this document") in a browser, read-only, until it expires or you revoke it.")
                }

                Section {
                    if !model.loaded {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                    } else if let error = model.error, model.links.isEmpty {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    } else if model.links.isEmpty {
                        Text("No active links")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.links) { link in
                            ShareLinkRow(link: link, fresh: link.id == model.lastCopied) {
                                Task { await model.revoke(link) }
                            }
                        }
                    }
                } header: {
                    Text("Active links")
                } footer: {
                    if model.links.count > 1 {
                        Button("Revoke All", role: .destructive) { confirmRevokeAll = true }
                            .buttonStyle(.borderless)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Share \(artifact?.displayTitle ?? "Artifact")")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Revoke every link to \(artifact?.displayTitle ?? "this artifact")?", isPresented: $confirmRevokeAll, titleVisibility: .visible) {
                Button("Revoke All", role: .destructive) { Task { await model.revokeAll() } }
            } message: {
                Text("Anyone holding one of these links loses access at once.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 420, idealHeight: 480)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .task(id: artifact?.activeShares) { await model.load() }
        .onAppear { ShareLinksDebug.open = model }
    }
}

@MainActor
enum ShareLinksDebug {
    static weak var open: ShareLinksModel?
}

struct ShareLinkRow: View {
    let link: ShareLink
    let fresh: Bool
    let revoke: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: fresh ? "checkmark.circle.fill" : "link")
                .foregroundStyle(fresh ? Color.green : Color.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(link.label.isEmpty ? "Link made \(Self.day(link.createdAt))" : link.label)
                    #if os(macOS)
                    .font(.system(size: TypeScale.body))
                    #endif
                    .lineLimit(1)
                Text(details)
                    #if os(macOS)
                    .font(.system(size: TypeScale.footnote))
                    #else
                    .font(.caption)
                    #endif
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button("Revoke", role: .destructive, action: revoke)
                #if os(macOS)
                .buttonStyle(QuietButtonStyle())
                .foregroundStyle(.red)
                #else
                .buttonStyle(.borderless)
                #endif
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Revoke", revoke)
    }

    private var details: String {
        let expires = "Expires \(Self.day(link.expiresAt))"
        guard let used = link.lastUsedAt else { return "\(expires) · Never opened" }
        return "\(expires) · Last opened \(RelativeTime.short(used)) · \(link.useCount == 1 ? "1 open" : "\(link.useCount) opens")"
    }

    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}
