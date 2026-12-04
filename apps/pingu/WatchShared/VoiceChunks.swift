import Foundation

struct WatchVoiceNote: Sendable, Equatable {
    var requestID: String
    var threadID: String
    var data: Data
    var durationSec: Double
    var levels: [Double]
    var diag: String?
    var bot: String? = nil
}

enum VoiceChunks {
    // external: a WatchConnectivity message caps out near 64 KB, so a note goes as pieces well under it.
    static let size = 40_000
    static let maxCount = 40

    static func split(_ data: Data, size: Int = size) -> [Data] {
        guard !data.isEmpty else { return [Data()] }
        return stride(from: 0, to: data.count, by: size).map { offset in
            let start = data.startIndex + offset
            return data.subdata(in: start..<min(start + size, data.endIndex))
        }
    }

    static func messages(for note: WatchVoiceNote, size: Int = size) -> [[String: Any]] {
        let parts = split(note.data, size: size)
        return parts.enumerated().map { index, data in
            var message: [String: Any] = [WatchLink.kind: WatchLink.Kind.voiceChunk.rawValue, WatchLink.requestID: note.requestID,
                                          WatchLink.threadID: note.threadID, WatchLink.index: index,
                                          WatchLink.count: parts.count, WatchLink.data: data]
            if let bot = note.bot { message[WatchLink.bot] = bot }
            if index == 0 {
                message[WatchLink.durationSec] = note.durationSec
                message[WatchLink.levels] = note.levels
                if let diag = note.diag { message[WatchLink.diag] = diag }
            }
            return message
        }
    }

    struct Piece: Sendable {
        var requestID: String
        var threadID: String
        var index: Int
        var count: Int
        var data: Data
        var info: Info?
        var bot: String?
    }

    struct Info: Codable, Sendable, Equatable {
        var threadID: String
        var durationSec: Double
        var levels: [Double]
        var diag: String?
        var bot: String?
    }

    static func target(_ metadata: [String: Any]) -> (threadID: String, bot: String?)? {
        let threadID = metadata[WatchLink.threadID] as? String ?? ""
        let bot = metadata[WatchLink.bot] as? String
        if let bot { return isSafeID(bot) && threadID.isEmpty ? (threadID, bot) : nil }
        return threadID.isEmpty ? nil : (threadID, nil)
    }

    static func piece(from message: [String: Any]) -> Piece? {
        guard let requestID = message[WatchLink.requestID] as? String, isSafeID(requestID),
              let target = target(message),
              let index = (message[WatchLink.index] as? NSNumber)?.intValue, let count = (message[WatchLink.count] as? NSNumber)?.intValue,
              (1...maxCount).contains(count), (0..<count).contains(index),
              let data = message[WatchLink.data] as? Data, data.count <= size else { return nil }
        let info = index == 0 ? Info(threadID: target.threadID, durationSec: (message[WatchLink.durationSec] as? NSNumber)?.doubleValue ?? 0,
                                     levels: (message[WatchLink.levels] as? [NSNumber])?.map(\.doubleValue) ?? [],
                                     diag: message[WatchLink.diag] as? String, bot: target.bot) : nil
        return Piece(requestID: requestID, threadID: target.threadID, index: index, count: count, data: data, info: info, bot: target.bot)
    }

    static func note(from metadata: [String: Any], data: Data?) -> WatchVoiceNote? {
        guard let target = target(metadata), let data, !data.isEmpty else { return nil }
        let requestID = (metadata[WatchLink.requestID] as? String).flatMap { isSafeID($0) ? $0 : nil } ?? UUID().uuidString
        return WatchVoiceNote(requestID: requestID, threadID: target.threadID, data: data,
                              durationSec: (metadata[WatchLink.durationSec] as? NSNumber)?.doubleValue ?? 0,
                              levels: (metadata[WatchLink.levels] as? [NSNumber])?.map(\.doubleValue) ?? [],
                              diag: metadata[WatchLink.diag] as? String, bot: target.bot)
    }

    static func isSafeID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
        }
    }
}

struct VoicePieces {
    enum Outcome: Equatable {
        case waiting(have: Int, of: Int)
        case complete(WatchVoiceNote)
    }

    let root: URL
    var staleAfter: TimeInterval = 3600

    func add(_ piece: VoiceChunks.Piece, now: Date = Date()) throws -> Outcome {
        let files = FileManager.default
        let folder = root.appendingPathComponent(piece.requestID, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try piece.data.write(to: folder.appendingPathComponent("\(piece.index).part"), options: .atomic)
        if let info = piece.info { try JSONEncoder().encode(info).write(to: folder.appendingPathComponent("info.json"), options: .atomic) }
        try? files.setAttributes([.modificationDate: now], ofItemAtPath: folder.path)
        let parts = (0..<piece.count).map { folder.appendingPathComponent("\($0).part") }
        let have = parts.filter { files.fileExists(atPath: $0.path) }.count
        guard have == piece.count, let json = try? Data(contentsOf: folder.appendingPathComponent("info.json")),
              let info = try? JSONDecoder().decode(VoiceChunks.Info.self, from: json) else { return .waiting(have: have, of: piece.count) }
        var data = Data()
        for part in parts { data.append(try Data(contentsOf: part)) }
        try? files.removeItem(at: folder)
        return .complete(WatchVoiceNote(requestID: piece.requestID, threadID: info.threadID, data: data,
                                        durationSec: info.durationSec, levels: info.levels, diag: info.diag, bot: info.bot))
    }

    func sweep(now: Date = Date()) {
        let files = FileManager.default
        let folders = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders {
            let touched = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(touched) > staleAfter { try? files.removeItem(at: folder) }
        }
    }
}

struct RecentVoiceRequests: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var id: String
        var at: Date
        var threadID: String?
    }

    var entries: [Entry] = []
    static let keep = 200
    static let keepFor: TimeInterval = 7 * 86_400

    func contains(_ id: String) -> Bool { entries.contains { $0.id == id } }

    func threadID(for id: String) -> String? { entries.last { $0.id == id }?.threadID }

    mutating func insert(_ id: String, threadID: String? = nil, now: Date = Date()) {
        entries.removeAll { $0.id == id || now.timeIntervalSince($0.at) > Self.keepFor }
        entries.append(Entry(id: id, at: now, threadID: threadID))
        if entries.count > Self.keep { entries.removeFirst(entries.count - Self.keep) }
    }
}

actor VoiceInbox {
    typealias Post = @Sendable (WatchVoiceNote) async -> String?

    private let pieces: VoicePieces
    private var recent: RecentVoiceRequests
    private let saveRecent: @Sendable (RecentVoiceRequests) -> Void
    private var posting: [String: Task<String?, Never>] = [:]

    init(pieces: VoicePieces, recent: RecentVoiceRequests, saveRecent: @escaping @Sendable (RecentVoiceRequests) -> Void) {
        self.pieces = pieces
        self.recent = recent
        self.saveRecent = saveRecent
    }

    func wasPosted(_ requestID: String) -> Bool { recent.contains(requestID) }

    func postedThread(_ requestID: String, threadID: String) -> String? {
        recent.contains(requestID) ? recent.threadID(for: requestID) ?? threadID : nil
    }

    func add(_ piece: VoiceChunks.Piece, now: Date = Date()) throws -> VoicePieces.Outcome {
        if piece.index == 0 { pieces.sweep(now: now) }
        return try pieces.add(piece, now: now)
    }

    func post(_ note: WatchVoiceNote, using send: @escaping Post) async -> String? {
        if let thread = postedThread(note.requestID, threadID: note.threadID) { return thread }
        if let running = posting[note.requestID] { return await running.value }
        let task = Task { await send(note) }
        posting[note.requestID] = task
        let thread = await task.value
        posting[note.requestID] = nil
        if let thread {
            recent.insert(note.requestID, threadID: note.bot == nil ? nil : thread)
            saveRecent(recent)
        }
        return thread
    }
}

enum VoiceRelay {
    static func sent(_ threadID: String, newThread: Bool) -> [String: Any] {
        newThread && !threadID.isEmpty ? [WatchLink.ok: true, WatchLink.sent: true, WatchLink.threadID: threadID] : [WatchLink.ok: true, WatchLink.sent: true]
    }

    static func reply(to message: [String: Any], inbox: VoiceInbox, send: @escaping VoiceInbox.Post) async -> [String: Any] {
        guard let piece = VoiceChunks.piece(from: message) else { return WatchLink.failure("iPhone couldn't read it") }
        if let thread = await inbox.postedThread(piece.requestID, threadID: piece.threadID) { return sent(thread, newThread: piece.bot != nil) }
        let outcome: VoicePieces.Outcome
        do {
            outcome = try await inbox.add(piece)
        } catch {
            return WatchLink.failure("iPhone couldn't keep it")
        }
        guard case .complete(let note) = outcome else { return [WatchLink.ok: true] }
        guard let thread = await inbox.post(note, using: send) else { return WatchLink.failure("the server didn't take it") }
        return sent(thread, newThread: note.bot != nil)
    }
}
