import Foundation

extension VoiceDeliveryTests {
    static func newChatLink() {
        let record = NewChatLink.Request(record: true)
        check("link: the button's link asks to record", NewChatLink.parse(NewChatLink.url) == record)
        check("link: without record=1 it only opens the page", NewChatLink.parse(URL(string: "pingu://new-chat")!) == .init(record: false))
        check("link: record=0 doesn't record", NewChatLink.parse(URL(string: "pingu://new-chat?record=0")!) == .init(record: false))
        check("link: another pingu link is not this one", NewChatLink.parse(URL(string: "pingu://thread/thr_x")!) == nil)
        check("link: another scheme is not this one", NewChatLink.parse(URL(string: "https://example.com/new-chat?record=1")!) == nil)

        func plan(_ flow: NewChatFlow, take: Bool = false, thread: Bool = false, _ request: NewChatLink.Request = record) -> NewChatLink.Plan {
            NewChatLink.plan(request, newChatRecording: flow.stage == .recording, recorderHasTake: take, threadOpen: thread)
        }
        let fresh = NewChatLink.Plan.newChat(closeThread: false, start: .fresh)

        check("link from a cold launch, another page or New chat idle: a fresh take", plan(NewChatFlow()) == fresh)
        check("link without record: the page only", plan(NewChatFlow(), .init(record: false)) == .newChat(closeThread: false, start: .none))
        check("link inside a thread: closes it, then a fresh take", plan(NewChatFlow(), thread: true) == .newChat(closeThread: true, start: .fresh))
        check("link over a thread's take: the take stays in its thread", plan(NewChatFlow(), take: true, thread: true) == .keepOtherTake)
        check("link with a take no page owns: left alone, never adopted", plan(NewChatFlow(), take: true) == .keepOtherTake)

        var recording = NewChatFlow()
        _ = recording.record()
        check("link while New chat records: shown, not restarted", plan(recording, take: true) == .newChat(closeThread: false, start: .none))
        check("link while New chat waits for the mic: starts it", plan(recording) == .newChat(closeThread: false, start: .resume))

        check("link start held back until the app is in front: starts on return",
              NewChatLink.startsWhenInFront(recorderReady: true, micJustAllowed: false))
        check("link start right after Allow: waits for a tap, as a normal start does",
              !NewChatLink.startsWhenInFront(recorderReady: true, micJustAllowed: true))
        check("link start that recorded or failed: nothing to start on return",
              !NewChatLink.startsWhenInFront(recorderReady: false, micJustAllowed: false))

        let outcomes: [(String, VoiceDelivery.Status)] = [("sent", .sent(threadID: "thr_new")), ("queued", .waitingForPhone),
                                                          ("failed", .failed("iPhone didn't take it")), ("sending", .sending)]
        for (name, status) in outcomes {
            var outcome = recording
            outcome.send(requestID: "r1")
            outcome.update(status, requestID: "r1")
            let planned = plan(outcome)
            check("link on the \(name) screen: a fresh take the flow accepts",
                  planned == fresh && outcome.record() && outcome.stage == .recording && outcome.requestID == nil)
        }
    }
}
