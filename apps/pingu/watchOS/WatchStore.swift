import Foundation
import Observation
@preconcurrency import WatchConnectivity

@MainActor
@Observable
final class WatchStore {
    static let shared = WatchStore()

    enum CardStatus: Equatable {
        case sending(String)
        case answered(String)
        /// The iPhone wasn't reachable: the answer goes when it is.
        case queued(String)
        case snoozed
        case closed
        case failed(String)
    }

    private enum CardAction {
        case answer(String)
        case snooze
        case close

        var label: String {
            switch self {
            case .answer(let label): label
            case .snooze: "Not now"
            case .close: "Close"
            }
        }

        func done(already: Bool) -> CardStatus {
            switch self {
            case .answer(let label): .answered(already ? "Already answered" : label)
            case .snooze: .snoozed
            case .close: already ? .answered("Already answered") : .closed
            }
        }
    }

    private(set) var summary: WatchSummary?
    private(set) var updatedAt: Date?
    private(set) var phoneReachable = true
    /// Decides when to fetch, and what the pages show while there is no summary.
    private(set) var load = InboxLoad()
    private(set) var companionInstalled = true
    private(set) var summaryError: String?
    private(set) var threads: [String: WatchThread] = [:]
    private(set) var threadErrors: [String: String] = [:]
    /// Optimistic card states by `threadId|qid`, until the next fetch brings the server's.
    private(set) var cards: [String: CardStatus] = [:]
    /// A short line for the thread screen: "Sent", "Voice note sent", or why it wasn't.
    var notice: String?
    /// The page the app shows under any open thread. Opens on the Chief of Staff's.
    var page: WatchPage = .cos {
        didSet { if oldValue == .newChat, page != .newChat { newChat.leave() } }
    }
    var path: [String] = [] {
        didSet { if !path.isEmpty { newChatCovered() } }
    }
    /// A question card the open thread scrolls to (set when a question notification opens the thread).
    var scrollTarget: String?
    let voice = WatchVoiceRecorder()
    private(set) var newChat = NewChatFlow()

    @ObservationIgnored private let link: PhoneLink
    @ObservationIgnored private let delivery: VoiceDelivery
    @ObservationIgnored private var lastSummaryRequest: Date?
    @ObservationIgnored private var pending: [String: String] = [:]
    @ObservationIgnored private var pendingActions: [String: CardAction] = [:]
    @ObservationIgnored private var linkStartPending = false

    private static let minimumInterval: TimeInterval = 30
    private static var snapshotURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("watch-summary.json")
    }

    private struct Snapshot: Codable {
        var summary: WatchSummary
        var updatedAt: Date
    }

    init() {
        let link = PhoneLink()
        self.link = link
        delivery = VoiceDelivery(outbox: VoiceOutbox(root: VoiceOutbox.standard), link: link)
        if let data = try? Data(contentsOf: Self.snapshotURL), let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            summary = snapshot.summary
            updatedAt = snapshot.updatedAt
        }
    }

    func activate() {
        link.store = self
        delivery.onStatus = { [weak self] status, entry in self?.show(status, for: entry) }
        link.activate()
    }

    // MARK: Summary

    /// Set when the app goes to the background, so only a real return (not a wrist raise from the dimmed screen)
    /// fetches again.
    @ObservationIgnored var leftForBackground = false
    var hasRequestedSummary: Bool { lastSummaryRequest != nil }

    /// scenePhase → active after the background, or the first time. Skipped within 30 s of the last fetch, unless a
    /// fetch is still owed.
    func refreshIfStale() {
        if !load.isOwed, let last = lastSummaryRequest, Date().timeIntervalSince(last) < Self.minimumInterval { return }
        Task { await refresh() }
    }

    /// Pull to refresh, and the first fetch. When the session isn't up or the iPhone is away, the fetch is owed and
    /// runs when both are ready.
    func refresh() async {
        lastSummaryRequest = Date()
        if link.isActivated { load.sync(reachable: link.isReachable) }
        let fetchNow = load.request()
        if load.isActivated { phoneReachable = load.isReachable }
        if fetchNow { await fetchSummary() }
    }

    /// Whether the pages have nothing to show yet, and why. Nil once there is a summary.
    var emptyState: InboxEmptyState? {
        summary == nil ? load.emptyState(companionInstalled: companionInstalled, error: summaryError) : nil
    }

    private func fetchSummary() async {
        // The 30 s gate counts from the last fetch, including ones the session started.
        lastSummaryRequest = Date()
        do {
            let reply = try await link.request([WatchLink.kind: WatchLink.Kind.summary.rawValue])
            guard let data = reply[WatchLink.data] as? Data else { throw LinkError(reply) }
            let fresh = try JSONDecoder().decode(WatchSummary.self, from: data)
            summary = fresh
            updatedAt = Date()
            summaryError = nil
            // The server's state replaces the optimistic one for questions it now knows about, except answers still
            // on their way (queued for the iPhone, or sending): the server can't know those yet.
            let known = Set(fresh.threads.flatMap { thread in (thread.questions ?? []).map { "\(thread.id)|\($0.id)" } }
                            + (fresh.questions ?? []).map(\.id))
            cards = cards.filter { key, status in
                switch status {
                case .queued, .sending: return true
                default: return !known.contains(key)
                }
            }
            // The same buttons a forwarded question push gets on the iPhone, so the wrist can show them too.
            QuestionCategories.register((fresh.questions?.map(\.question) ?? fresh.threads.flatMap { $0.questions ?? [] }).filter(\.isOpen))
            if let snapshot = try? JSONEncoder().encode(Snapshot(summary: fresh, updatedAt: Date())) {
                try? snapshot.write(to: Self.snapshotURL, options: .atomic)
            }
            load.fetchSucceeded()
        } catch {
            phoneReachable = link.isReachable
            load.fetchFailed(unreachable: (error as? WCError)?.code == .notReachable, reachable: phoneReachable)
            summaryError = Self.describe(error)
        }
    }

    func row(_ id: String) -> WatchThreadSummary? { summary?.row(id) }

    var needsYouRows: [WatchThreadSummary] { summary?.needsYouRows ?? [] }
    var cosRestRows: [WatchThreadSummary] { summary?.cosRestRows ?? [] }

    /// The Questions page: open cards in the server's order. One answered or put off here drops off once the iPhone
    /// confirms; sending, queued and failed ones stay with their status.
    var questionItems: [WatchQuestionItem] {
        (summary?.questionItems ?? []).filter { item in
            // A thread fetched since the summary knows better.
            let question = threads[item.threadID]?.questions.first { $0.id == item.question.id } ?? item.question
            guard question.isOpen else { return false }
            switch cardStatus(thread: item.threadID, question: question) {
            case .answered, .snoozed, .closed: return false
            default: return true
            }
        }
    }

    /// A tapped notification, and the debug script's `notify:`: the thread on top of the page it belongs to (see
    /// `WatchPage.forNotification`), scrolled to the question when the push carried one.
    func open(fromNotification threadID: String, questionID: String?) {
        page = WatchPage.forNotification(questionID: questionID)
        path = [threadID]
        scrollTarget = questionID
    }

    // MARK: Thread

    func loadThread(_ id: String) async {
        // A notification tap can cold-launch the app straight into a thread: until the session is up it can't tell
        // whether the iPhone is reachable (straight away once it is; gives up after 5 s).
        await link.waitForActivation()
        guard link.isReachable else {
            phoneReachable = false
            threadErrors[id] = "iPhone not reachable"
            return
        }
        do {
            let reply = try await link.request([WatchLink.kind: WatchLink.Kind.thread.rawValue, WatchLink.threadID: id])
            guard let data = reply[WatchLink.data] as? Data else { throw LinkError(reply) }
            let thread = try JSONDecoder().decode(WatchThread.self, from: data)
            threads[id] = thread
            threadErrors[id] = nil
            for question in thread.questions where question.isAnswered { cards["\(id)|\(question.id)"] = nil }
        } catch {
            threadErrors[id] = Self.describe(error)
        }
    }

    func questions(in threadID: String) -> [WatchQuestion] {
        let listed = row(threadID)?.questions ?? (summary?.questionItems ?? []).filter { $0.threadID == threadID }.map(\.question)
        guard let fetched = threads[threadID]?.questions else { return listed }
        let have = Set(fetched.map(\.id))
        return listed.filter { $0.isOpen && !have.contains($0.id) } + fetched
    }

    func cardStatus(thread threadID: String, question: WatchQuestion) -> CardStatus? {
        if let status = cards["\(threadID)|\(question.id)"] { return status }
        if question.isAnswered { return .answered(question.answer ?? "Answered") }
        if question.isClosed { return .closed }
        return nil
    }

    // MARK: Actions

    func answer(thread threadID: String, question: WatchQuestion, option: WatchQuestionOption, note: String? = nil) {
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var message: [String: Any] = [WatchLink.kind: WatchLink.Kind.answer.rawValue, WatchLink.threadID: threadID,
                                      WatchLink.qid: question.id, WatchLink.index: option.index, WatchLink.label: option.text]
        if !note.isEmpty { message[WatchLink.text] = note }
        send(message, card: ("\(threadID)|\(question.id)", .answer(note.isEmpty ? option.text : "\(option.text) — \(note)")))
    }

    func answer(thread threadID: String, question: WatchQuestion, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let message: [String: Any] = [WatchLink.kind: WatchLink.Kind.answer.rawValue, WatchLink.threadID: threadID,
                                      WatchLink.qid: question.id, WatchLink.text: text]
        send(message, card: ("\(threadID)|\(question.id)", .answer(text)))
    }

    func snooze(thread threadID: String, question: WatchQuestion) {
        let message: [String: Any] = [WatchLink.kind: WatchLink.Kind.snooze.rawValue, WatchLink.threadID: threadID,
                                      WatchLink.qid: question.id, WatchLink.until: QuestionNotification.snoozeUntil().timeIntervalSince1970]
        send(message, card: ("\(threadID)|\(question.id)", .snooze))
    }

    func close(thread threadID: String, question: WatchQuestion) {
        let message: [String: Any] = [WatchLink.kind: WatchLink.Kind.close.rawValue, WatchLink.threadID: threadID, WatchLink.qid: question.id]
        send(message, card: ("\(threadID)|\(question.id)", .close))
    }

    func reply(thread threadID: String, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        notice = "Sending…"
        send([WatchLink.kind: WatchLink.Kind.reply.rawValue, WatchLink.threadID: threadID, WatchLink.text: text], card: nil)
    }

    func sendVoice(thread threadID: String, file: URL, duration: Double, levels: [Double], diag: String?) {
        notice = "Sending voice note…"
        awake { [delivery] in await delivery.send(file: file, threadID: threadID, duration: duration, levels: levels, diag: diag) }
    }


    func recordNewChat() {
        guard newChat.record() else { return }
        Task { await voice.start() }
    }

    func cancelNewChat() {
        voice.discard()
        newChat.cancel()
    }

    func sendNewChat() {
        guard let note = voice.finish() else {
            newChat.nothingRecorded()
            return
        }
        let requestID = UUID().uuidString
        newChat.send(requestID: requestID)
        awake { [delivery] in
            await delivery.send(file: note.file, threadID: "", duration: note.duration, levels: note.levels, diag: note.diag,
                                bot: WatchPage.chiefOfStaff, requestID: requestID)
        }
    }

    private func newChatCovered() {
        guard newChat.stage == .recording else {
            newChat.leave()
            return
        }
        switch voice.phase {
        case .recording, .finished: sendNewChat()
        case .idle, .starting, .ready, .failed: cancelNewChat()
        }
    }

    func newChatRecorderIdle() {
        if newChat.stage == .recording { newChat.cancel() }
    }

    func resetNewChat() { newChat.reset() }

    func openLink(_ url: URL) {
        guard let request = NewChatLink.parse(url) else { return }
        linkStartPending = false
        let hasTake: Bool
        switch voice.phase {
        case .recording, .finished: hasTake = true
        case .idle, .starting, .ready, .failed: hasTake = false
        }
        let plan = NewChatLink.plan(request, newChatRecording: newChat.stage == .recording, recorderHasTake: hasTake,
                                    threadOpen: !path.isEmpty)
        guard case .newChat(let closeThread, let start) = plan else { return }
        if closeThread {
            scrollTarget = nil
            path = []
        }
        page = .newChat
        switch start {
        case .none: return
        case .fresh: guard newChat.record() else { return }
        case .resume: break
        }
        Task {
            await voice.start()
            linkStartPending = newChat.stage == .recording && linkStartsWhenInFront
        }
    }

    func linkSceneActive() {
        guard linkStartPending else { return }
        linkStartPending = false
        guard newChat.stage == .recording, linkStartsWhenInFront else { return }
        Task { await voice.start() }
    }

    private var linkStartsWhenInFront: Bool {
        NewChatLink.startsWhenInFront(recorderReady: voice.phase == .ready, micJustAllowed: voice.micJustAllowed)
    }

    func openNewChat() {
        guard let threadID = newChat.threadID else { return }
        newChat.reset()
        path = [threadID]
    }

    #if DEBUG
    func setNewChat(_ flow: NewChatFlow) { newChat = flow }
    #endif

    func flushVoiceOutbox() {
        guard link.isActivated else { return }
        awake { [delivery] in await delivery.flush() }
    }

    // external: once the audio session ends, watchOS suspends the app at wrist-down unless an expiring activity holds
    // a thread for the work; it may take the time back first, and then the note waits in the outbox.
    // https://developer.apple.com/documentation/foundation/processinfo/performexpiringactivity(withreason:using:)
    private func awake(_ work: @escaping @MainActor () async -> Void) {
        let done = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Pingu voice note") { expired in
            // external: the block is called again with `expired` when the time is up, or straight away if there's none.
            if expired { done.signal() } else { done.wait() }
        }
        Task { @MainActor in
            await work()
            done.signal()
        }
    }

    private func show(_ status: VoiceDelivery.Status, for entry: VoiceOutbox.Entry) {
        if entry.bot != nil {
            if case .waitingForPhone = status { phoneReachable = link.isReachable }
            newChat.update(status, requestID: entry.requestID)
            if case .sent = status { Task { await fetchSummary() } }
            return
        }
        switch status {
        case .sending: notice = "Sending voice note…"
        case .sent: notice = "Voice note sent"
        case .waitingForPhone:
            phoneReachable = link.isReachable
            notice = "iPhone not reachable. The note will send when it's back."
        case .checking: notice = "Didn't hear back from iPhone, checking again"
        case .unconfirmed: notice = "Didn't hear back from iPhone. Checking again later."
        case .retrying(let why): notice = "Couldn't send yet: \(why). Will try again."
        case .failed(let why): notice = "Couldn't send the voice note: \(why)"
        }
    }

    /// A button tapped on a notification, when watchOS hands it to the watch app rather than the iPhone.
    func perform(_ action: QuestionNotification.Action) async {
        switch action {
        case .answer(let threadID, let qid, let index, let label):
            await sendNow([WatchLink.kind: WatchLink.Kind.answer.rawValue, WatchLink.threadID: threadID, WatchLink.qid: qid,
                           WatchLink.index: index, WatchLink.label: label], card: ("\(threadID)|\(qid)", .answer(label)))
        case .snooze(let threadID, let qid):
            await sendNow([WatchLink.kind: WatchLink.Kind.snooze.rawValue, WatchLink.threadID: threadID, WatchLink.qid: qid,
                           WatchLink.until: QuestionNotification.snoozeUntil().timeIntervalSince1970], card: ("\(threadID)|\(qid)", .snooze))
        case .close(let threadID, let qid):
            await sendNow([WatchLink.kind: WatchLink.Kind.close.rawValue, WatchLink.threadID: threadID, WatchLink.qid: qid],
                          card: ("\(threadID)|\(qid)", .close))
        case .reply(let threadID, let qid, let text):
            // The text answers the question; the phone sends it as a normal message if the question is gone or answered.
            await sendNow([WatchLink.kind: WatchLink.Kind.answer.rawValue, WatchLink.threadID: threadID, WatchLink.qid: qid,
                           WatchLink.text: text, WatchLink.fallback: true], card: nil)
        }
    }

    private func send(_ message: [String: Any], card: (key: String, action: CardAction)?) {
        let box = LinkMessage(message)
        Task { await sendNow(box.value, card: card) }
    }

    /// Sends straight away when the iPhone is reachable (its reply confirms), otherwise queues it. A card's label is
    /// the answer's; none means Not now, which shows as sending or queued too until the iPhone confirms it.
    private func sendNow(_ message: [String: Any], card: (key: String, action: CardAction)?) async {
        if let card { cards[card.key] = .sending(card.action.label) }
        // A notification button can cold-launch the app: until the session is up, it can neither send nor queue.
        await link.waitForActivation()
        guard link.isReachable else {
            queue(message, card: card)
            return
        }
        do {
            let reply = try await link.request(message)
            guard reply[WatchLink.ok] as? Bool == true else { throw LinkError(reply) }
            if let card {
                cards[card.key] = card.action.done(already: reply[WatchLink.already] as? Bool == true)
            } else {
                notice = "Sent"
            }
        } catch let error as WCError where error.code == .notReachable {
            queue(message, card: card)
        } catch {
            if let card { cards[card.key] = .failed(Self.describe(error)) } else { notice = Self.describe(error) }
        }
    }

    private func queue(_ message: [String: Any], card: (key: String, action: CardAction)?) {
        phoneReachable = false
        let requestID = UUID().uuidString
        var queued = message
        queued[WatchLink.requestID] = requestID
        pending[requestID] = card?.key ?? "reply"
        if let card { pendingActions[requestID] = card.action }
        link.transferUserInfo(queued)
        if let card { cards[card.key] = .queued(card.action.label) } else { notice = "Queued for your iPhone" }
    }

    // MARK: From the phone

    fileprivate func linkActivated() {
        let reachable = link.isReachable
        phoneReachable = reachable
        companionInstalled = link.isCompanionAppInstalled
        if load.activated(reachable: reachable) { Task { await fetchSummary() } }
        awake { [delivery] in await delivery.flush() }
    }

    /// Reads the session's own view now rather than the callback's, in case callbacks land out of order.
    fileprivate func reachabilityChanged() {
        let reachable = link.isReachable
        phoneReachable = reachable
        if load.reachabilityChanged(reachable, hasSummary: summary != nil) { Task { await fetchSummary() } }
        if reachable { awake { [delivery] in await delivery.flush() } }
    }

    fileprivate func received(result: [String: Any]) {
        guard let requestID = result[WatchLink.requestID] as? String else { return }
        let ok = result[WatchLink.ok] as? Bool == true
        if delivery.handleResult(requestID: requestID, ok: ok, error: result[WatchLink.error] as? String,
                                 threadID: result[WatchLink.threadID] as? String) { return }
        guard let key = pending.removeValue(forKey: requestID) else { return }
        let action = pendingActions.removeValue(forKey: requestID)
        let error = result[WatchLink.error] as? String ?? "Didn't go through"
        switch key {
        case "reply": notice = ok ? "Sent" : error
        default:
            guard let status = cards[key] else { return }
            if !ok {
                cards[key] = .failed(error)
            } else if case .queued = status, let action {
                cards[key] = action.done(already: result[WatchLink.already] as? Bool == true)
            }
        }
    }

    fileprivate func fileTransferFailed(requestID: String?, error: Error) {
        guard let requestID, delivery.isWaiting(requestID) else { return }
        notice = "Voice note didn't reach your iPhone yet (\(Self.describe(error))). It will go again."
    }

    static func describe(_ error: Error) -> String {
        if let link = error as? LinkError { return link.message }
        if let wc = error as? WCError {
            switch wc.code {
            case .notReachable: return "iPhone not reachable"
            case .messageReplyTimedOut: return "iPhone didn't answer in time"
            default: break
            }
        }
        return error.localizedDescription
    }
}

/// A reply from the phone that said no.
struct LinkError: LocalizedError {
    let message: String
    init(_ reply: [String: Any]) { message = reply[WatchLink.error] as? String ?? "iPhone couldn't do that" }
    var errorDescription: String? { message }
}

private struct LinkMessage: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}

/// The WatchConnectivity session on the watch. Callbacks arrive on a background queue and hop to the store.
final class PhoneLink: NSObject, WCSessionDelegate, @unchecked Sendable {
    @MainActor weak var store: WatchStore?

    private var session: WCSession { WCSession.default }
    var isActivated: Bool { session.activationState == .activated }
    var isReachable: Bool { isActivated && session.isReachable }
    /// Whether the iPhone app is installed. Only meaningful once the session has activated.
    var isCompanionAppInstalled: Bool { session.isCompanionAppInstalled }

    func activate() {
        session.delegate = self
        session.activate()
    }

    /// One request with its reply. WatchConnectivity wakes the iPhone app in the background to answer.
    func request(_ message: [String: Any]) async throws -> [String: Any] {
        let box = LinkMessage(message)
        return try await withCheckedThrowingContinuation { continuation in
            session.sendMessage(box.value, replyHandler: { reply in
                continuation.resume(returning: reply)
            }, errorHandler: { error in
                continuation.resume(throwing: error)
            })
        }
    }

    func transferUserInfo(_ message: [String: Any]) { session.transferUserInfo(message) }

    func transferFile(_ file: URL, metadata: [String: Any]) { session.transferFile(file, metadata: metadata) }

    private let lock = NSLock()
    private var activationFinished = false
    private var activationWaiters: [CheckedContinuation<Void, Never>] = []

    /// Returns once the session's activation has finished, with or without an error (straight away if it has).
    /// Gives up after 5 seconds if activation never calls back, so a notification action always finishes.
    func waitForActivation() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if activationFinished || session.activationState == .activated {
                lock.unlock()
                continuation.resume()
            } else {
                activationWaiters.append(continuation)
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in self?.releaseWaiters() }
            }
        }
    }

    /// Resumes everyone waiting for activation exactly once (each waiter is taken off the list under the lock).
    private func releaseWaiters() {
        lock.lock()
        let waiters = activationWaiters
        activationWaiters = []
        lock.unlock()
        waiters.forEach { $0.resume() }
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        lock.lock()
        activationFinished = true
        lock.unlock()
        releaseWaiters()
        Task { @MainActor in self.store?.linkActivated() }
    }

    /// A queued request that never reached the phone: its card shows the failure.
    func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        guard let error, let requestID = userInfoTransfer.userInfo[WatchLink.requestID] as? String else { return }
        let box = SendableFailure(error)
        Task { @MainActor in
            self.store?.received(result: [WatchLink.requestID: requestID, WatchLink.ok: false, WatchLink.error: WatchStore.describe(box.value)])
        }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.store?.reachabilityChanged() }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard WatchLink.kind(of: userInfo) == .result else { return }
        let box = LinkMessage(userInfo)
        Task { @MainActor in self.store?.received(result: box.value) }
    }

    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        guard let error else { return }
        let requestID = fileTransfer.file.metadata?[WatchLink.requestID] as? String
        let box = SendableFailure(error)
        Task { @MainActor in self.store?.fileTransferFailed(requestID: requestID, error: box.value) }
    }
}

extension PhoneLink: VoiceLink {
    func sendPiece(_ message: [String: Any]) async throws -> [String: Any] {
        let reply: [String: Any]
        do {
            reply = try await request(message)
        } catch let error as WCError where error.code == .messageReplyTimedOut || isReachable {
            // external: WatchConnectivity times the reply out while a slow server holds the last piece's, so the note
            // may well have arrived.
            throw VoiceNoReply()
        }
        guard reply[WatchLink.ok] as? Bool == true else { throw VoiceRefusal(message: LinkError(reply).message) }
        return reply
    }

    // external: WatchConnectivity keeps outstanding file transfers across relaunches, so its list is the one to check.
    func hasTransfer(for requestID: String) -> Bool {
        session.outstandingFileTransfers.contains { $0.file.metadata?[WatchLink.requestID] as? String == requestID }
    }

    func transfer(_ file: URL, metadata: [String: Any]) { transferFile(file, metadata: metadata) }

    func cancelTransfers(for requestID: String) {
        for transfer in session.outstandingFileTransfers where transfer.file.metadata?[WatchLink.requestID] as? String == requestID {
            transfer.cancel()
        }
    }
}

private struct SendableFailure: @unchecked Sendable {
    let value: Error
    init(_ value: Error) { self.value = value }
}
