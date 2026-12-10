import SwiftUI

extension Color {
    /// Pingu's indigo from the asset catalogue. On the Mac `Color.accentColor` is the *system* accent unless
    /// it is Multicolor, so with Yellow or Graphite chosen it turns pale and white text on it can't be read.
    /// Loading the asset by name always gives the indigo, so everything Pingu draws itself (bubbles, badges,
    /// links, its own buttons) uses this; system controls (selection, toggles, focus rings) keep the accent.
    static let brand = Color("AccentColor")

    /// A fill that carries white text (message bubble, count badges). The brand colour is tuned to read
    /// as text on the background, so on dark it is too light for white text; this pulls it down.
    /// White on it: about 10:1 in light mode and 5:1 in dark, whatever the system accent.
    static let accentFill = Color("AccentFill")

    /// Orange and green as *text*. The system ones are too pale on a light background; these are
    /// darker in light mode and the system tones in dark mode. Dots and icons can keep `.orange` / `.green`.
    static let cautionText = Color("CautionText")
    static let positiveText = Color("PositiveText")

    /// The open report card's surface (bot reports, batches, scheduled runs): a faint indigo tint with a
    /// visible edge on the white chat in light mode, a lifted grey in dark.
    static let cardSurface = Color("CardSurface")
    static let cardEdge = Color("CardEdge")
}

extension Color {
    static let sidebarSurface = Color("SidebarSurface")
    static let listSurface = Color("ListSurface")
    static let raisedSurface = Color("RaisedSurface")
    static let hairline = Color("Hairline")
    static let rowSelection = Color("RowSelection")
    static let rowHover = Color("RowHover")
    static let quietFill = Color("QuietFill")
    static let mutedText = Color.primary.opacity(0.75)
    static let dimText = Color.primary.opacity(0.45)

    #if os(macOS)
    static let chatSurface = Color("ChatSurface")
    static let userBubble = Color("UserBubble")
    #else
    static let chatSurface = Color(.systemBackground)
    static let userBubble = Color(.secondarySystemBackground)
    #endif
}

enum Radius {
    static let control: CGFloat = 8
    static let row: CGFloat = 10
    static let card: CGFloat = 14
    static let bubble: CGFloat = 20
    static let composer: CGFloat = 16
}

enum Space {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
}

enum TypeScale {
    static let caption: CGFloat = 11
    static let footnote: CGFloat = 12
    static let body: CGFloat = 13
    static let prose: CGFloat = 15
    static let title: CGFloat = 17
}

struct HoverFill<S: Shape>: ViewModifier {
    let shape: S
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(shape.fill(hovering ? Color.rowHover : Color.clear))
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

struct PlainIconButtonStyle: ButtonStyle {
    var size: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.iconOnly)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .modifier(HoverFill(shape: RoundedRectangle(cornerRadius: Radius.control, style: .continuous)))
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

extension View {
    func hoverFill<S: Shape>(_ shape: S) -> some View { modifier(HoverFill(shape: shape)) }
}

struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: TypeScale.body))
            .padding(.horizontal, 8)
            .frame(height: 28)
            .modifier(HoverFill(shape: RoundedRectangle(cornerRadius: Radius.control, style: .continuous)))
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

struct CircleButtonStyle: ButtonStyle {
    var fill: Color = .accentFill
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .background(Circle().fill(enabled ? fill : Color.secondary.opacity(0.35)))
            .contentShape(Circle())
            .brightness(configuration.isPressed ? -0.08 : 0)
    }
}

struct QuietControl: ViewModifier {
    var on = false
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .foregroundStyle(on ? AnyShapeStyle(Color.brand) : hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .background(Capsule().fill(hovering ? Color.rowHover : Color.clear))
            .contentShape(Capsule())
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

extension View {
    func quietControl(on: Bool = false) -> some View { modifier(QuietControl(on: on)) }
}

struct ChatColumnKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var chatColumnWidth: CGFloat? {
        get { self[ChatColumnKey.self] }
        set { self[ChatColumnKey.self] = newValue }
    }
}

struct QuietEmptyState<Actions: View>: View {
    let title: String
    let systemImage: String
    var message: String?
    let actions: Actions

    init(title: String, systemImage: String, message: String? = nil, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.systemImage = systemImage
        self.message = message
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 4)
            Text(title)
                .font(.system(size: TypeScale.prose, weight: .semibold))
                .foregroundStyle(Color.mutedText)
            if let message {
                Text(message)
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            if Actions.self != EmptyView.self {
                HStack(spacing: 6) { actions }
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension QuietEmptyState where Actions == EmptyView {
    init(title: String, systemImage: String, message: String? = nil) {
        self.init(title: title, systemImage: systemImage, message: message) { EmptyView() }
    }
}

struct SheetRow<Control: View>: View {
    let title: String
    var detail: String?
    let control: Control

    init(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: Space.l) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: TypeScale.body))
                if let detail {
                    Text(detail)
                        .font(.system(size: TypeScale.footnote))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Space.m)
            control
        }
        .padding(.vertical, Space.m)
    }
}
