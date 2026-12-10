import SwiftUI

/// Empty-state composer: the thread is created on first send.
struct NewThreadView: View {
    let botID: String
    @Environment(AppStore.self) private var store
    @State private var visibleHeight: CGFloat = 0
    #if os(macOS)
    private let avatarSize: CGFloat = 84
    #else
    private let avatarSize: CGFloat = 64
    #endif

    var body: some View {
        let bot = store.bot(botID)
        content(bot)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ComposerView(mode: .new(botID))
            }
            .modifier(AttachmentDropModifier(key: ComposerMode.new(botID).draftKey))
            .screenTitle(bot?.name ?? "New Thread")
            #if os(macOS)
            .navigationSubtitle("New thread")
            #endif
    }

    @ViewBuilder
    private func content(_ bot: Bot?) -> some View {
        #if os(iOS)
        // Scrolls, so a large Dynamic Type size never pushes the name off the screen.
        ScrollView {
            intro(bot)
                .padding(24)
                // At least the visible height, so it sits in the middle until it outgrows it.
                .frame(maxWidth: .infinity, minHeight: visibleHeight)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { visibleHeight = $0 }
        .scrollBounceBehavior(.basedOnSize)
        #else
        intro(bot)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
    }

    private func intro(_ bot: Bot?) -> some View {
        VStack(spacing: 14) {
            BotAvatar(botID: botID, size: avatarSize)
                .shadow(color: .black.opacity(0.15), radius: 18, y: 8)
            Text(bot?.name ?? botID)
                #if os(macOS)
                .font(.system(size: TypeScale.title, weight: .semibold))
                #else
                .font(.largeTitle.weight(.semibold))
                #endif
                .multilineTextAlignment(.center)
            if let description = bot?.description, !description.isEmpty {
                Text(LocalizedStringKey(description))
                    #if os(macOS)
                    .font(.system(size: TypeScale.body))
                    #else
                    .font(.title3)
                    #endif
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .frame(maxWidth: 460)
            }
            Text("New thread · \(store.modelLabel(bot?.model)) · \(Labels.effort(bot?.effort))")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
        }
    }
}
