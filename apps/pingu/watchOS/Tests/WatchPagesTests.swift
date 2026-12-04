import Foundation

/// Logic checks for the watch pages (WatchPages.swift on WatchAPI.swift's shapes): a plain program, no XCTest. Prints
/// PASS/FAIL per check and exits non-zero on a failure.
@main
struct WatchPagesTests {
    nonisolated(unsafe) static var failures = 0

    static func check(_ name: String, _ condition: Bool) {
        print(condition ? "PASS \(name)" : "FAIL \(name)")
        if !condition { failures += 1 }
    }

    static func decode(_ json: String) -> WatchSummary? {
        try? JSONDecoder().decode(WatchSummary.self, from: Data(json.utf8))
    }

    static func main() {
        let card = { (id: String, state: String) in
            #"{"id":"\#(id)","title":"\#(id)?","business":"northwind-bakery","options":[{"index":0,"text":"Yes"},{"index":1,"text":"No"}],"state":"\#(state)"}"#
        }
        let inbox = #"""
        "threads":[
          {"id":"thr_c1","bot":"chief-of-staff","short":"Older","updatedAt":"2026-11-05T08:00:00.000Z","questions":[\#(card("Q1", "open")),\#(card("Q2", "answered"))]},
          {"id":"thr_w","bot":"northwind-lead","short":"Northwind","updatedAt":"2026-11-05T09:00:00.000Z","questions":[\#(card("Q3", "open"))]},
          {"id":"thr_c2","bot":"chief-of-staff","short":"Newer","updatedAt":"2026-11-05T10:00:00.000Z"}]
        """#

        // (a) Server 1.21.0: the pages read `cos` and `questions` (the `GET /api/questions` item keys).
        do {
            let summary = decode(#"""
            {"openQuestions":2,\#(inbox),
             "cos":[{"id":"thr_c3","bot":"chief-of-staff","short":"A","updatedAt":"2026-11-05T07:00:00.000Z"},
                    {"id":"thr_c4","bot":"chief-of-staff","short":"B","updatedAt":"2026-11-05T11:00:00.000Z"}],
             "questions":[{"threadId":"thr_w","threadTitle":"SEO","bot":"northwind-lead","botName":"Northwind Lead","emoji":"📣",
                           "messageId":"m1","askedAt":"2026-11-05T09:00:00.000Z","question":\#(card("Q3", "open"))},
                          {"threadId":"thr_c1","bot":"chief-of-staff","question":\#(card("Q1", "open"))}]}
            """#)
            check("a: decodes", summary != nil)
            check("a: cos newest first", summary?.cosRows.map(\.id) == ["thr_c4", "thr_c3"])
            check("a: questions in the server's order", summary?.questionItems.map(\.id) == ["thr_w|Q3", "thr_c1|Q1"])
            check("a: item keys", summary?.questions?.first?.threadID == "thr_w" && summary?.questions?.first?.messageID == "m1")
            check("a: row finds a thread only in cos", summary?.row("thr_c3")?.short == "A")
        }

        // (a2) A thread known only through `questions` still has its bot, name, emoji and title.
        do {
            let summary = decode(#"""
            {"threads":[],"cos":[],
             "questions":[{"threadId":"thr_only_q","threadTitle":"Watch build","bot":"pingu-lead","botName":"Pingu Lead","emoji":"🐧",
                           "question":\#(card("Q9", "open"))}]}
            """#)
            let row = summary?.row("thr_only_q")
            check("a2: row falls back to the thread's card", row?.bot == "pingu-lead" && row?.botName == "Pingu Lead" && row?.emoji == "🐧")
            check("a2: the fallback row has no questions of its own", row?.questions == nil && row?.openCount == 0)
            check("a2: title from the card", summary?.threadTitle("thr_only_q") == "Watch build")
            check("a2: an unknown thread has no row or title", summary?.row("thr_x") == nil && summary?.threadTitle("thr_x") == nil)
        }

        // (b) An older server: no `cos` or `questions`.
        do {
            let summary = decode("{\(inbox)}")
            check("b: decodes", summary != nil && summary?.cos == nil && summary?.questions == nil)
            check("b: cos falls back to the Chief of Staff's rows in threads, newest first", summary?.cosRows.map(\.id) == ["thr_c2", "thr_c1"])
            check("b: questions fall back to the open cards in threads", summary?.questionItems.map(\.id) == ["thr_c1|Q1", "thr_w|Q3"])
            check("b: a fallback card keeps its bot", summary?.questionItems.last?.bot == "northwind-lead")
        }

        do {
            check("c: three pages, Chief of Staff first, New chat last", WatchPage.allCases == [.cos, .questions, .newChat])
            check("c: a question opens Questions", WatchPage.forNotification(questionID: "Q3") == .questions)
            check("c: anything else opens Chief of Staff, where every thread that needs the owner is",
                  WatchPage.forNotification(questionID: nil) == .cos)
            check("c: no Inbox page to restore", WatchPage(rawValue: "inbox") == nil)
        }

        do {
            let summary = decode(#"""
            {"threads":[
               {"id":"thr_n1","bot":"chief-of-staff","short":"CoS needs you","needsYou":true,"updatedAt":"2026-11-21T08:00:00.000Z","questions":[\#(card("Q1", "open"))]},
               {"id":"thr_n2","bot":"pingu-lead","botName":"Pingu Lead","emoji":"🐧","short":"Lead needs you","needsYou":true,"updatedAt":"2026-11-21T09:00:00.000Z"},
               {"id":"thr_n3","bot":"acme-lead","short":"Older lead","needsYou":true,"updatedAt":"2026-11-21T05:00:00.000Z"},
               {"id":"thr_u1","bot":"northwind-lead","short":"Just unread","needsYou":false,"unread":true,"updatedAt":"2026-11-21T10:00:00.000Z"}],
             "cos":[
               {"id":"thr_c1","bot":"chief-of-staff","short":"Newest CoS","needsYou":false,"updatedAt":"2026-11-21T11:00:00.000Z"},
               {"id":"thr_n1","bot":"chief-of-staff","short":"CoS needs you","needsYou":true,"updatedAt":"2026-11-21T08:00:00.000Z"},
               {"id":"thr_n4","bot":"chief-of-staff","short":"Cut from threads","needsYou":true,"updatedAt":"2026-11-21T07:00:00.000Z"},
               {"id":"thr_c2","bot":"chief-of-staff","short":"Older CoS","updatedAt":"2026-11-21T04:00:00.000Z"}]}
            """#)
            let top = summary?.needsYouRows ?? []
            check("d: decodes", summary != nil)
            check("d: Needs you holds every bot's, newest first, deduped", top.map(\.id) == ["thr_n2", "thr_n1", "thr_n4", "thr_n3"])
            check("d: a lead's row keeps its bot name and emoji", top.first?.botName == "Pingu Lead" && top.first?.emoji == "🐧")
            check("d: the threads copy wins (it carries the cards)", top.first { $0.id == "thr_n1" }?.openCount == 1)
            check("d: plain unread from another bot stays off the page", !top.contains { $0.id == "thr_u1" }
                  && !(summary?.cosRestRows.contains { $0.id == "thr_u1" } ?? true))
            check("d: then the Chief of Staff's others, newest first", summary?.cosRestRows.map(\.id) == ["thr_c1", "thr_c2"])
        }

        do {
            let quiet = decode(#"{"threads":[],"cos":[{"id":"thr_c1","bot":"chief-of-staff","updatedAt":"2026-11-21T11:00:00.000Z"}]}"#)
            check("e: nothing needs the owner: empty top group", quiet?.needsYouRows.isEmpty == true && quiet?.cosRestRows.map(\.id) == ["thr_c1"])
            let older = decode(#"""
            {"threads":[
               {"id":"thr_n2","bot":"pingu-lead","needsYou":true,"updatedAt":"2026-11-21T09:00:00.000Z"},
               {"id":"thr_n1","bot":"chief-of-staff","needsYou":true,"updatedAt":"2026-11-21T08:00:00.000Z"},
               {"id":"thr_c1","bot":"chief-of-staff","unread":true,"updatedAt":"2026-11-21T10:00:00.000Z"}]}
            """#)
            check("e: older server: Needs you from threads", older?.needsYouRows.map(\.id) == ["thr_n2", "thr_n1"])
            check("e: older server: the rest from the Chief of Staff's rows in threads", older?.cosRestRows.map(\.id) == ["thr_c1"])
        }

        do {
            let summary = decode(#"""
            {"threads":[
               {"id":"thr_q","bot":"chief-of-staff","updatedAt":"2026-11-22T09:00:00.000Z",
                "questions":[\#(card("Q1", "closed")),\#(card("Q2", "open"))]}]}
            """#)
            let closed = summary?.row("thr_q")?.questions?.first
            check("f: a closed card decodes as closed and not open", closed?.isClosed == true && closed?.isOpen == false)
            check("f: a closed card leaves the Questions page", summary?.questionItems.map(\.id) == ["thr_q|Q2"])
            check("f: a closed card is not counted", summary?.row("thr_q")?.openCount == 1)
        }

        print(failures == 0 ? "All checks passed" : "\(failures) check(s) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
