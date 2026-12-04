import Foundation

extension VoiceDeliveryTests {
    static func newThreadNote() -> WatchVoiceNote {
        var note = sample(VoiceChunks.size + 1)
        note.threadID = ""
        note.bot = "chief-of-staff"
        return note
    }

    static func newThreadMetadata() {
        let note = newThreadNote()
        let messages = VoiceChunks.messages(for: note).map(wire)
        check("new thread: every piece names the bot, no thread", messages.count == 2
              && messages.allSatisfy { $0[WatchLink.bot] as? String == "chief-of-staff" && $0[WatchLink.threadID] as? String == "" })
        let parsed = messages.compactMap(VoiceChunks.piece(from:))
        check("new thread: pieces read back with the bot", parsed.count == 2 && parsed.allSatisfy { $0.bot == "chief-of-staff" && $0.threadID.isEmpty })
        check("in thread: no bot key on the wire", VoiceChunks.messages(for: sample(100)).allSatisfy { $0[WatchLink.bot] == nil })
        check("in thread: pieces read back without a bot", VoiceChunks.messages(for: sample(100)).compactMap(VoiceChunks.piece(from:)).first?.bot == nil)

        var both = messages[0]
        both[WatchLink.threadID] = "thr_x"
        check("new thread: a bot and a thread together is refused", VoiceChunks.piece(from: both) == nil)
        var badBot = messages[0]
        badBot[WatchLink.bot] = "../cos"
        check("new thread: an unsafe bot id is refused", VoiceChunks.piece(from: badBot) == nil)
        var neither = messages[0]
        neither[WatchLink.bot] = nil
        check("no bot and no thread is refused", VoiceChunks.piece(from: neither) == nil)

        var file: [String: Any] = [WatchLink.kind: WatchLink.Kind.voice.rawValue, WatchLink.requestID: note.requestID, WatchLink.threadID: "",
                                   WatchLink.bot: "chief-of-staff", WatchLink.durationSec: 3.0, WatchLink.levels: [0.5]]
        check("new thread: the file backstop reads the bot", VoiceChunks.note(from: wire(file), data: note.data)?.bot == "chief-of-staff")
        file[WatchLink.bot] = nil
        file[WatchLink.threadID] = "thr_old"
        let old = VoiceChunks.note(from: wire(file), data: note.data)
        check("in thread: an old file without a bot still reads", old?.threadID == "thr_old" && old?.bot == nil)

        let oldRecent = #"{"entries":[{"id":"r1","at":0}]}"#.data(using: .utf8) ?? Data()
        let decoded = try? JSONDecoder().decode(RecentVoiceRequests.self, from: oldRecent)
        check("recent: an older saved list still decodes", decoded?.contains("r1") == true && decoded?.threadID(for: "r1") == nil)
    }

    static func newThreadInbox(_ dir: () -> URL) async {
        let saved = Saved()
        let server = Counter()
        let note = newThreadNote()
        let create: VoiceInbox.Post = { _ in await server.bump() ? "thr_started" : nil }
        let inbox = VoiceInbox(pieces: VoicePieces(root: dir()), recent: RecentVoiceRequests(), saveRecent: { saved.value = $0 })
        let first = await inbox.post(note, using: create)
        let again = await inbox.post(note, using: create)
        var posts = await server.count
        check("new thread dedup: one thread, the retry gets its id", first == "thr_started" && again == "thr_started" && posts == 1)
        check("new thread dedup: the thread is saved with the id", saved.value.threadID(for: note.requestID) == "thr_started")

        let relaunched = VoiceInbox(pieces: VoicePieces(root: dir()), recent: saved.value, saveRecent: { _ in })
        let afterRelaunch = await relaunched.post(note, using: create)
        posts = await server.count
        check("new thread dedup: after a relaunch, same id, no second thread", afterRelaunch == "thr_started" && posts == 1)

        let inThread = sample(100)
        _ = await inbox.post(inThread, using: { note in note.threadID })
        check("in thread: no thread saved against the id", saved.value.contains(inThread.requestID) && saved.value.threadID(for: inThread.requestID) == nil)

        let phone = FakePhone(root: dir())
        let pieces = VoiceChunks.messages(for: note).map(wire)
        let partial = await phone.reply(to: pieces[0])
        check("new thread relay: a middle piece is only ok", partial[WatchLink.ok] as? Bool == true && partial[WatchLink.sent] == nil)
        let done = wire(await phone.reply(to: pieces[1]))
        check("new thread relay: the last piece's reply names the new thread", done[WatchLink.sent] as? Bool == true
              && done[WatchLink.threadID] as? String == "thr_new1" && phone.posted.count == 1)
        check("new thread relay: the posted note has the bot and no thread", phone.posted.first?.bot == "chief-of-staff" && phone.posted.first?.threadID == "")
        let retry = wire(await phone.reply(to: pieces[0]))
        check("new thread relay: a resent piece gets the same thread, no second post", retry[WatchLink.sent] as? Bool == true
              && retry[WatchLink.threadID] as? String == "thr_new1" && phone.posted.count == 1)
        let inThreadReply = wire(await phone.reply(to: VoiceChunks.messages(for: sample(100))[0]))
        check("in thread relay: the reply is unchanged (no thread id)", inThreadReply[WatchLink.sent] as? Bool == true && inThreadReply[WatchLink.threadID] == nil)
    }

    static func newThreadDelivery(_ dir: () -> URL) async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        do {
            let world = World(dir())
            var bots: [String?] = []
            world.delivery.onStatus = { status, entry in
                world.statuses.append(status)
                bots.append(entry.bot)
            }
            let recording = world.recording(VoiceChunks.size + 1)
            let id = await world.delivery.send(file: recording.file, threadID: "", duration: 3, levels: [0.4], diag: nil,
                                               bot: "chief-of-staff", requestID: "req-new-1")
            check("new thread delivery: the caller's request id", id == "req-new-1")
            check("new thread delivery: sent with the new thread", world.statuses == [.sending, .sent(threadID: "thr_new1")])
            check("new thread delivery: every status carries the bot", bots == ["chief-of-staff", "chief-of-staff"])
            check("new thread delivery: posted once with the bot", world.phone.posted.count == 1 && world.phone.posted.first?.bot == "chief-of-staff"
                  && world.phone.posted.first?.threadID == "" && world.phone.posted.first?.data == recording.data)
        }

        do {
            let world = World(dir())
            world.delivery.now = { start }
            world.link.loseReplyToPiece = 1
            let recording = world.recording(VoiceChunks.size + 1)
            let id = await world.delivery.send(file: recording.file, threadID: "", duration: 2, levels: [], diag: nil, bot: "chief-of-staff") ?? ""
            check("new thread lost reply: started, but the watch doesn't know", world.phone.posted.count == 1 && world.delivery.isWaiting(id))
            check("new thread lost reply: the backstop names the bot", world.link.transfers.first?.metadata[WatchLink.bot] as? String == "chief-of-staff")
            world.link.isReachable = true
            world.delivery.now = { start.addingTimeInterval(VoiceDelivery.retryAfter + 1) }
            await world.delivery.flush()
            check("new thread lost reply: the retry gets the same thread, one post", world.phone.posted.count == 1
                  && world.statuses.last == .sent(threadID: "thr_new1") && !world.delivery.isWaiting(id))
        }

        do {
            let world = World(dir())
            world.link.isReachable = false
            let recording = world.recording(1000)
            let id = await world.delivery.send(file: recording.file, threadID: "", duration: 1, levels: [], diag: nil, bot: "chief-of-staff") ?? ""
            check("new thread queued: waiting for the iPhone", world.statuses.last == .waitingForPhone && world.link.transfers.count == 1)
            let result = await world.link.deliverTransfer()
            let forOutbox = result.map { world.delivery.handleResult(requestID: $0.requestID, ok: $0.ok, error: $0.error, threadID: $0.threadID) } == true
            check("new thread queued: the file starts the thread and its result names it", result?.threadID == "thr_new1" && forOutbox
                  && world.statuses.last == .sent(threadID: "thr_new1") && !world.delivery.isWaiting(id))
        }

        do {
            let world = World(dir())
            let recording = world.recording(1000)
            _ = await world.delivery.send(file: recording.file, threadID: "thr_a", duration: 1, levels: [], diag: nil)
            check("in thread delivery: sent names no thread", world.statuses.last == .sent(threadID: nil))
        }
    }

    static func newChatFlow() {
        var flow = NewChatFlow()
        check("flow: starts idle", flow.stage == .idle && flow.threadID == nil)
        check("flow: the mic records", flow.record() && flow.stage == .recording)
        check("flow: a second tap while recording does nothing", !flow.record())
        flow.update(.sent(threadID: "thr_other"), requestID: "someone-else")
        check("flow: recording ignores other notes", flow.stage == .recording)
        flow.cancel()
        check("flow: cancel goes back to idle", flow.stage == .idle && flow.requestID == nil)

        _ = flow.record()
        flow.send(requestID: "r1")
        check("flow: stop sends", flow.stage == .sending && flow.requestID == "r1")
        check("flow: another note's status is ignored", !flow.update(.failed("x"), requestID: "r2") && flow.stage == .sending)
        flow.update(.waitingForPhone, requestID: "r1")
        check("flow: queued while the iPhone is away", flow.stage == .queued("Will send when it's nearby"))
        flow.update(.unconfirmed, requestID: "r1")
        check("flow: no answer yet is still queued", { if case .queued = flow.stage { true } else { false } }())
        flow.update(.checking, requestID: "r1")
        check("flow: checking again is sending", flow.stage == .sending)
        flow.update(.retrying("the server didn't take it"), requestID: "r1")
        check("flow: a refusal fails, retrying", flow.stage == .failed("the server didn't take it", willRetry: true))
        flow.update(.sending, requestID: "r1")
        flow.update(.sent(threadID: nil), requestID: "r1")
        check("flow: sent before the id is known", flow.stage == .sent(threadID: nil) && flow.threadID == nil)
        flow.update(.sent(threadID: "thr_new"), requestID: "r1")
        check("flow: sent with the new thread to open", flow.threadID == "thr_new")
        flow.reset()
        check("flow: reset for another chat", flow.stage == .idle && flow.requestID == nil)

        _ = flow.record()
        flow.send(requestID: "r3")
        flow.update(.failed("iPhone didn't take it for a week"), requestID: "r3")
        check("flow: the outbox giving up is a final failure", flow.stage == .failed("iPhone didn't take it for a week", willRetry: false))
        check("flow: record again from failed", flow.record() && flow.requestID == nil)
        flow.update(.sent(threadID: "thr_late"), requestID: "r3")
        check("flow: the old note's late status leaves the new recording alone", flow.stage == .recording)
        flow.nothingRecorded()
        check("flow: nothing recorded fails without retry", flow.stage == .failed("Nothing was recorded", willRetry: false))
        flow.send(requestID: "r4")
        check("flow: send only from recording", flow.stage == .failed("Nothing was recorded", willRetry: false) && flow.requestID == nil)

        var away = NewChatFlow()
        _ = away.record()
        away.leave()
        check("flow: leaving the page keeps a recording", away.stage == .recording)
        away.send(requestID: "r5")
        away.leave()
        check("flow: leaving keeps a note that's still sending", away.stage == .sending && away.requestID == "r5")
        away.update(.waitingForPhone, requestID: "r5")
        away.leave()
        check("flow: leaving clears the queued screen", away.stage == .idle && away.requestID == nil)
        _ = away.record()
        away.send(requestID: "r6")
        away.update(.sent(threadID: "thr_x"), requestID: "r6")
        away.leave()
        check("flow: leaving clears New chat started", away.stage == .idle && away.threadID == nil)
        _ = away.record()
        away.send(requestID: "r7")
        away.update(.retrying("the server didn't take it"), requestID: "r7")
        away.leave()
        check("flow: leaving clears a failure", away.stage == .idle)
    }
}
