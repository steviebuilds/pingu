import Foundation

@main
@MainActor
struct VoiceDeliveryTests {
    static var failures = 0

    static func check(_ name: String, _ condition: Bool) {
        print(condition ? "PASS \(name)" : "FAIL \(name)")
        if !condition { failures += 1 }
    }

    static func main() async {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pingu-voice-tests-\(UUID().uuidString)", isDirectory: true)
        var dirs = 0
        let dir = { () -> URL in
            dirs += 1
            return base.appendingPathComponent("\(dirs)", isDirectory: true)
        }

        await pieces(dir)
        await inbox(dir)
        await delivery(dir)
        newThreadMetadata()
        await newThreadInbox(dir)
        await newThreadDelivery(dir)
        newChatFlow()
        newChatLink()
        micCheck()
        voiceSetup()

        // external: exit() doesn't run `defer` blocks.
        try? FileManager.default.removeItem(at: base)
        print(failures == 0 ? "All checks passed" : "\(failures) check(s) failed")
        exit(failures == 0 ? 0 : 1)
    }

    static func pieces(_ dir: () -> URL) async {
        let size = VoiceChunks.size
        for (name, bytes, count) in [("1 chunk", 12_345, 1), ("2 chunks", size + 1, 2), ("9 chunks", 8 * size + 17, 9)] {
            let note = sample(bytes)
            let messages = VoiceChunks.messages(for: note).map(wire)
            check("\(name): split count", VoiceChunks.split(note.data).count == count && messages.count == count)
            let parsed = messages.compactMap(VoiceChunks.piece(from:))
            check("\(name): every piece reads back", parsed.count == count && parsed.map(\.index) == Array(0..<count))
            check("\(name): only piece 0 carries the info", parsed.first?.info?.diag == note.diag && parsed.dropFirst().allSatisfy { $0.info == nil })
            let store = VoicePieces(root: dir())
            var last: VoicePieces.Outcome?
            for (index, piece) in parsed.enumerated() {
                last = try? store.add(piece)
                if index < count - 1 { check("\(name): waiting after piece \(index)", last == .waiting(have: index + 1, of: count)) }
            }
            check("\(name): assembles the same note", last == .complete(note))
            check("\(name): folder gone once assembled", folders(store.root).isEmpty)
        }

        do {
            let note = sample(8 * size + 17)
            let parsed = VoiceChunks.messages(for: note).map(wire).compactMap(VoiceChunks.piece(from:))
            let store = VoicePieces(root: dir())
            let order = [5, 8, 1, 0, 7, 2, 6, 3, 4]
            var outcomes: [VoicePieces.Outcome] = []
            for index in order { if let outcome = try? store.add(parsed[index]) { outcomes.append(outcome) } }
            check("out of order: waits until the last", Array(outcomes.dropLast()) == (1...8).map { VoicePieces.Outcome.waiting(have: $0, of: 9) })
            check("out of order: assembles in index order", outcomes.last == .complete(note))
        }

        do {
            let note = sample(size + 1)
            let parsed = VoiceChunks.messages(for: note).map(wire).compactMap(VoiceChunks.piece(from:))
            let store = VoicePieces(root: dir())
            check("duplicate: first copy", (try? store.add(parsed[1])) == .waiting(have: 1, of: 2))
            check("duplicate: second copy still 1 of 2", (try? store.add(parsed[1])) == .waiting(have: 1, of: 2))
            check("duplicate: completes with the data once", (try? store.add(parsed[0])) == .complete(note))
        }

        do {
            let note = sample(8 * size + 17)
            let parsed = VoiceChunks.messages(for: note).map(wire).compactMap(VoiceChunks.piece(from:))
            let start = Date()
            let store = VoicePieces(root: dir())
            var last: VoicePieces.Outcome?
            for piece in parsed where piece.index != 4 { last = try? store.add(piece, now: start) }
            check("missing: waiting 8 of 9", last == .waiting(have: 8, of: 9))
            store.sweep(now: start.addingTimeInterval(60))
            check("missing: a recent partial is kept", folders(store.root).count == 1)
            store.sweep(now: start.addingTimeInterval(store.staleAfter + 1))
            check("missing: a stale partial is swept", folders(store.root).isEmpty)
        }

        do {
            let good = wire(VoiceChunks.messages(for: sample(10))[0])
            let edits: [(String, (inout [String: Any]) -> Void)] = [
                ("unsafe request id", { $0[WatchLink.requestID] = "../escape" }),
                ("index past count", { $0[WatchLink.index] = 1 }),
                ("no pieces", { $0[WatchLink.count] = 0 }),
                ("too many pieces", { $0[WatchLink.count] = VoiceChunks.maxCount + 1 }),
                ("oversized piece", { $0[WatchLink.data] = Data(count: VoiceChunks.size + 1) }),
                ("no thread", { $0[WatchLink.threadID] = nil }),
            ]
            check("bad: the untouched piece reads", VoiceChunks.piece(from: good) != nil)
            for (name, edit) in edits {
                var message = good
                edit(&message)
                check("bad: \(name)", VoiceChunks.piece(from: message) == nil)
            }
            check("bad: empty audio is one empty piece", VoiceChunks.split(Data()) == [Data()])
        }

        do {
            let old = wire([WatchLink.kind: WatchLink.Kind.voice.rawValue, WatchLink.threadID: "thr_a", WatchLink.durationSec: 3.5,
                            WatchLink.levels: [0.1, 0.9], WatchLink.data: Data([1, 2, 3])])
            let note = VoiceChunks.note(from: old, data: old[WatchLink.data] as? Data)
            check("inline: old builds still read", note?.threadID == "thr_a" && note?.durationSec == 3.5 && note?.levels == [0.1, 0.9])
            check("inline: no request id gets a fresh one", note.map { VoiceChunks.isSafeID($0.requestID) } == true)
            check("inline: no audio is refused", VoiceChunks.note(from: old, data: Data()) == nil)
        }
    }

    static func inbox(_ dir: () -> URL) async {
        do {
            var recent = RecentVoiceRequests()
            let start = Date()
            recent.insert("a", now: start)
            recent.insert("b", now: start.addingTimeInterval(1))
            recent.insert("a", now: start.addingTimeInterval(2))
            check("recent: contains", recent.contains("a") && recent.contains("b") && !recent.contains("c"))
            check("recent: a repeat moves to the end", recent.entries.map(\.id) == ["b", "a"])
            let decoded = try? JSONDecoder().decode(RecentVoiceRequests.self, from: JSONEncoder().encode(recent))
            check("recent: survives a relaunch", decoded == recent)
            recent.insert("late", now: start.addingTimeInterval(RecentVoiceRequests.keepFor + 10))
            check("recent: a week-old id is dropped", recent.entries.map(\.id) == ["late"])
            for n in 0..<(RecentVoiceRequests.keep + 5) { recent.insert("n\(n)", now: start.addingTimeInterval(RecentVoiceRequests.keepFor + 20)) }
            check("recent: keeps the newest \(RecentVoiceRequests.keep)", recent.entries.count == RecentVoiceRequests.keep && recent.entries.last?.id == "n204"
                  && !recent.contains("n4") && recent.contains("n5"))
        }

        let saved = Saved()
        let server = Counter()
        let note = sample(100)
        let send: VoiceInbox.Post = { note in await server.bump() ? note.threadID : nil }
        let inbox = VoiceInbox(pieces: VoicePieces(root: dir()), recent: RecentVoiceRequests(),
                               saveRecent: { saved.value = $0 })
        let first = await inbox.post(note, using: send)
        let again = await inbox.post(note, using: send)
        var posts = await server.count
        check("dedup: posts once", first == "thr_test" && again == "thr_test" && posts == 1)
        check("dedup: the posted id is saved", saved.value.contains(note.requestID))

        let relaunched = VoiceInbox(pieces: VoicePieces(root: dir()), recent: saved.value, saveRecent: { _ in })
        let afterRelaunch = await relaunched.post(note, using: send)
        posts = await server.count
        let remembered = await relaunched.wasPosted(note.requestID)
        check("dedup: still posts once after a relaunch", afterRelaunch == "thr_test" && posts == 1 && remembered)

        let down: VoiceInbox.Post = { _ in nil }
        let other = sample(100)
        let refused = await inbox.post(other, using: down)
        let refusedRemembered = await inbox.wasPosted(other.requestID)
        check("dedup: a refused note isn't remembered", refused == nil && !refusedRemembered)
        let retried = await inbox.post(other, using: send)
        posts = await server.count
        check("dedup: and posts on its next arrival", retried == "thr_test" && posts == 2)

        let entered = Gate()
        let release = Gate()
        let slow: VoiceInbox.Post = { note in
            _ = await server.bump()
            await entered.open()
            await release.wait()
            return note.threadID
        }
        let third = sample(100)
        let one = Task { await inbox.post(third, using: slow) }
        await entered.wait()
        let two = Task { await inbox.post(third, using: slow) }
        await Task.yield()
        await release.open()
        let results = (await one.value, await two.value)
        posts = await server.count
        check("dedup: two arrivals at once post once", results == ("thr_test", "thr_test") && posts == 3)
    }

    static func delivery(_ dir: () -> URL) async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        do {
            let world = World(dir())
            var savedWhileSending: [Int] = []
            world.delivery.onStatus = { status, _ in
                world.statuses.append(status)
                if status == .sending { savedWhileSending.append(world.delivery.outbox.entries().count) }
            }
            let recording = world.recording(VoiceChunks.size + 1)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_a", duration: 4.2, levels: [0.2, 0.6], diag: "{\"v\":1}")
            check("reachable: kept in the outbox while sending", savedWhileSending == [1])
            check("reachable: statuses", world.statuses == [.sending, .sent(threadID: nil)])
            check("reachable: posted once with its audio and diag", world.phone.posted.count == 1 && world.phone.posted.first?.data == recording.data
                  && world.phone.posted.first?.requestID == id && world.phone.posted.first?.diag == "{\"v\":1}"
                  && world.phone.posted.first?.levels == [0.2, 0.6] && world.phone.posted.first?.durationSec == 4.2)
            check("reachable: two pieces", world.link.piecesSent == 2)
            check("reachable: removed once confirmed", world.delivery.outbox.entries().isEmpty && id.map { !world.delivery.isWaiting($0) } == true)
            check("reachable: the recording moved in", !FileManager.default.fileExists(atPath: recording.file.path))
            check("reachable: no file transfer", world.link.transfers.isEmpty)
            check("reachable: no pieces left on the phone", folders(world.phone.root).isEmpty)
        }

        do {
            let world = World(dir())
            world.link.isReachable = false
            let recording = world.recording(2 * VoiceChunks.size + 5)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_b", duration: 9, levels: [0.5], diag: nil) ?? ""
            check("unreachable: says it's waiting", world.statuses == [.waitingForPhone])
            check("unreachable: stays in the outbox", world.delivery.isWaiting(id))
            let metadata = world.link.transfers.first?.metadata ?? [:]
            check("unreachable: one file transfer with the note's metadata", world.link.transfers.count == 1
                  && metadata[WatchLink.kind] as? String == WatchLink.Kind.voice.rawValue && metadata[WatchLink.requestID] as? String == id
                  && metadata[WatchLink.threadID] as? String == "thr_b" && metadata[WatchLink.diag] == nil)
            check("unreachable: nothing posted yet", world.phone.posted.isEmpty && world.link.piecesSent == 0)
            await world.delivery.flush()
            check("unreachable: a second flush doesn't queue another transfer", world.link.transfers.count == 1)
            world.link.isReachable = true
            await world.delivery.flush()
            check("flush: posted once as pieces", world.phone.posted.count == 1 && world.phone.posted.first?.data == recording.data && world.link.piecesSent == 3)
            check("flush: transfer cancelled", world.link.transfers.isEmpty && world.link.cancelled == [id])
            check("flush: removed from the outbox", !world.delivery.isWaiting(id))
            check("flush: statuses", world.statuses == [.waitingForPhone, .waitingForPhone, .sending, .sent(threadID: nil)])
        }

        do {
            let world = World(dir())
            world.link.isReachable = false
            let recording = world.recording(1000)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_c", duration: 1, levels: [], diag: "d") ?? ""
            let result = await world.link.deliverTransfer()
            check("transfer first: the phone posts the file", world.phone.posted.count == 1 && world.phone.posted.first?.requestID == id
                  && world.phone.posted.first?.diag == "d" && result?.ok == true)
            check("transfer first: its result is for the outbox", result.map { world.delivery.handleResult(requestID: $0.requestID, ok: $0.ok, error: $0.error) } == true)
            check("transfer first: removed", world.delivery.outbox.entries().isEmpty && world.statuses.last == .sent(threadID: nil))
            world.link.isReachable = true
            await world.delivery.flush()
            check("transfer first: nothing sent again", world.link.piecesSent == 0 && world.phone.posted.count == 1)
        }

        do {
            let world = World(dir())
            world.link.isReachable = false
            world.link.cancelComesTooLate = true
            let recording = world.recording(1000)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_d", duration: 1, levels: [], diag: nil) ?? ""
            // external: WatchConnectivity transfers its own copy of the file.
            let copy = world.root.appendingPathComponent("copy.m4a")
            try? FileManager.default.copyItem(at: world.link.transfers[0].file, to: copy)
            world.link.transfers[0].file = copy
            world.link.isReachable = true
            await world.delivery.flush()
            let result = await world.link.deliverTransfer()
            check("late file: posted once", world.phone.posted.count == 1 && result?.ok == true)
            check("late file: its result isn't for the outbox", result.map { world.delivery.handleResult(requestID: $0.requestID, ok: $0.ok, error: $0.error) } == false
                  && !world.delivery.isWaiting(id))
        }

        do {
            let world = World(dir())
            world.delivery.now = { start }
            world.link.dropAfterPieces = 1
            let recording = world.recording(2 * VoiceChunks.size + 5)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_e", duration: 9, levels: [], diag: nil) ?? ""
            check("cut off: waiting, with a transfer", world.statuses.last == .waitingForPhone && world.link.transfers.count == 1 && world.delivery.isWaiting(id))
            check("cut off: the phone holds a partial", folders(world.phone.root).count == 1 && world.phone.posted.isEmpty)
            world.link.isReachable = true
            world.link.dropAfterPieces = nil
            world.delivery.now = { start.addingTimeInterval(5) }
            await world.delivery.flush()
            check("cut off: a flush straight after doesn't resend", world.link.piecesSent == 1)
            world.delivery.now = { start.addingTimeInterval(VoiceDelivery.retryAfter + 1) }
            await world.delivery.flush()
            check("cut off: a later flush sends it", world.phone.posted.count == 1 && world.phone.posted.first?.data == recording.data
                  && world.link.piecesSent == 4)
            check("cut off: transfer cancelled and outbox empty", world.link.transfers.isEmpty && !world.delivery.isWaiting(id))
            check("cut off: no partial left", folders(world.phone.root).isEmpty)
        }

        do {
            let world = World(dir())
            world.delivery.now = { start }
            world.link.loseReplyToPiece = 1
            let recording = world.recording(VoiceChunks.size + 1)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_f", duration: 2, levels: [], diag: nil) ?? ""
            check("lost reply: posted, but the watch doesn't know", world.phone.posted.count == 1 && world.delivery.isWaiting(id))
            world.link.isReachable = true
            world.delivery.now = { start.addingTimeInterval(VoiceDelivery.retryAfter + 1) }
            await world.delivery.flush()
            check("lost reply: one piece settles it", world.link.piecesSent == 3 && world.phone.posted.count == 1)
            check("lost reply: cleared", !world.delivery.isWaiting(id) && world.link.transfers.isEmpty && world.statuses.last == .sent(threadID: nil))
        }

        do {
            let world = World(dir())
            world.delivery.now = { start }
            world.phone.serverUp = false
            let recording = world.recording(1000)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_g", duration: 1, levels: [], diag: nil) ?? ""
            check("refused: says why", world.statuses.last == .retrying("the server didn't take it"))
            check("refused: kept, no transfer", world.delivery.isWaiting(id) && world.link.transfers.isEmpty && world.phone.posted.isEmpty)
            world.phone.serverUp = true
            world.delivery.now = { start.addingTimeInterval(VoiceDelivery.retryAfter + 1) }
            await world.delivery.flush()
            check("refused: sent on a later flush", world.phone.posted.count == 1 && !world.delivery.isWaiting(id))
        }

        do {
            let world = World(dir())
            var clock = start
            world.delivery.now = { clock }
            world.phone.serverUp = false
            let recording = world.recording(1000)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_gone", duration: 1, levels: [], diag: nil) ?? ""
            clock = start.addingTimeInterval(VoiceDelivery.retryAfter + 1)
            await world.delivery.flush()
            check("refusals: the second try goes after retryAfter", world.link.piecesSent == 2 && world.delivery.isWaiting(id))
            clock = clock.addingTimeInterval(VoiceDelivery.retryAfter + 1)
            await world.delivery.flush()
            check("refusals: then it waits longer", world.link.piecesSent == 2)
            for refusals in 2..<8 {
                clock = clock.addingTimeInterval(VoiceDelivery.wait(refusals: refusals))
                await world.delivery.flush()
            }
            check("refusals: a try after each wait", world.link.piecesSent == 8)
            check("refusals: waits of 30 s, 2, 8 and 32 minutes, then 32",
                  [0, 1, 2, 3, 4, 5, 9].map { VoiceDelivery.wait(refusals: $0) } == [30, 30, 120, 480, 1920, 1920, 1920])
            let dropped = world.statuses.contains { if case .failed = $0 { true } else { false } }
            check("refusals: never dropped for it (the phone can't tell a deleted thread from no signal), and says the latest reason",
                  world.delivery.isWaiting(id) && !dropped && world.statuses.last == .retrying("the server didn't take it"))
            world.phone.serverUp = true
            clock = clock.addingTimeInterval(VoiceDelivery.wait(refusals: 8))
            await world.delivery.flush()
            check("refusals: sent once the server takes it", world.phone.posted.count == 1 && !world.delivery.isWaiting(id)
                  && world.statuses.last == .sent(threadID: nil))
        }

        do {
            let world = World(dir())
            world.link.isReachable = false
            let first = await world.delivery.send(file: world.recording(1000).file, threadID: "thr_l1", duration: 1, levels: [], diag: nil) ?? ""
            let second = await world.delivery.send(file: world.recording(1001).file, threadID: "thr_l2", duration: 1, levels: [], diag: nil) ?? ""
            world.link.isReachable = true
            world.link.duringNextPiece = {
                if let result = await world.link.deliverTransfer(for: second) {
                    _ = world.delivery.handleResult(requestID: result.requestID, ok: result.ok, error: result.error)
                }
            }
            await world.delivery.flush()
            let failed = world.statuses.contains { if case .failed = $0 { true } else { false } }
            check("settled mid-flush: the later note posted once, by its transfer", world.phone.posted.map(\.requestID) == [second, first]
                  && world.link.piecesSent == 1)
            check("settled mid-flush: skipped, not dropped as unreadable", !failed && world.statuses.last == .sent(threadID: nil)
                  && !world.link.cancelled.contains(second) && !world.delivery.isWaiting(first) && !world.delivery.isWaiting(second))
        }

        do {
            let world = World(dir())
            world.link.noReplyToPieces = [1]
            let recording = world.recording(VoiceChunks.size + 1)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_slow", duration: 2, levels: [], diag: nil) ?? ""
            check("no reply: checks again, then sent", world.statuses == [.sending, .checking, .sent(threadID: nil)])
            check("no reply: posted once, settled by one piece", world.phone.posted.count == 1 && world.link.piecesSent == 3)
            check("no reply: no transfer, outbox empty", world.link.transfers.isEmpty && !world.delivery.isWaiting(id))
        }

        do {
            let world = World(dir())
            world.link.noReplyToPieces = [1, 0]
            let recording = world.recording(VoiceChunks.size + 1)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_slow2", duration: 2, levels: [], diag: nil) ?? ""
            check("no reply twice: unconfirmed, not unreachable", world.statuses == [.sending, .checking, .unconfirmed])
            check("no reply twice: kept, with a transfer", world.delivery.isWaiting(id) && world.link.transfers.count == 1)
            let result = await world.link.deliverTransfer()
            let forOutbox = result.map { world.delivery.handleResult(requestID: $0.requestID, ok: $0.ok, error: $0.error) } == true
            check("no reply twice: the transfer settles it, posted once", world.phone.posted.count == 1 && result?.ok == true
                  && forOutbox && !world.delivery.isWaiting(id) && world.statuses.last == .sent(threadID: nil))
        }

        do {
            let world = World(dir())
            world.link.isReachable = false
            let recording = world.recording(1000)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_bad", duration: 1, levels: [], diag: nil) ?? ""
            let audio = world.delivery.outbox.audio(id)
            try? FileManager.default.removeItem(at: audio)
            try? FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
            world.link.isReachable = true
            await world.delivery.flush()
            check("unreadable: dropped, transfer cancelled, says so", !world.delivery.isWaiting(id) && world.link.cancelled == [id]
                  && world.statuses.last == .failed("the recording couldn't be read"))
        }

        do {
            let world = World(dir())
            world.link.isReachable = false
            let recording = world.recording(1000)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_h", duration: 1, levels: [], diag: nil) ?? ""
            let relaunched = VoiceDelivery(outbox: VoiceOutbox(root: world.delivery.outbox.root), link: world.link)
            await relaunched.flush()
            check("relaunch: the note is still there", relaunched.isWaiting(id) && relaunched.outbox.entries().first?.threadID == "thr_h")
            check("relaunch: no second transfer", world.link.transfers.count == 1)
            world.link.isReachable = true
            await relaunched.flush()
            check("relaunch: sent and cancelled", world.phone.posted.count == 1 && world.link.transfers.isEmpty && !relaunched.isWaiting(id))
        }

        do {
            let world = World(dir())
            world.link.isActivated = false
            world.link.isReachable = false
            let recording = world.recording(1000)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_i", duration: 1, levels: [], diag: nil) ?? ""
            check("not activated: kept, no transfer", world.delivery.isWaiting(id) && world.link.transfers.isEmpty)
            world.link.isActivated = true
            world.link.isReachable = true
            await world.delivery.flush()
            check("not activated: sent once activated", world.phone.posted.count == 1 && !world.delivery.isWaiting(id))
        }

        do {
            let world = World(dir())
            world.delivery.now = { start }
            world.link.isReachable = false
            let recording = world.recording(1000)
            let id = await world.delivery.send(file: recording.file, threadID: "thr_j", duration: 1, levels: [], diag: nil) ?? ""
            world.delivery.now = { start.addingTimeInterval(VoiceDelivery.maxAge + 1) }
            await world.delivery.flush()
            check("week old: dropped", !world.delivery.isWaiting(id) && world.link.transfers.isEmpty && world.phone.posted.isEmpty)
            check("week old: says so", world.statuses.last == .failed("iPhone didn't take it for a week"))
        }

        do {
            let world = World(dir())
            world.link.isReachable = false
            var ids: [String] = []
            for n in 0..<3 {
                world.delivery.now = { start.addingTimeInterval(Double(n)) }
                ids.append(await world.delivery.send(file: world.recording(100 + n).file, threadID: "thr_k\(n)", duration: 1, levels: [], diag: nil) ?? "")
            }
            world.link.isReachable = true
            await world.delivery.flush()
            check("order: flushed oldest first", world.phone.posted.map(\.requestID) == ids)
        }
    }

    static func voiceSetup() {
        check("setup: voice processing first, nothing remembered", VoiceSetup.remembered(nil) == .voiceChat)
        check("setup: an unknown remembered value falls back to voice processing", VoiceSetup.remembered("bogus") == .voiceChat)
        check("setup: a remembered set-up is kept", VoiceSetup.remembered("rec") == .record && VoiceSetup.remembered("pr") == .playAndRecord)
        check("setup: Try again cycles vc → pr → rec → vc",
              VoiceSetup.voiceChat.next == .playAndRecord && VoiceSetup.playAndRecord.next == .record && VoiceSetup.record.next == .voiceChat)
        check("setup: one tap tries all three once, from the default", VoiceSetup.voiceChat.tries == [.voiceChat, .playAndRecord, .record])
        check("setup: one tap tries all three once, from a remembered one", VoiceSetup.record.tries == [.record, .voiceChat, .playAndRecord])
        check("setup: diag names", VoiceSetup.allCases.map(\.rawValue) == ["vc", "pr", "rec"])

        var meter = LevelMeter()
        check("meter: nothing yet reads the floor", meter.read() == (LevelMeter.floor, LevelMeter.floor))
        let sine = (0..<16_000).map { Float(0.5 * sin(2 * Double.pi * 440 * Double($0) / 16_000)) }
        meter.add(sine)
        let loud = meter.read()
        check("meter: a 0.5 sine reads about −9 dB average and −6 dB peak", abs(loud.average + 9.03) < 0.1 && abs(loud.peak + 6.02) < 0.1)
        check("meter: a loud reading is not repeated when no samples arrive", loud.average > -10
              && meter.read() == (LevelMeter.floor, LevelMeter.floor))
        meter.add([Float](repeating: 0.001, count: 400))
        let hiss = meter.read()
        check("meter: −60 dB hiss stays under MicCheck's live levels",
              abs(hiss.average + 60) < 0.1 && hiss.average < MicCheck.liveAverage && hiss.peak < MicCheck.livePeak)
        meter.add([Float](repeating: 0, count: 10))
        check("meter: silence reads the floor", meter.read() == (LevelMeter.floor, LevelMeter.floor))
    }

    static func micCheck() {
        let hiss: [(Float, Float)] = [(-53.1, -45.2), (-55.8, -47.0), (-50.4, -43.1), (-54.2, -41.9), (-46.2, -39.8), (-55.9, -46.3),
                                      (-52.7, -44.0), (-49.6, -42.5), (-56.0, -48.1), (-51.3, -40.7), (-53.9, -45.5), (-50.0, -41.2),
                                      (-54.8, -44.9), (-47.5, -40.1), (-55.2, -46.8), (-52.0, -43.3)]
        do {
            var check1 = MicCheck()
            var verdicts: [MicCheck.Verdict] = [check1.add(average: -120, peak: -120)]
            for n in 0..<(MicCheck.window - 1) { verdicts.append(check1.add(average: hiss[n].0, peak: hiss[n].1)) }
            check("mic: still listening before the window fills (about 3 s)", MicCheck.window == 12 && verdicts.allSatisfy { $0 == .listening })
            check("mic: a recorded dead-mic hiss is dead (−46 to −56 dB average, −39.8 dB peak, jitter over 5 dB)",
                  check1.add(average: hiss[11].0, peak: hiss[11].1) == .dead)
            for reading in hiss.dropFirst(12) { check1.add(average: reading.0, peak: reading.1) }
            check("mic: and stays dead while the hiss goes on", check1.verdict == .dead)
            check("mic: speaking afterwards flips it to live", check1.add(average: -33, peak: -18) == .live)
            check("mic: and it stays live", check1.add(average: -55, peak: -47) == .live)
            check("mic: stats", check1.count == hiss.count + 3 && check1.maxPeak == -18 && check1.minAverage == -120
                  && check1.maxAverage == -33)
            check("mic: trace keeps every reading as whole dB", check1.trace.count == hiss.count + 3 && check1.trace.first == -120
                  && check1.trace[5] == -46 && check1.trace.last == -55)
        }
        do {
            var check2 = MicCheck()
            check2.add(average: -70, peak: -70)
            let speech: [(Float, Float)] = [(-48, -41), (-42, -33), (-36, -24), (-31, -19), (-38, -27), (-45, -36)]
            let verdicts = speech.map { check2.add(average: $0.0, peak: $0.1) }
            check("mic: speech is live within a second", verdicts.prefix(2) == [.listening, .listening] && verdicts[2] == .live)
            for _ in 0..<20 { check2.add(average: -60, peak: -55) }
            check("mic: live latches through a pause", check2.verdict == .live)
        }
        do {
            var check3 = MicCheck()
            check("mic: an average at −40 dB alone is live", check3.add(average: -40, peak: -38) == .live)
            var check4 = MicCheck()
            check("mic: a peak at −30 dB alone is live", check4.add(average: -52, peak: -30) == .live)
            var check5 = MicCheck()
            for _ in 0...MicCheck.window { check5.add(average: -40.6, peak: -30.4) }
            check("mic: just under both lines is dead", check5.verdict == .dead)
        }
        do {
            var check6 = MicCheck()
            for _ in 0...MicCheck.window { check6.add(average: .nan, peak: -.infinity) }
            check("mic: no readings at all is dead, not a crash", check6.verdict == .dead && check6.meanAverage == -160)
            for _ in 0..<40 { check6.add(average: -50, peak: -50) }
            check("mic: trace stops at 40 readings", check6.trace.count == MicCheck.traceLength && check6.trace.first == -160
                  && check6.trace.last == -50)
        }
        do {
            var wristDown = MicCheck()
            wristDown.add(average: -120, peak: -120)
            wristDown.missedReadings()
            for reading in hiss { wristDown.add(average: reading.0, peak: reading.1) }
            check("mic: quiet readings after time off screen never turn dead", wristDown.verdict == .listening)
            check("mic: but speech still turns it live", wristDown.add(average: -33, peak: -18) == .live)
            var deadFirst = MicCheck()
            for reading in hiss { deadFirst.add(average: reading.0, peak: reading.1) }
            deadFirst.missedReadings()
            deadFirst.add(average: -55, peak: -47)
            check("mic: dead before the wrist went down stays dead", deadFirst.verdict == .dead)
        }
    }

    static func sample(_ bytes: Int) -> WatchVoiceNote {
        WatchVoiceNote(requestID: UUID().uuidString, threadID: "thr_test", data: Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }),
                       durationSec: 7.5, levels: [0, 0.25, 1], diag: #"{"v":1,"cfg":"pr"}"#)
    }

    // external: WatchConnectivity carries property-list types only, and numbers come back as NSNumber.
    static func wire(_ message: [String: Any]) -> [String: Any] {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: message, format: .binary, options: 0),
              let back = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            check("wire: property-list types only", false)
            return [:]
        }
        return back
    }

    static func folders(_ root: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    }
}

@MainActor
final class World {
    let root: URL
    let phone: FakePhone
    let link: FakeLink
    let delivery: VoiceDelivery
    var statuses: [VoiceDelivery.Status] = []

    init(_ root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        phone = FakePhone(root: root.appendingPathComponent("phone-pieces", isDirectory: true))
        link = FakeLink(phone: phone)
        delivery = VoiceDelivery(outbox: VoiceOutbox(root: root.appendingPathComponent("outbox", isDirectory: true)), link: link)
        delivery.onStatus = { [weak self] status, _ in self?.statuses.append(status) }
    }

    func recording(_ bytes: Int) -> (file: URL, data: Data) {
        let data = VoiceDeliveryTests.sample(bytes).data
        let file = root.appendingPathComponent("rec-\(UUID().uuidString).m4a")
        try? data.write(to: file)
        return (file, data)
    }
}

@MainActor
final class FakePhone {
    let root: URL
    let inbox: VoiceInbox
    var serverUp = true
    var posted: [WatchVoiceNote] = []

    init(root: URL) {
        self.root = root
        inbox = VoiceInbox(pieces: VoicePieces(root: root), recent: RecentVoiceRequests(), saveRecent: { _ in })
    }

    func post(_ note: WatchVoiceNote) -> String? {
        guard serverUp else { return nil }
        posted.append(note)
        return note.bot == nil ? note.threadID : "thr_new\(posted.count)"
    }

    func reply(to message: [String: Any]) async -> [String: Any] {
        await VoiceRelay.reply(to: message, inbox: inbox) { note in await self.post(note) }
    }
}

struct NotReachable: Error {}

@MainActor
final class FakeLink: VoiceLink {
    let phone: FakePhone
    var isActivated = true
    var isReachable = true
    var dropAfterPieces: Int?
    var loseReplyToPiece: Int?
    var noReplyToPieces: [Int] = []
    var duringNextPiece: (() async -> Void)?
    var cancelComesTooLate = false
    private(set) var piecesSent = 0
    var transfers: [(file: URL, metadata: [String: Any])] = []
    private(set) var cancelled: [String] = []

    init(phone: FakePhone) { self.phone = phone }

    func sendPiece(_ message: [String: Any]) async throws -> [String: Any] {
        if let dropAfterPieces, piecesSent >= dropAfterPieces { isReachable = false }
        guard isReachable else { throw NotReachable() }
        piecesSent += 1
        if let duringNextPiece {
            self.duringNextPiece = nil
            await duringNextPiece()
        }
        let request = VoiceDeliveryTests.wire(message)
        let reply = VoiceDeliveryTests.wire(await phone.reply(to: request))
        if let lose = loseReplyToPiece, (request[WatchLink.index] as? NSNumber)?.intValue == lose {
            loseReplyToPiece = nil
            isReachable = false
            throw NotReachable()
        }
        if let silent = noReplyToPieces.first, (request[WatchLink.index] as? NSNumber)?.intValue == silent {
            noReplyToPieces.removeFirst()
            throw VoiceNoReply()
        }
        guard reply[WatchLink.ok] as? Bool == true else { throw VoiceRefusal(message: reply[WatchLink.error] as? String ?? "") }
        return reply
    }

    func hasTransfer(for requestID: String) -> Bool { transfers.contains { $0.metadata[WatchLink.requestID] as? String == requestID } }

    func transfer(_ file: URL, metadata: [String: Any]) { transfers.append((file, VoiceDeliveryTests.wire(metadata))) }

    func cancelTransfers(for requestID: String) {
        cancelled.append(requestID)
        if !cancelComesTooLate { transfers.removeAll { $0.metadata[WatchLink.requestID] as? String == requestID } }
    }

    func deliverTransfer(for requestID: String? = nil) async -> (requestID: String, ok: Bool, error: String?, threadID: String?)? {
        guard let at = transfers.firstIndex(where: { requestID == nil || $0.metadata[WatchLink.requestID] as? String == requestID }) else {
            return nil
        }
        let transfer = transfers.remove(at: at)
        let requestID = transfer.metadata[WatchLink.requestID] as? String ?? ""
        var thread: String?
        if let note = VoiceChunks.note(from: transfer.metadata, data: try? Data(contentsOf: transfer.file)) {
            thread = await phone.inbox.post(note) { note in await self.phone.post(note) }
        }
        return (requestID, thread != nil, thread == nil ? "the server didn't take it" : nil, thread)
    }
}

final class Saved: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = RecentVoiceRequests()
    var value: RecentVoiceRequests {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            stored = newValue
        }
    }
}

actor Counter {
    private(set) var count = 0
    func bump() -> Bool {
        count += 1
        return true
    }
}

actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }
}
