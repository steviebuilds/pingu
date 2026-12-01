import SwiftUI

struct ChiefOfStaffView: View {
    @Environment(WatchStore.self) private var store

    var body: some View {
        let needsYou = store.needsYouRows
        let rest = store.cosRestRows
        List {
            PageStatus()
            Section {
                ForEach(needsYou) { row in
                    NavigationLink(value: row.id) { ChiefOfStaffRow(row: row) }
                }
            } header: {
                if !needsYou.isEmpty { Text("Needs you") }
            }
            Section {
                ForEach(rest) { row in
                    NavigationLink(value: row.id) { ChiefOfStaffRow(row: row) }
                }
            }
            if store.summary != nil && needsYou.isEmpty && rest.isEmpty {
                PageEmptyLine(text: "Nothing from the Chief of Staff yet")
            }
            UpdatedFooter()
        }
        .pageEndCheck()
        .navigationTitle { PageTitle("Chief of Staff") }
        .refreshable { await store.refresh() }
    }
}

/// When, its open questions or unread dot, then the server's short line. A lead's row (in "Needs you") starts with its
/// bot's emoji and name instead of when; on the Chief of Staff's own rows the name would only repeat the page's.
struct ChiefOfStaffRow: View {
    let row: WatchThreadSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                if row.bot != WatchPage.chiefOfStaff {
                    Text(row.emoji ?? "🐧").font(.caption2)
                    Text(row.botName ?? row.bot)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let date = ISO8601DateFormatter.pinguWatchDate(row.updatedAt) {
                    Text(date, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                RowMarker(row: row)
            }
            Text(row.short ?? "")
                .font(.footnote)
                .lineLimit(3)
        }
        .padding(.vertical, 2)
    }
}
