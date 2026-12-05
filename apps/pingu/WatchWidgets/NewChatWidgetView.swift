import SwiftUI
import WidgetKit

struct NewChatWidgetView: View {
    static let brand = Color(red: 0.380, green: 0.447, blue: 0.902)
    static let spoken = "New chat with Chief of Staff. Starts recording."

    let family: WidgetFamily
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        Group {
            switch family {
            case .accessoryCorner: corner
            case .accessoryInline: inline
            case .accessoryRectangular: rectangular
            default: circular
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken)
    }

    private var circular: some View {
        GeometryReader { proxy in
            disc(glyph: proxy.size.width * 0.42)
        }
        .widgetLabel { Text("New chat") }
    }

    private var corner: some View {
        ZStack {
            if renderingMode == .fullColor {
                Circle().fill(Self.brand)
            }
            Image(systemName: "mic.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .widgetAccentable()
        }
        .widgetLabel { Text("New chat") }
    }

    private var inline: some View {
        ViewThatFits {
            Label("New Pingu chat", systemImage: "mic.fill")
            Label("New chat", systemImage: "mic.fill")
        }
    }

    private var rectangular: some View {
        HStack(spacing: 8) {
            disc(glyph: 18)
                .frame(width: 42, height: 42)
            ViewThatFits(in: .vertical) {
                lines(3)
                lines(2)
                lines(1)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func lines(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("New chat")
                .font(.headline)
                .widgetAccentable()
            if count > 1 {
                Text("🐧 Chief of Staff")
                    .font(.footnote)
            }
            if count > 2 {
                Text("Tap to talk")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private func disc(glyph: CGFloat) -> some View {
        ZStack {
            if renderingMode == .fullColor {
                Circle().fill(Self.brand)
            } else {
                AccessoryWidgetBackground()
            }
            Image(systemName: "mic.fill")
                .font(.system(size: glyph, weight: .semibold))
                .foregroundStyle(.white)
                .widgetAccentable()
        }
    }
}
