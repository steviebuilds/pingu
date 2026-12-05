#if DEBUG
import SwiftUI
import WidgetKit

struct WidgetPreviewHost: View {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "PinguWatchWidgetPreview") }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let rectangular = CGSize(width: min(width - 8, 191), height: min(width - 8, 191) * 0.42)
            VStack(spacing: 6) {
                HStack(alignment: .bottom, spacing: 18) {
                    sample("Circular") {
                        NewChatWidgetView(family: .accessoryCircular).frame(width: width * 0.25, height: width * 0.25)
                    }
                    sample("Corner") {
                        NewChatWidgetView(family: .accessoryCorner).frame(width: width * 0.17, height: width * 0.17)
                    }
                }
                sample("Inline") {
                    NewChatWidgetView(family: .accessoryInline).font(.footnote.weight(.medium))
                }
                sample("Rectangular") {
                    NewChatWidgetView(family: .accessoryRectangular)
                        .padding(6)
                        .frame(width: rectangular.width, height: rectangular.height)
                }
            }
            .frame(width: width, height: proxy.size.height)
        }
        .background(Color.black)
    }

    private func sample(_ name: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 2) {
            content()
            Text(name).font(.system(size: 10)).foregroundStyle(.gray)
        }
    }
}
#endif
