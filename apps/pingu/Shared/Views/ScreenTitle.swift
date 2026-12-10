import SwiftUI

extension View {
    /// Screen title. On iPhone it is the system title: large and left-aligned on top-level screens
    /// (`large: true`, collapsing to inline on scroll), inline on pushed detail screens. The system
    /// keeps a long title on one line, tail-truncated, between the bar buttons. macOS keeps its own.
    func screenTitle(_ title: String, large: Bool = false) -> some View {
        #if os(iOS)
        navigationTitle(title)
            .navigationBarTitleDisplayMode(large ? .large : .inline)
        #else
        navigationTitle(title)
        #endif
    }

    /// Title of the thread list column: a large title on iPhone; on the Mac it is drawn by hand so it
    /// can slide right and make room for the sidebar's chevron when the sidebar is narrow.
    func columnTitle(_ title: String, surface: Color = .listSurface) -> some View {
        #if os(iOS)
        screenTitle(title, large: true)
        #else
        modifier(MacColumnTitle(title: title, surface: surface))
        #endif
    }

    /// A section header in one style: grey and bold, not upper-cased (the TestFlight look).
    /// Only on iPhone; the Mac keeps its own section headers.
    @ViewBuilder
    func groupHeader(prominent: Bool = false) -> some View {
        #if os(iOS)
        font(prominent ? .title3.bold() : .headline)
            .foregroundStyle(Color(uiColor: .secondaryLabel))
            .textCase(nil)
        #else
        self
        #endif
    }
}

#if os(iOS)
/// The one icon column every iPhone row shares: an SF Symbol or a bot avatar, same width, same
/// tint, scaling with Dynamic Type.
enum RowIconMetrics {
    static let base: CGFloat = 28
    /// The column grows with Dynamic Type, but never so far that it crowds the text.
    static let limit: CGFloat = 40
}

struct RowIcon: View {
    let systemName: String
    @ScaledMetric(relativeTo: .body) private var scaled = RowIconMetrics.base
    private var size: CGFloat { min(scaled, RowIconMetrics.limit) }

    var body: some View {
        Image(systemName: systemName)
            .font(.title3)
            .fontWeight(.regular)
            .foregroundStyle(Color.brand)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A bot avatar at the icon-column size.
struct RowAvatar: View {
    let botID: String
    /// Puts the running dot on the avatar (see `runningBadge`). Nil where a row never shows it (threads, routines),
    /// which then skip the badge's clip.
    var running: Bool?
    @ScaledMetric(relativeTo: .body) private var scaled = RowIconMetrics.base
    private var size: CGFloat { min(scaled, RowIconMetrics.limit) }

    var body: some View {
        let avatar = BotAvatar(botID: botID, size: size)
            .frame(width: size, height: size)
        // Each call site always passes a value or always nil, so the avatar keeps its identity.
        if let running {
            avatar.runningBadge(running, size: size)
        } else {
            avatar
        }
    }
}
#endif

/// One loading state for every iPhone screen: the system's empty-state layout with a spinner.
/// The Mac keeps its plain spinner, with the caption only where it had one (`title`).
struct LoadingStateView: View {
    var title: String?

    var body: some View {
        #if os(iOS)
        ContentUnavailableView {
            ProgressView()
                .controlSize(.large)
        } description: {
            Text(title ?? "Loading…")
        }
        #else
        VStack(spacing: 10) {
            ProgressView()
            if let title { Text(title).font(.callout).foregroundStyle(.secondary) }
        }
        #endif
    }
}

/// The glyph inside a round icon button (send, stop, jump to latest). The Mac keeps its fixed
/// sizes; on iPhone the glyph follows Dynamic Type and the button grows with it.
private struct RoundGlyph: ViewModifier {
    let macSize: CGFloat
    let weight: Font.Weight
    let textStyle: Font.TextStyle
    @ScaledMetric(relativeTo: .body) private var side = 32

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .font(.system(textStyle, weight: weight))
            .frame(width: side, height: side)
        #else
        content
            .font(.system(size: macSize, weight: weight))
            .frame(width: 30, height: 30)
        #endif
    }
}

extension View {
    func roundGlyph(macSize: CGFloat = 14, weight: Font.Weight = .semibold, textStyle: Font.TextStyle = .subheadline) -> some View {
        modifier(RoundGlyph(macSize: macSize, weight: weight, textStyle: textStyle))
    }
}
