import SwiftUI

// What every page shows around its own rows, so none is ever blank: the first-load states before there is a summary,
// why it may be out of date, the page's empty line, and when it was last updated. In a List or a plain stack.

extension View {
    /// The check that a page's last row clears the page dots when scrolled to its end (it does, on 42 mm too):
    /// `-PinguWatchPagesAtEnd YES` opens every page scrolled there, for the screenshot script. Nothing in a release build.
    func pageEndCheck() -> some View { modifier(PageEndCheck()) }
}

private struct PageEndCheck: ViewModifier {
    #if DEBUG
    private let atEnd = UserDefaults.standard.bool(forKey: "PinguWatchPagesAtEnd")
    #endif

    @ViewBuilder func body(content: Content) -> some View {
        #if DEBUG
        if atEnd {
            // A List on the watch ignores `defaultScrollAnchor` and `scrollPosition`, so it scrolls to its footer.
            ScrollViewReader { proxy in
                content
                    .defaultScrollAnchor(.bottom)
                    .task { proxy.scrollTo(UpdatedFooter.id, anchor: .bottom) }
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// A page's title beside the clock: one short word or two, in the brand colour.
struct PageTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).foregroundStyle(Color.brand)
    }
}

/// Before the first summary, why there is nothing yet; after it, a line when the iPhone is away or the last fetch failed.
struct PageStatus: View {
    @Environment(WatchStore.self) private var store

    var body: some View {
        if let state = store.emptyState {
            InboxEmptyRow(state: state)
        } else if !store.phoneReachable {
            Label("iPhone not reachable", systemImage: "iphone.slash")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .listRowBackground(Color.clear)
        } else if let error = store.summaryError {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .listRowBackground(Color.clear)
        }
    }
}

/// A page with a summary and nothing on it.
struct PageEmptyLine: View {
    let text: String
    var systemImage: String?

    var body: some View {
        Group {
            if let systemImage {
                Label(text, systemImage: systemImage)
            } else {
                Text(text)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .listRowBackground(Color.clear)
    }
}

struct UpdatedFooter: View {
    @Environment(WatchStore.self) private var store
    static let id = "page-end"

    var body: some View {
        if let updatedAt = store.updatedAt {
            Text("Updated \(updatedAt, format: .relative(presentation: .named))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .id(Self.id)
        }
    }
}

/// What a page shows before its first summary.
struct InboxEmptyRow: View {
    let state: InboxEmptyState

    var body: some View {
        VStack(spacing: 6) {
            switch state {
            case .connecting:
                ProgressView()
                Text("Connecting to your iPhone…").font(.footnote)
            case .loading:
                ProgressView()
            case .waitingForPhone:
                Label("Waiting for your iPhone", systemImage: "iphone.slash").font(.footnote)
                Text("Keep it nearby with Bluetooth on. Pingu loads when it's back.").font(.caption2).foregroundStyle(.secondary)
            case .installIPhoneApp:
                Label("Open Pingu on your iPhone once to connect", systemImage: "iphone").font(.footnote)
            case .error(let message):
                Label(message, systemImage: "exclamationmark.triangle").font(.footnote)
                Text("Pull to try again").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
    }
}

/// A row's corner: its open questions, else a dot when it's unread.
struct RowMarker: View {
    let row: WatchThreadSummary

    var body: some View {
        if row.openCount > 0 {
            Label("\(row.openCount)", systemImage: "questionmark.bubble.fill")
                .labelStyle(.titleAndIcon)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.brand)
        } else if row.unread == true {
            Circle().fill(Color.brand).frame(width: 6, height: 6)
        }
    }
}
