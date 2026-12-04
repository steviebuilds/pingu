import Foundation
import UIKit
@preconcurrency import WatchConnectivity

/// The watch's way to the server. The watch never makes an HTTP call: it asks this relay over WatchConnectivity and the
/// iPhone app (on the tailnet) makes the call. The relay does nothing until the watch asks. A request wakes the app in
/// the background, so the session is activated at launch.
final class WatchRelay: NSObject, WCSessionDelegate, @unchecked Sendable {
    static let shared = WatchRelay()

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: Requests

    /// Handles one request and gives back the reply dictionary. Queued requests (`transferUserInfo`) go through here
    /// too; their outcome goes back with `transferUserInfo`, as the watch may not be listening any more.
    private func handle(_ message: [String: Any]) async -> [String: Any] {
        guard let kind = WatchLink.kind(of: message) else { return WatchLink.failure("Unknown request") }
        let threadID = message[WatchLink.threadID] as? String ?? ""
        let qid = message[WatchLink.qid] as? String ?? ""
        do {
            switch kind {
            case .summary:
                let data = try await PhoneAPI.call("GET", WatchAPI.summaryPath)
                return [WatchLink.ok: true, WatchLink.data: try Self.trimmedSummary(data)]
            case .thread:
                guard !threadID.isEmpty else { return WatchLink.failure("No thread") }
                let data = try await PhoneAPI.call("GET", WatchAPI.threadPath(threadID))
                let detail = try JSONDecoder().decode(WatchServerThreadDetail.self, from: data)
                return [WatchLink.ok: true, WatchLink.data: try Self.trimmedThread(WatchThread(detail))]
            case .answer:
                guard !threadID.isEmpty, !qid.isEmpty else { return WatchLink.failure("No question") }
                let text = (message[WatchLink.text] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let index = (message[WatchLink.index] as? NSNumber)?.intValue {
                    let label = message[WatchLink.label] as? String ?? ""
                    let already = try await PhoneAPI.answer(threadID: threadID, qid: qid, option: index, label: label, text: text.isEmpty ? nil : text)
                    return [WatchLink.ok: true, WatchLink.already: already]
                }
                guard !text.isEmpty else { return WatchLink.failure("No answer") }
                if message[WatchLink.fallback] as? Bool == true {
                    // "Reply…" on a notification: an answer, or a normal message if the question is gone or answered.
                    return try await PhoneAPI.reply(threadID: threadID, qid: qid, text: text) ? [WatchLink.ok: true] : WatchLink.failure("Couldn't send")
                }
                let already = try await PhoneAPI.answer(threadID: threadID, qid: qid, text: text)
                return [WatchLink.ok: true, WatchLink.already: already]
            case .snooze:
                guard !threadID.isEmpty, !qid.isEmpty else { return WatchLink.failure("No question") }
                let until = (message[WatchLink.until] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                try await PhoneAPI.snooze(threadID: threadID, qid: qid, until: until)
                return [WatchLink.ok: true]
            case .close:
                guard !threadID.isEmpty, !qid.isEmpty else { return WatchLink.failure("No question") }
                let already = try await PhoneAPI.close(threadID: threadID, qid: qid)
                return [WatchLink.ok: true, WatchLink.already: already]
            case .reply:
                let text = (message[WatchLink.text] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !threadID.isEmpty, !text.isEmpty else { return WatchLink.failure("Nothing to send") }
                let sent = await AppStore.shared.send(text: text, attachments: [], to: threadID)
                return sent ? [WatchLink.ok: true] : WatchLink.failure("Couldn't send")
            case .voiceChunk:
                return await VoiceRelay.reply(to: message, inbox: Self.voiceInbox) { await Self.postVoice($0) }
            case .voice:
                guard let note = VoiceChunks.note(from: message, data: message[WatchLink.data] as? Data) else { return WatchLink.failure("No voice note") }
                guard let thread = await Self.voiceInbox.post(note, using: { await Self.postVoice($0) }) else {
                    return WatchLink.failure("Couldn't send the voice note")
                }
                return VoiceRelay.sent(thread, newThread: note.bot != nil)
            case .result:
                return WatchLink.failure("Not a request")
            }
        } catch {
            return WatchLink.failure(await PhoneAPI.describe(error))
        }
    }

    static let maxSummaryThreads = 25
    static let maxSummaryCos = 12
    static let maxSummaryQuestions = 20
    /// What the cap may cut `cos` and `questions` down to before it starts on `threads`.
    static let minSummaryPageRows = 5
    /// Well under WatchConnectivity's message cap (near 64 KB), leaving room for the reply's own dictionary.
    static let maxReplyBytes = 40_000

    /// `GET /api/watch` has no size cap, so the phone trims before replying: one short line per thread, at most 25
    /// threads, up to 3 open questions each with no context (the thread view carries it) and only the recommended
    /// option's reason; at most 12 Chief of Staff rows (no questions) and 20 flat question cards, trimmed the same way.
    /// If it is still too big, flat cards go from the end, then Chief of Staff rows (each down to 5), then questions
    /// from the bottom `threads` rows, then those rows themselves.
    static func trimmedSummary(_ data: Data) throws -> Data {
        var summary = try JSONDecoder().decode(WatchSummary.self, from: data)
        let shortened = { (thread: WatchThreadSummary) -> WatchThreadSummary in
            var row = thread
            row.short = row.short.map { WatchText.short($0, limit: WatchThread.maxShort) }
            return row
        }
        summary.threads = summary.threads.prefix(maxSummaryThreads).map { thread in
            var row = shortened(thread)
            row.questions = row.questions.map { questions in
                questions.filter { $0.isOpen }.prefix(3).map { $0.trimmed(context: nil) }
            }
            return row
        }
        summary.cos = summary.cos.map { rows in
            rows.prefix(maxSummaryCos).map { thread in
                var row = shortened(thread)
                row.questions = nil
                return row
            }
        }
        summary.questions = summary.questions.map { items in
            items.prefix(maxSummaryQuestions).map { item in
                var card = item
                card.question = item.question.trimmed(context: nil)
                return card
            }
        }
        var encoded = try JSONEncoder().encode(summary)
        while encoded.count > maxReplyBytes {
            if let count = summary.questions?.count, count > minSummaryPageRows {
                summary.questions?.removeLast()
            } else if let count = summary.cos?.count, count > minSummaryPageRows {
                summary.cos?.removeLast()
            } else if let last = summary.threads.lastIndex(where: { !($0.questions ?? []).isEmpty }) {
                summary.threads[last].questions = []
            } else if !summary.threads.isEmpty {
                summary.threads.removeLast()
            } else {
                break
            }
            encoded = try JSONEncoder().encode(summary)
        }
        return encoded
    }

    /// A thread under the same cap: question context goes first, then the oldest messages, then the oldest cards.
    static func trimmedThread(_ thread: WatchThread) throws -> Data {
        var thread = thread
        var encoded = try JSONEncoder().encode(thread)
        while encoded.count > maxReplyBytes, !(thread.messages.isEmpty && thread.questions.isEmpty) {
            if thread.questions.contains(where: { $0.context != nil }) {
                thread.questions = thread.questions.map { $0.trimmed(context: nil) }
            } else if !thread.messages.isEmpty {
                thread.messages.removeFirst()
            } else {
                thread.questions.removeFirst()
            }
            encoded = try JSONEncoder().encode(thread)
        }
        return encoded
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {}
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let request = SendableMessage(message)
        let reply = SendableReply(replyHandler)
        Task {
            let task = await BackgroundWork.begin("Pingu watch request")
            reply.value(await handle(request.value))
            await BackgroundWork.end(task)
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        self.session(session, didReceiveMessage: message) { _ in }
    }

    /// Requests the watch queued while the phone was away arrive here when it's back.
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        let request = SendableMessage(userInfo)
        Task {
            let task = await BackgroundWork.begin("Pingu watch queued request")
            var result = await handle(request.value)
            result[WatchLink.kind] = WatchLink.Kind.result.rawValue
            result[WatchLink.requestID] = request.value[WatchLink.requestID] as? String ?? ""
            result[WatchLink.data] = nil
            session.transferUserInfo(result)
            await BackgroundWork.end(task)
        }
    }

    // external: WatchConnectivity deletes the received file when this returns, so it's read first.
    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let metadata = SendableMessage(file.metadata ?? [:])
        let requestID = metadata.value[WatchLink.requestID] as? String ?? ""
        let data = try? Data(contentsOf: file.fileURL)
        Task {
            let task = await BackgroundWork.begin("Pingu watch voice note")
            var thread: String?
            var newThread = false
            if let note = VoiceChunks.note(from: metadata.value, data: data) {
                newThread = note.bot != nil
                thread = await Self.voiceInbox.post(note) { await Self.postVoice($0) }
            }
            var result: [String: Any] = [WatchLink.kind: WatchLink.Kind.result.rawValue, WatchLink.requestID: requestID]
            if let thread {
                result.merge(VoiceRelay.sent(thread, newThread: newThread)) { _, new in new }
            } else {
                result[WatchLink.ok] = false
                result[WatchLink.error] = "the server didn't take it"
            }
            session.transferUserInfo(result)
            await BackgroundWork.end(task)
        }
    }

    private static let sentVoiceKey = "PinguWatchVoiceSent"

    private static let voiceInbox = VoiceInbox(
        pieces: VoicePieces(root: FileManager.default.temporaryDirectory.appendingPathComponent("watch-voice-pieces", isDirectory: true)),
        recent: UserDefaults.standard.data(forKey: sentVoiceKey).flatMap { try? JSONDecoder().decode(RecentVoiceRequests.self, from: $0) }
            ?? RecentVoiceRequests(),
        saveRecent: { recent in
            if let data = try? JSONEncoder().encode(recent) { UserDefaults.standard.set(data, forKey: sentVoiceKey) }
        })

    private static func postVoice(_ note: WatchVoiceNote) async -> String? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("watch-voice-\(UUID().uuidString).m4a")
        guard (try? note.data.write(to: file)) != nil else { return nil }
        let voice = VoicePayload(durationSec: note.durationSec, levels: Array(note.levels.prefix(120)), diag: note.diag)
        let attachment = PendingAttachment(name: "voice-note.m4a", mime: "audio/mp4", data: note.data, voice: voice, localFile: file)
        let thread: String?
        if let bot = note.bot {
            thread = await AppStore.shared.createThread(bot: bot, text: "", model: nil, effort: nil, attachments: [attachment], select: false)?.id
        } else {
            thread = await AppStore.shared.send(text: "", attachments: [attachment], to: note.threadID) ? note.threadID : nil
        }
        if thread == nil { try? FileManager.default.removeItem(at: file) }
        return thread
    }

    #if DEBUG
    static func debugRequest(_ message: [String: Any]) async -> [String: Any] {
        await shared.handle(message)
    }
    #endif
}

/// Notification buttons on a question push (the iPhone's own, or the watch's mirrored ones when iOS hands them to the
/// phone). Each finishes inside a background task, so it completes while the app stays suspended.
enum PhoneQuestionActions {
    @MainActor
    static func perform(_ action: QuestionNotification.Action) async {
        let task = BackgroundWork.beginNow("Pingu notification action")
        defer { BackgroundWork.endNow(task) }
        do {
            switch action {
            case .answer(let threadID, let qid, let index, let label):
                // `label` is the button's text from this push's own `q`; the server's option must still say it.
                _ = try await PhoneAPI.answer(threadID: threadID, qid: qid, option: index, label: label)
            case .snooze(let threadID, let qid):
                try await PhoneAPI.snooze(threadID: threadID, qid: qid, until: QuestionNotification.snoozeUntil())
            case .close(let threadID, let qid):
                _ = try await PhoneAPI.close(threadID: threadID, qid: qid)
            case .reply(let threadID, let qid, let text):
                let sent = try await PhoneAPI.reply(threadID: threadID, qid: qid, text: text)
                if !sent {
                    Notifier.shared.postActionFailure(action, message: "Your reply didn't send. Open the thread to try again.")
                }
            }
        } catch {
            Notifier.shared.postActionFailure(action, message: await PhoneAPI.describe(error))
        }
    }
}

/// The relay's and notification actions' HTTP calls. Answers and snoozes go through the app's own `APIClient`; the
/// two reads the watch needs as raw JSON (`GET /api/watch`, a thread) go through `call`.
enum PhoneAPI {
    private static func client() async -> APIClient { await MainActor.run { AppStore.shared.api } }

    /// The server's option no longer says what the tapped button said.
    struct OptionsChanged: LocalizedError {
        var errorDescription: String? { QuestionNotification.optionsChangedMessage }
    }

    /// An option by index, posted only if the newest card with this id still has `label` at that index (a stale
    /// notification or watch card could otherwise answer with a different option). True when the question was already
    /// answered (409), which counts as done.
    static func answer(threadID: String, qid: String, option: Int, label: String, text: String? = nil) async throws -> Bool {
        var card = try await newestCard(threadID: threadID, qid: qid, limit: 30)
        if card == nil { card = try await newestCard(threadID: threadID, qid: qid, limit: nil) }
        guard let card else { throw APIError(status: 404, message: "") }
        guard let current = card.option(at: option)?.text, QuestionNotification.label(label, matches: current) else { throw OptionsChanged() }
        let api = await client()
        do {
            _ = try await api.answerQuestion(threadID: threadID, qid: qid, option: option, text: text)
            return false
        } catch let error as APIError where error.status == 409 {
            return true
        }
    }

    private static func newestCard(threadID: String, qid: String, limit: Int?) async throws -> WatchQuestion? {
        let data = try await call("GET", WatchAPI.threadPath(threadID, limit: limit))
        let detail = try JSONDecoder().decode(WatchServerThreadDetail.self, from: data)
        let card = detail.messages.reversed().lazy.compactMap { message in message.meta?.questions?.last { question in question.id == qid } }.first
        if card == nil, limit != nil, detail.hasMore != true { throw APIError(status: 404, message: "") }
        return card
    }

    /// The typed text as the answer. True when the question was already answered (409), which counts as done.
    static func answer(threadID: String, qid: String, text: String) async throws -> Bool {
        let api = await client()
        do {
            _ = try await api.answerQuestion(threadID: threadID, qid: qid, text: text)
            return false
        } catch let error as APIError where error.status == 409 {
            return true
        }
    }

    /// "Reply…" on a question push: the text answers the question; if the question is gone (404) or already answered
    /// (409), it goes to the thread as a normal message. False when that message didn't send.
    static func reply(threadID: String, qid: String, text: String) async throws -> Bool {
        let api = await client()
        do {
            _ = try await api.answerQuestion(threadID: threadID, qid: qid, text: text)
            return true
        } catch let error as APIError where error.status == 404 || error.status == 409 {
            return await AppStore.shared.send(text: text, attachments: [], to: threadID)
        }
    }

    static func snooze(threadID: String, qid: String, until: Date?) async throws {
        _ = try await client().snoozeQuestion(threadID: threadID, qid: qid, until: until)
    }

    static func close(threadID: String, qid: String) async throws -> Bool {
        let api = await client()
        do {
            _ = try await api.closeQuestion(threadID: threadID, qid: qid)
            return false
        } catch let error as APIError where error.status == 409 {
            return true
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = ["Accept": "application/json"]
        return URLSession(configuration: config)
    }()

    /// `path` is already percent-encoded (`WatchAPI`'s paths are).
    @discardableResult
    static func call(_ method: String, _ path: String, body: Data? = nil) async throws -> Data {
        let base = await MainActor.run { AppStore.shared.serverURLString }
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard let url = URL(string: root + path) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            throw APIError(status: http.statusCode, message: object?["error"] as? String ?? "")
        }
        return data
    }

    static func describe(_ error: Error) async -> String {
        if let api = error as? APIError, api.status == 404 { return "That question isn't there any more." }
        if error is OptionsChanged { return QuestionNotification.optionsChangedMessage }
        let wrapped = SendableError(error)
        return await MainActor.run { AppStore.describe(wrapped.value) }
    }
}

/// Keeps the app running while a request from the watch or a notification button finishes.
enum BackgroundWork {
    /// Holds the task id so its expiry handler, created before the id exists, can end it, and so it's ended once.
    /// Only touched on the main actor.
    final class Ticket: @unchecked Sendable {
        fileprivate var id = UIBackgroundTaskIdentifier.invalid
    }

    @MainActor
    static func beginNow(_ name: String) -> Ticket {
        let ticket = Ticket()
        ticket.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            // Expiry handlers run on the main thread.
            MainActor.assumeIsolated { endNow(ticket) }
        }
        return ticket
    }

    @MainActor
    static func endNow(_ ticket: Ticket) {
        guard ticket.id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(ticket.id)
        ticket.id = .invalid
    }

    static func begin(_ name: String) async -> Ticket { await MainActor.run { beginNow(name) } }
    static func end(_ ticket: Ticket) async { await MainActor.run { endNow(ticket) } }
}

private struct SendableError: @unchecked Sendable {
    let value: Error
    init(_ value: Error) { self.value = value }
}

private struct SendableMessage: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}

private struct SendableReply: @unchecked Sendable {
    let value: ([String: Any]) -> Void
    init(_ value: @escaping ([String: Any]) -> Void) { self.value = value }
}
