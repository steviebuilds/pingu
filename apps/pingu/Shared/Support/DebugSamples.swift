#if DEBUG
import Foundation

extension ChatThread {
    /// Unread and running lead threads, merged in after each refresh when launched with `-PinguDebugRoutines YES`.
    static var samples: [ChatThread] {
        let now = Date().formatted(.iso8601)
        func ago(_ minutes: Double) -> String { Date().addingTimeInterval(-minutes * 60).formatted(.iso8601) }
        // `-PinguDebugLongTitle YES` gives the sample chat a 120-character title, for truncation checks.
        let chatTitle = UserDefaults.standard.bool(forKey: "PinguDebugLongTitle")
            ? "On the small window the scrollbar overflows the menu and the thread title runs under the buttons instead of ending in an ellipsis"
            : "Light mode check"
        let longTitleThread = UserDefaults.standard.bool(forKey: "PinguDebugLongTitle")
            ? #"{"id": "thr_dbg4", "bot": "chief-of-staff", "title": "On the small window the scrollbar overflows the menu and the thread title runs under the buttons instead of ending in an ellipsis", "status": "idle", "unread": false, "preview": "Fixed in the shared menu, so the fix also covers the Mac.", "createdAt": "\#(now)", "updatedAt": "\#(now)"},"#
            : ""
        let json = """
        [
          {"id": "thr_dbg1", "bot": "northwind-lead", "title": "Release notes draft", "parentThreadId": "\(ChatMessage.sampleThreadID)", "status": "idle", "unread": true, "preview": "Draft ready.", "createdAt": "\(now)", "updatedAt": "\(now)"},
          {"id": "thr_dbg2", "bot": "acme-lead", "title": "Stock check", "status": "idle", "unread": true, "preview": "Two items low.", "createdAt": "\(now)", "updatedAt": "\(now)"},
          \(longTitleThread)
          {"id": "thr_dbg3", "bot": "pingu-lead", "title": "Sidebar work", "status": "running", "unread": false, "preview": "Working...", "createdAt": "\(now)", "updatedAt": "\(now)"},
          {"id": "\(ChatMessage.sampleThreadID)", "bot": "chief-of-staff", "title": "\(chatTitle)", "status": "idle", "effort": "xhigh", "fast": true, "unread": false, "preview": "Here is the summary.", "createdAt": "\(now)", "updatedAt": "\(now)"},
          {"id": "thr_dbg_run1", "bot": "chief-of-staff", "routine": "heartbeat", "promoted": false, "title": "Heartbeat 16:03", "status": "idle", "unread": true, "preview": "Two sign-up journeys failed overnight; both retried fine.", "createdAt": "\(ago(57))", "updatedAt": "\(ago(55))"},
          {"id": "thr_dbg_run2", "bot": "pingu-lead", "routine": "heartbeat", "promoted": false, "title": "Host memory check", "status": "idle", "unread": false, "preview": "The search index restarted at 1.9 GB; back to 300 MB.", "createdAt": "\(ago(117))", "updatedAt": "\(ago(115))"},
          {"id": "thr_dbg_run3", "bot": "chief-of-staff", "routine": "heartbeat", "promoted": true, "promotedAt": "\(ago(170))", "title": "Sam: wedding cake quote", "status": "idle", "unread": false, "preview": "Sam asked for the wedding cake quote by Friday. Draft below.", "createdAt": "\(ago(177))", "updatedAt": "\(ago(170))"},
          {"id": "thr_dbg_run4", "bot": "chief-of-staff", "routine": "heartbeat", "promoted": false, "title": "Heartbeat 13:03", "status": "idle", "unread": false, "preview": "Nothing that needs you.", "createdAt": "\(ago(237))", "updatedAt": "\(ago(235))"}
        ]
        """
        let items = (try? JSONDecoder.pingu.decode([Lossy<ChatThread>].self, from: Data(json.utf8))) ?? []
        return items.compactMap(\.value)
    }
}

extension ChatMessage {
    static let sampleThreadID = "thr_dbgchat"

    static var voiceSamples: [ChatMessage] {
        let id = sampleThreadID
        let now = Date()
        func levels(_ seed: Double, count: Int = 120) -> [Double] {
            (0..<count).map { index in
                let t = Double(index) + seed
                return max(0.05, min(1, 0.42 + 0.3 * sin(t * 0.37) * sin(t * 0.11) + 0.2 * sin(t * 1.3)))
            }
        }
        func note(_ messageID: String, _ minutes: Double, text: String = "", duration: Double, seed: Double, status: String?, transcript: String? = nil, error: String? = nil) -> ChatMessage {
            let voice = VoiceMeta(durationSec: duration, levels: levels(seed), status: status, transcript: transcript, error: error)
            let ref = MessageAttachmentRef(name: "voice-note.m4a", mime: "audio/mp4", path: "/state/attachments/\(id)/\(messageID).m4a",
                                           url: "/api/attachments/\(id)/\(messageID).m4a", voice: voice)
            return ChatMessage(id: messageID, threadId: id, role: .user, text: text, createdAt: now.addingTimeInterval(minutes * 60),
                               meta: MessageMeta(source: "steve", attachments: [ref]))
        }
        let long = "So the thing I want you to look at is the sidebar. When I collapse it on the laptop the chevron jumps a little, and then when I expand it again the thread titles flash before they settle. I think it's the animation running twice. Can you also check the narrow state on the small window, because last time the avatars were cut off at the edge? And one more thing: when you've done that, please write up what you found in the lead's thread so I can read it on my phone later this evening."
        // `-PinguDebugVoiceChat long` shows just the long transcript, for the Show more / Show less states.
        if UserDefaults.standard.string(forKey: "PinguDebugVoiceChat") == "long" {
            return [note("dbg_v2", -6, duration: 71, seed: 40, status: "done", transcript: long)]
        }
        return [
            note("dbg_v1", -9, duration: 42, seed: 3, status: "done", transcript: "Can you check the build on the Mac mini and tell me when it's ready?"),
            ChatMessage(id: "dbg_va1", threadId: id, role: .assistant, text: "On it. I will check the build on the Mac mini and report back.", createdAt: now.addingTimeInterval(-8.5 * 60),
                        meta: MessageMeta(model: "claude-sonnet-5-5", durationMs: 3100, account: "main")),
            note("dbg_v2", -6, duration: 71, seed: 40, status: "done", transcript: long),
            note("dbg_v3", -4, text: "Typed note with it: the long one above is the brief.", duration: 9, seed: 90, status: "done", transcript: "Quick one, ignore the second point."),
            note("dbg_v4", -2, duration: 18, seed: 120, status: "failed", error: "timed out after 120s"),
            note("dbg_v5", -0.5, duration: 27, seed: 7, status: "transcribing"),
        ]
    }

    /// A chat with every kind of item, for theme screenshots. Launch with `-PinguDebugChat YES`.
    static var samples: [ChatMessage] {
        let id = sampleThreadID
        let now = Date()
        func at(_ minutes: Double) -> Date { now.addingTimeInterval(minutes * 60) }
        let wideTable = ChatMessage(id: "dbg_w1", threadId: id, role: .assistant, text: """
            A wide table, to check wrapping:

            | Screen | Title style | Row style | Dynamic Type |
            | --- | --- | --- | --- |
            | Home | Large | Inset grouped | Wraps, icons capped |
            | Thread list | Large | Inset grouped | Avatar hides |
            | Thread | Inline | Chat | Body text scales |

            That is the lot.
            """, createdAt: at(-2), meta: MessageMeta(model: "claude-sonnet-5-5", durationMs: 2100, account: "main"))
        let report = ChatMessage(
            id: "dbg_report", threadId: id, role: .user,
            text: "Report from Northwind Lead (Release notes draft):\n\nThe draft is ready and covers **three** changes.\n\n- Scheduling fix for queued posts\n- Faster media uploads\n- A new `--dry-run` flag\n\nNothing else needs you.",
            createdAt: at(-6),
            meta: MessageMeta(source: "bot:northwind-lead", from: "northwind-lead", childThreadId: "thr_dbg1"))
        let failedReport = ChatMessage(
            id: "dbg_report_failed", threadId: id, role: .user,
            text: "Report from Acme Lead (Stock check):\n\nFAILED: the supplier sheet could not be read.",
            createdAt: at(-5),
            meta: MessageMeta(source: "bot:acme-lead", from: "acme-lead", childThreadId: "thr_dbg2"))
        // `-PinguDebugVoiceChat YES` (with `-PinguDebugChat YES`) replaces the chat with voice notes in every state.
        if ["YES", "long"].contains(UserDefaults.standard.string(forKey: "PinguDebugVoiceChat") ?? "") { return voiceSamples }
        // `-PinguDebugWideTable YES` replaces the chat with a short one around a wide table, for wrapping and Dynamic Type checks.
        if UserDefaults.standard.string(forKey: "PinguDebugWideTable") == "text" {
            // A bubble above a reply, to compare their sizes.
            return [
                ChatMessage(id: "dbg_tu", threadId: id, role: .user, text: "Thanks. Anything from the leads?", createdAt: at(-3)),
                ChatMessage(id: "dbg_ta", threadId: id, role: .assistant, text: "Nothing else needs you today, and the draft is ready.", createdAt: at(-2)),
            ]
        }
        // `-PinguDebugWideTable tables` shows a 3-column table that fits an iPhone once its words are measured,
        // and a 6-column one that can't fit and scrolls sideways.
        if UserDefaults.standard.string(forKey: "PinguDebugWideTable") == "tables" {
            return [
                ChatMessage(id: "dbg_t3", threadId: id, role: .assistant, text: """
                    Three columns:

                    | Item | Owner | Result |
                    | --- | --- | --- |
                    | Notification taps | gaps-iphone | Already done |
                    | Settings button | gaps-iphone | One tap from the list |
                    | Table widths | gaps-iphone | Measured, not estimated |
                    """, createdAt: at(-3)),
                ChatMessage(id: "dbg_t6", threadId: id, role: .assistant, text: """
                    Six columns:

                    | Builder | Item | Platform | Status | Evidence | Reviewer notes |
                    | --- | --- | --- | --- | --- | --- |
                    | gaps-iphone | Notification taps | iPhone | Already done | before-notification.png | Check the cold launch |
                    | gaps-iphone | Settings button | iPhone | **Fixed** | `after-settings.png` | Toolbar spacing |
                    | gaps-keys | Keyboard navigation | Mac | In progress | none yet | Arrow keys in the list |
                    """, createdAt: at(-2)),
            ]
        }
        if UserDefaults.standard.bool(forKey: "PinguDebugWideTable") {
            return [
                ChatMessage(id: "dbg_wu", threadId: id, role: .user, text: "Show me a wide table.", createdAt: at(-3)),
                wideTable,
            ]
        }
        // `-PinguDebugLongChat N` puts N older exchanges, of varied heights, before the sample chat,
        // to check that a long thread opens at the latest message.
        let longFiller: [ChatMessage] = (0..<UserDefaults.standard.integer(forKey: "PinguDebugLongChat")).flatMap { index -> [ChatMessage] in
            let paragraph = "Checking the **\(index + 1)** item on the list: the layout holds, the spacing is even and nothing clips."
            let reply = (0...(index % 5)).map { _ in paragraph }.joined(separator: "\n\n")
            let when = -Double(400 - 2 * index)
            return [
                ChatMessage(id: "dbg_old_u\(index)", threadId: id, role: .user,
                            text: index % 3 == 0 ? "Earlier question \(index + 1), which runs long enough to wrap onto a second line on an iPhone." : "Earlier question \(index + 1)?",
                            createdAt: at(when)),
                ChatMessage(id: "dbg_old_a\(index)", threadId: id, role: .assistant, text: reply, createdAt: at(when + 1)),
            ]
        }
        return longFiller + [
            ChatMessage(id: "dbg_u1", threadId: id, role: .user, text: "Can you check the theme tokens and show me how a table and a code block look?", createdAt: at(-12)),
            ChatMessage(id: "dbg_a0", threadId: id, role: .activity, text: "Read: Shared/Views/MarkdownTheme.swift", createdAt: at(-11.5), meta: MessageMeta(tool: "Read")),
            ChatMessage(id: "dbg_a1", threadId: id, role: .activity, text: "Grep: Color.secondary", createdAt: at(-11.4), meta: MessageMeta(tool: "Grep")),
            ChatMessage(id: "dbg_a2", threadId: id, role: .activity, text: "Bash: xcodebuild -scheme Pingu build", createdAt: at(-11.3), meta: MessageMeta(tool: "Bash")),
            ChatMessage(id: "dbg_m1", threadId: id, role: .assistant, text: """
            ## Theme summary

            The **quiet fills** use `Color.secondary` at low opacity, and links use the [accent colour](https://example.com).

            > Tip: a fill that is invisible in light mode usually means it was tuned on a dark background.

            ```swift
            struct Badge: View {
                var body: some View {
                    Text("3").padding(4).background(.quaternary, in: Capsule())
                }
            }
            ```

            | Token | Light | Dark |
            | --- | --- | --- |
            | Fill | 7% black | 10% white |
            | Border | 12% black | 14% white |
            | Accent | Indigo | Periwinkle |

            1. Check contrast
            2. Check separators
            """, createdAt: at(-11), meta: MessageMeta(model: "claude-sonnet-5-5", durationMs: 9400, account: "main")),
            ChatMessage(id: "dbg_u2", threadId: id, role: .user, text: "Thanks. Anything from the leads?", createdAt: at(-8)),
            report,
            failedReport,
            ChatMessage(id: "dbg_drain", threadId: id, role: .user,
                        text: "Drain: 2 report(s) arrived since the last run. Handle them together (roles/chief-of-staff.md step 5).",
                        createdAt: at(-4.8), meta: MessageMeta(source: "drain", reports: 2)),
            ChatMessage(id: "dbg_schedule", threadId: id, role: .user,
                        text: "Scheduled run: check the inbox, the open gates and anything waiting on you.",
                        createdAt: at(-4.7), meta: MessageMeta(source: "schedule")),
            ChatMessage(id: "dbg_a3", threadId: id, role: .activity, text: "Read: apps/pingu/Shared/Views/ChatView.swift", createdAt: at(-4.5), meta: MessageMeta(tool: "Read")),
            ChatMessage(id: "dbg_a4", threadId: id, role: .activity, text: "Edit: apps/pingu/Shared/Views/MessageViews.swift", createdAt: at(-4.4), meta: MessageMeta(tool: "Edit")),
            ChatMessage(id: "dbg_f1", threadId: id, role: .assistant, text: "Done. That run went out at **fast** speed.", createdAt: at(-3.5),
                        meta: MessageMeta(model: "claude-opus-5-5", durationMs: 4100, account: "main", fast: FastOutcome(requested: true, speed: "fast", state: "on"))),
            ChatMessage(id: "dbg_f2", threadId: id, role: .assistant, text: "Done. Fast was asked for, but this account ran at standard speed.", createdAt: at(-3.2),
                        meta: MessageMeta(model: "claude-opus-5-5", durationMs: 9800, account: "main", fast: FastOutcome(requested: true, speed: "standard", state: "off", reason: "extra_usage_disabled"))),
            ChatMessage(id: "dbg_e1", threadId: id, role: .error, text: "The run stopped early: usage limit reached.", createdAt: at(-4)),
        ]
    }
}

#if os(iOS)
import UIKit

extension PendingAttachment {
    /// Gradient pictures for composer screenshots (`-PinguDebugComposerImages N`).
    static func debugImages(_ count: Int) -> [PendingAttachment] {
        let palettes: [(UIColor, UIColor)] = [(.systemTeal, .systemIndigo), (.systemOrange, .systemPink), (.systemGreen, .systemBlue)]
        return (0..<count).compactMap { index in
            let colours = palettes[index % palettes.count]
            let size = CGSize(width: 600, height: 600)
            let png = UIGraphicsImageRenderer(size: size).pngData { context in
                let space = CGColorSpaceCreateDeviceRGB()
                let gradient = CGGradient(colorsSpace: space, colors: [colours.0.cgColor, colours.1.cgColor] as CFArray, locations: [0, 1])!
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            return PendingAttachment(name: "Photo \(index + 1).png", mime: "image/png", data: png)
        }
    }
}
#endif

extension Routine {
    /// Sample routines for screenshots. Launch with `-PinguDebugRoutines YES` (Debug builds only).
    static var samples: [Routine] {
        func iso(_ hours: Double) -> String {
            Date().addingTimeInterval(hours * 3600).formatted(.iso8601)
        }
        let json = """
        [
          {"id": "brief", "name": "Morning brief", "bot": "chief-of-staff",
           "description": "Writes Alex's morning brief: overnight changes, what needs him, today's plan.",
           "kind": "prompt", "follows": "roles/brief.md",
           "prompt": "Write the morning brief for Alex, following roles/brief.md.",
           "schedule": "Mon\u{2013}Fri at 07:30", "onCalendar": "Mon..Fri 07:30", "timeZone": "Europe/London",
           "active": true, "nextRun": "\(iso(14))", "lastRun": "\(iso(-10))",
           "lastThreadId": "thr_sample", "lastThreadAt": "\(iso(-10))", "unread": 0},
          {"id": "fleet-audit", "name": "Fleet audit", "bot": "chief-of-staff",
           "description": "Checks every bot's memory, schedules and open threads for drift.",
           "kind": "prompt", "follows": "roles/fleet-auditor.md",
           "prompt": "Run the weekly fleet audit, following roles/fleet-auditor.md.",
           "schedule": "Sun at 18:00", "onCalendar": "Sun 18:00", "timeZone": "Europe/London",
           "active": true, "nextRun": "\(iso(70))", "lastRun": "\(iso(-98))", "lastThreadId": null, "lastThreadAt": null, "unread": 0},
          {"id": "heartbeat", "name": "Heartbeat", "bot": "chief-of-staff",
           "description": "Model-free check for changes; starts a thread only when it finds something.",
           "kind": "script", "follows": "scripts/heartbeat.sh", "prompt": null,
           "schedule": "Every hour", "onCalendar": "hourly", "timeZone": null,
           "active": true, "nextRun": "\(iso(0.4))", "lastRun": "\(iso(-0.6))", "lastThreadId": "thr_dbg_run1", "lastThreadAt": "\(iso(-0.95))", "unread": 1},
          {"id": "northwind-weekly", "name": "Northwind weekly review", "bot": "northwind-lead",
           "description": "Reviews the week's releases, errors and support load.",
           "kind": "prompt", "follows": "roles/northwind-lead.md", "prompt": "Do the weekly review.",
           "schedule": "Fri at 16:00", "onCalendar": "Fri 16:00", "timeZone": "Europe/London",
           "active": false, "nextRun": null, "lastRun": null, "lastThreadId": null, "lastThreadAt": null, "unread": 0}
        ]
        """
        let items = (try? JSONDecoder.pingu.decode([Lossy<Routine>].self, from: Data(json.utf8))) ?? []
        return items.compactMap(\.value)
    }
}
/// Thread-row layout checks. Launch with `-PinguDebugRows YES`: the thread list shows only these rows.
/// `DebugRows.flipped` is the "later" state (needs you, running, longer preview), applied while the rows are on screen.
enum DebugRows {
    static var flipped = false
}

extension ChatThread {
    static var rowSamples: [ChatThread] {
        let flipped = DebugRows.flipped
        let long = "The build Mac is busy with another build for a couple of minutes, so I queued the Pingu test run behind it and will start as soon as the lock frees up. After that the screenshots follow, and I will send both."
        let longer = "I looked at the three options for the deploy window. The first needs a restart of the server which drops every open stream, the second keeps them alive but takes longer, and the third waits until Alex is away. My recommendation is the second."
        func row(_ id: String, _ bot: String, _ title: String, minutesAgo: Double, unread: Bool = false, needsYou: Bool = false,
                 pinned: Bool = false, status: String = "idle", preview: String) -> ChatThread {
            let when = Date().addingTimeInterval(-minutesAgo * 60).formatted(.iso8601)
            let json = """
            {"id": "\(id)", "bot": "\(bot)", "title": \(String(reflecting: title)), "status": "\(status)", "unread": \(unread), "needsYou": \(needsYou), "pinned": \(pinned), "preview": \(String(reflecting: preview)), "createdAt": "\(when)", "updatedAt": "\(when)"}
            """
            return (try? JSONDecoder.pingu.decode(ChatThread.self, from: Data(json.utf8))) ?? (try! JSONDecoder.pingu.decode(ChatThread.self, from: Data("{\"id\": \"\(id)\"}".utf8)))
        }
        return [
            row("thr_row1", "chief-of-staff", "Pingu thread list rows", minutesAgo: flipped ? 12 : 1, unread: true, needsYou: flipped, preview: flipped ? longer : "Done."),
            row("thr_row2", "northwind-lead", "Release notes draft", minutesAgo: 3, unread: true, preview: long),
            row("thr_row3", "chief-of-staff", "Approve the deploy window", minutesAgo: flipped ? 0 : 5, needsYou: true, preview: longer),
            row("thr_row4", "acme-lead", "Stock check", minutesAgo: 9, unread: true, status: flipped ? "running" : "idle", preview: "Two items low."),
            row("thr_row5", "chief-of-staff", "Pinned plan", minutesAgo: 20, pinned: true, preview: long),
            row("thr_row6", "chief-of-staff", "Short one", minutesAgo: 30, preview: "OK."),
            row("thr_row7", "chief-of-staff", "Read thread that becomes urgent", minutesAgo: 40, needsYou: flipped, status: flipped ? "running" : "idle", preview: long),
            row("thr_row8", "pingu-lead", "Failed run", minutesAgo: 50, status: "failed", preview: long),
            row("thr_row9", "chief-of-staff", "Queued thread", minutesAgo: 60, unread: true, status: "queued", preview: longer),
            row("thr_row11", "chief-of-staff", "Empty preview that fills in", minutesAgo: 2, unread: true, needsYou: flipped, preview: flipped ? long : ""),
            row("thr_row12", "northwind-lead", "Emoji and dashes ✅ — “quoted” 🚀", minutesAgo: 4, unread: true, needsYou: true, preview: "✅ Shipped — the new build is live 🚀 and the 日本語 text wraps over lines with emoji 🎉 and “curly quotes” that use fallback fonts, so lines may be taller than usual."),
            row("thr_row13", "pingu-lead", "Capture sound check", minutesAgo: 80, unread: true, preview: long),
            row("thr_row14", "acme-lead", "Order export", minutesAgo: 90, unread: true, needsYou: flipped, preview: longer),
            row("thr_row15", "northwind-lead", "Calendar sync", minutesAgo: 100, unread: true, preview: "Synced."),
            row("thr_row16", "chief-of-staff", "Weekly review", minutesAgo: 110, unread: true, preview: long),
            row("thr_row10", "chief-of-staff", "A fairly long thread title that has to be cut off with an ellipsis at the end of the line", minutesAgo: 70, unread: true, needsYou: true, pinned: true, status: "running", preview: long),
        ]
    }
}
#endif
