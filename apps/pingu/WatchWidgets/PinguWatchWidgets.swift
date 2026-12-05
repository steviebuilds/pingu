import AppIntents
import SwiftUI
import WidgetKit

@main
struct PinguWatchWidgets: WidgetBundle {
    var body: some Widget {
        NewChatWidget()
        NewChatControl()
    }
}

struct NewChatWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "NewChat", provider: NewChatTimeline()) { _ in
            NewChatEntryView()
        }
        .configurationDisplayName(NewChatWidget.name)
        .description("Start a chat with your Chief of Staff by voice.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }

    #if DEBUG
    static let name = "New chat (Test)"
    #else
    static let name = "New chat"
    #endif
}

struct NewChatControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "NewChatControl") {
            ControlWidgetButton(action: OpenURLIntent(NewChatLink.url)) {
                Label("New chat", systemImage: "mic.fill")
            }
        }
        .displayName(LocalizedStringResource(stringLiteral: NewChatWidget.name))
        .description("Start a chat with your Chief of Staff by voice.")
    }
}

private struct NewChatEntryView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        NewChatWidgetView(family: family)
            .widgetURL(NewChatLink.url)
            .containerBackground(for: .widget) {
                LinearGradient(colors: [Color(red: 0.20, green: 0.24, blue: 0.52), Color(red: 0.11, green: 0.13, blue: 0.30)],
                               startPoint: .top, endPoint: .bottom)
            }
    }
}

private struct NewChatTimeline: TimelineProvider {
    struct Entry: TimelineEntry {
        let date: Date
    }

    func placeholder(in context: Context) -> Entry { Entry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(Entry(date: .now)) }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry(date: .now)], policy: .never))
    }
}
