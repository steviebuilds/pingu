import Foundation
import SwiftUI

enum PinguDefaults {
    static let serverURL = (Bundle.main.object(forInfoDictionaryKey: "PinguDefaultServerURL") as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    static var serverURLPrompt: String { serverURL.isEmpty ? "https://your-server:7470" : serverURL }
    static let chiefOfStaff = "chief-of-staff"
    static let bundleID = Bundle.main.bundleIdentifier ?? "pingu"
}

enum RelativeTime {
    /// "now", "5m", "3h", "Yesterday", "Mon", "12 Oct".
    static func short(_ date: Date, now: Date = .now) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "\(Int(seconds / 3600))h" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if seconds < 6 * 86_400 { return date.formatted(.dateTime.weekday(.abbreviated)) }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.day().month(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year(.twoDigits))
    }
}

enum RoutineTime {
    /// Local time, past or future: "in 25m", "3h ago", "Today 15:30", "Tomorrow 07:30", "Yesterday 07:30", "Mon 07:30", "12 Nov 07:30".
    static func short(_ date: Date, now: Date = .now) -> String {
        let delta = date.timeIntervalSince(now)
        if abs(delta) < 60 { return "now" }
        if abs(delta) < 3600 {
            let minutes = Int(abs(delta) / 60)
            return delta > 0 ? "in \(minutes)m" : "\(minutes)m ago"
        }
        let calendar = Calendar.current
        let time = date.formatted(.dateTime.hour().minute())
        if calendar.isDateInToday(date) { return "Today \(time)" }
        if calendar.isDateInTomorrow(date) { return "Tomorrow \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday \(time)" }
        if abs(delta) < 6 * 86_400 { return "\(date.formatted(.dateTime.weekday(.abbreviated))) \(time)" }
        let day = calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? date.formatted(.dateTime.day().month(.abbreviated))
            : date.formatted(.dateTime.day().month(.abbreviated).year())
        return "\(day) \(time)"
    }

    /// "Wed 28 Oct 2026, 07:30" in the device's time zone.
    static func full(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year().hour().minute())
    }
}

enum Labels {
    static func model(_ id: String?, options: [ModelOption]) -> String {
        guard let id, !id.isEmpty else { return "Default" }
        if let match = options.first(where: { $0.id == id }) { return match.label }
        // claude-opus-5-5 -> Opus 5.5
        var parts = id.split(separator: "-").map(String.init)
        if parts.first == "claude" { parts.removeFirst() }
        guard let family = parts.first else { return id }
        let version = parts.dropFirst().filter { $0.allSatisfy(\.isNumber) }.joined(separator: ".")
        return family.capitalized + (version.isEmpty ? "" : " \(version)")
    }

    static func effort(_ effort: String?) -> String {
        switch effort ?? "" {
        case "low": "Low"
        case "medium": "Medium"
        case "high": "High"
        case "xhigh": "Extra high"
        case "max": "Max"
        case "": "Default"
        default: (effort ?? "").capitalized
        }
    }

    /// Why fast mode didn't run, in plain English; a reason this app doesn't know is shown as the server sent it.
    static func fastReason(_ reason: String) -> String {
        switch reason {
        case "extra_usage_disabled": "extra usage is off for this account"
        default: reason
        }
    }

    static func duration(ms: Double) -> String {
        let seconds = ms / 1000
        if seconds < 60 { return String(format: "%.0fs", seconds) }
        let minutes = Int(seconds) / 60
        return "\(minutes)m \(Int(seconds) % 60)s"
    }

    static func cost(_ usd: Double) -> String {
        usd < 0.01 ? "<$0.01" : String(format: "$%.2f", usd)
    }

    /// One readable line from Markdown: drops table rules and pipes, headings and emphasis.
    static func previewLine(_ text: String?) -> String {
        // Servers before 1.7.0 made the hourly drain prompt the thread's preview; show it as its pill does.
        if let text, text.hasPrefix("Drain: "), text.contains(" arrived since the last run") {
            let count = text.dropFirst(7).prefix { $0.isNumber }
            return count.isEmpty ? "Reports batch" : "Reports batch (\(count))"
        }
        let lines = (text ?? "").split(separator: "\n", omittingEmptySubsequences: true).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !(trimmed.hasPrefix("|") && trimmed.allSatisfy { "|-: ".contains($0) }) && trimmed != "```"
        }
        var joined = lines.joined(separator: " ")
            .replacingOccurrences(of: #":?-{3,}:?"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "|", with: " ")
            .replacingOccurrences(of: #"\*{0,2}\bNEEDS_(?:STEVE|OWNER)\b\*{0,2}"#, with: " ", options: .regularExpression)
        while joined.contains("  ") { joined = joined.replacingOccurrences(of: "  ", with: " ") }
        return Notifier.clean(joined)
    }
}

/// Fonts sized for reading on each platform.
enum ChatMetrics {
    #if os(macOS)
    static let bodySize: CGFloat = 15
    #else
    static let bodySize: CGFloat = 17
    #endif
    #if os(macOS)
    static let bodyLineSpacing: CGFloat = 5
    static let lineSpacingEm: CGFloat = 0.33
    #else
    static let bodyLineSpacing: CGFloat = 3
    static let lineSpacingEm: CGFloat = 0.22
    #endif
    static let maxColumnWidth: CGFloat = 760
    /// The tallest an image in a reply is drawn; a taller one is narrowed to keep its shape.
    #if os(macOS)
    static let maxImageHeight: CGFloat = 600
    #else
    static let maxImageHeight: CGFloat = 480
    #endif

    /// Message text: a fixed size on the Mac, the system body style (Dynamic Type) on iPhone.
    static var bodyFont: Font {
        #if os(macOS)
        .system(size: bodySize)
        #else
        .body
        #endif
    }
}
