import Foundation

struct VoiceRefusal: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct VoiceNoReply: Error {}

@MainActor
protocol VoiceLink: AnyObject {
    var isActivated: Bool { get }
    var isReachable: Bool { get }
    func sendPiece(_ message: [String: Any]) async throws -> [String: Any]
    func hasTransfer(for requestID: String) -> Bool
    func transfer(_ file: URL, metadata: [String: Any])
    func cancelTransfers(for requestID: String)
}

struct VoiceOutbox {
    struct Entry: Codable, Equatable {
        var requestID: String
        var threadID: String
        var durationSec: Double
        var levels: [Double]
        var diag: String?
        var createdAt: Date
        var failedAt: Date?
        var refusals: Int?
        var bot: String?
    }

    let root: URL

    static var standard: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("outbox", isDirectory: true)
    }

    func audio(_ requestID: String) -> URL { folder(requestID).appendingPathComponent("note.m4a") }

    func save(_ entry: Entry, moving file: URL) throws {
        let files = FileManager.default
        let folder = folder(entry.requestID)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try? files.removeItem(at: audio(entry.requestID))
        try files.moveItem(at: file, to: audio(entry.requestID))
        try write(entry)
    }

    func update(_ entry: Entry) { try? write(entry) }

    func entries() -> [Entry] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { entry($0.lastPathComponent) }.sorted { $0.createdAt < $1.createdAt }
    }

    func entry(_ requestID: String) -> Entry? {
        guard VoiceChunks.isSafeID(requestID), FileManager.default.fileExists(atPath: audio(requestID).path),
              let data = try? Data(contentsOf: folder(requestID).appendingPathComponent("meta.json")) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }

    func remove(_ requestID: String) {
        guard VoiceChunks.isSafeID(requestID) else { return }
        try? FileManager.default.removeItem(at: folder(requestID))
    }

    private func folder(_ requestID: String) -> URL { root.appendingPathComponent(requestID, isDirectory: true) }

    private func write(_ entry: Entry) throws {
        try JSONEncoder().encode(entry).write(to: folder(entry.requestID).appendingPathComponent("meta.json"), options: .atomic)
    }
}

// external: sendMessage wakes a suspended iPhone app and transferFile doesn't, but WatchConnectivity keeps a file
// transfer until the phone app next runs; so a note goes as messages, with a file transfer as the backstop.
// https://developer.apple.com/documentation/watchconnectivity/wcsession/sendmessage(_:replyhandler:errorhandler:)
@MainActor
final class VoiceDelivery {
    enum Status: Equatable {
        case sending
        case sent(threadID: String?)
        case waitingForPhone
        case checking
        case unconfirmed
        case retrying(String)
        case failed(String)
    }

    let outbox: VoiceOutbox
    private let link: VoiceLink
    var onStatus: ((Status, VoiceOutbox.Entry) -> Void)?
    var now: () -> Date = Date.init
    private var delivering: Set<String> = []

    static let retryAfter: TimeInterval = 30
    static let maxWait: TimeInterval = 32 * 60
    static let maxAge: TimeInterval = 7 * 86_400

    static func wait(refusals: Int) -> TimeInterval { min(maxWait, retryAfter * pow(4, Double(max(0, refusals - 1)))) }

    init(outbox: VoiceOutbox, link: VoiceLink) {
        self.outbox = outbox
        self.link = link
    }

    @discardableResult
    func send(file: URL, threadID: String, duration: Double, levels: [Double], diag: String?, bot: String? = nil,
              requestID: String = UUID().uuidString) async -> String? {
        let entry = VoiceOutbox.Entry(requestID: requestID, threadID: threadID, durationSec: duration, levels: levels,
                                      diag: diag, createdAt: now(), bot: bot)
        do {
            try outbox.save(entry, moving: file)
        } catch {
            try? FileManager.default.removeItem(at: file)
            onStatus?(.failed("the watch couldn't keep it"), entry)
            return nil
        }
        await deliver(entry.requestID)
        return entry.requestID
    }

    func flush() async {
        for requestID in outbox.entries().map(\.requestID) {
            guard let entry = outbox.entry(requestID) else { continue }
            if now().timeIntervalSince(entry.createdAt) > Self.maxAge {
                drop(entry, why: "iPhone didn't take it for a week")
                continue
            }
            if let failedAt = entry.failedAt, now().timeIntervalSince(failedAt) < Self.wait(refusals: entry.refusals ?? 0) { continue }
            await deliver(entry.requestID)
        }
    }

    func handleResult(requestID: String, ok: Bool, error: String?, threadID: String? = nil) -> Bool {
        guard let entry = outbox.entry(requestID) else { return false }
        if ok {
            outbox.remove(requestID)
            onStatus?(.sent(threadID: Self.newThread(threadID, for: entry)), entry)
        } else {
            refused(requestID, why: error ?? "iPhone couldn't send it")
        }
        return true
    }

    func isWaiting(_ requestID: String) -> Bool { outbox.entry(requestID) != nil }

    private static func newThread(_ threadID: String?, for entry: VoiceOutbox.Entry) -> String? {
        guard entry.bot != nil, let threadID, !threadID.isEmpty else { return nil }
        return threadID
    }

    private func deliver(_ id: String) async {
        guard !delivering.contains(id) else { return }
        guard let entry = outbox.entry(id) else { return }
        delivering.insert(id)
        defer { delivering.remove(id) }
        guard link.isReachable else {
            backstop(entry)
            onStatus?(.waitingForPhone, entry)
            return
        }
        guard let data = try? Data(contentsOf: outbox.audio(id)) else {
            drop(entry, why: "the recording couldn't be read")
            return
        }
        onStatus?(.sending, entry)
        let note = WatchVoiceNote(requestID: id, threadID: entry.threadID, data: data, durationSec: entry.durationSec,
                                  levels: entry.levels, diag: entry.diag, bot: entry.bot)
        do {
            let reply: [String: Any]
            do {
                reply = try await sendPieces(note)
            } catch is VoiceNoReply where link.isReachable {
                onStatus?(.checking, entry)
                reply = try await sendPieces(note)
            }
            link.cancelTransfers(for: id)
            outbox.remove(id)
            onStatus?(.sent(threadID: Self.newThread(reply[WatchLink.threadID] as? String, for: entry)), entry)
        } catch let refusal as VoiceRefusal {
            refused(id, why: refusal.message)
        } catch {
            markFailed(id)
            backstop(entry)
            onStatus?(link.isReachable ? .unconfirmed : .waitingForPhone, entry)
        }
    }

    private func sendPieces(_ note: WatchVoiceNote) async throws -> [String: Any] {
        for message in VoiceChunks.messages(for: note) {
            let reply = try await link.sendPiece(message)
            if reply[WatchLink.sent] as? Bool == true { return reply }
        }
        throw VoiceRefusal(message: "iPhone didn't confirm it")
    }

    private func markFailed(_ requestID: String) {
        guard var current = outbox.entry(requestID) else { return }
        current.failedAt = now()
        outbox.update(current)
    }

    private func refused(_ requestID: String, why: String) {
        guard var current = outbox.entry(requestID) else { return }
        current.refusals = (current.refusals ?? 0) + 1
        current.failedAt = now()
        outbox.update(current)
        onStatus?(.retrying(why), current)
    }

    private func drop(_ entry: VoiceOutbox.Entry, why: String) {
        link.cancelTransfers(for: entry.requestID)
        outbox.remove(entry.requestID)
        onStatus?(.failed(why), entry)
    }

    private func backstop(_ entry: VoiceOutbox.Entry) {
        guard link.isActivated, !link.hasTransfer(for: entry.requestID), outbox.entry(entry.requestID) != nil else { return }
        var metadata: [String: Any] = [WatchLink.kind: WatchLink.Kind.voice.rawValue, WatchLink.requestID: entry.requestID,
                                       WatchLink.threadID: entry.threadID, WatchLink.durationSec: entry.durationSec,
                                       WatchLink.levels: entry.levels]
        if let diag = entry.diag { metadata[WatchLink.diag] = diag }
        if let bot = entry.bot { metadata[WatchLink.bot] = bot }
        link.transfer(outbox.audio(entry.requestID), metadata: metadata)
    }
}
