import Foundation

struct WatchVoiceNote: Sendable, Equatable {
    var requestID: String
    var threadID: String
    var data: Data
    var durationSec: Double
    var levels: [Double]
    var diag: String?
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
    }

    struct Info: Codable, Sendable, Equatable {
        var threadID: String
        var durationSec: Double
        var levels: [Double]
        var diag: String?
    }

    static func piece(from message: [String: Any]) -> Piece? {
        guard let requestID = message[WatchLink.requestID] as? String, isSafeID(requestID),
              let threadID = message[WatchLink.threadID] as? String, !threadID.isEmpty,
              let index = (message[WatchLink.index] as? NSNumber)?.intValue, let count = (message[WatchLink.count] as? NSNumber)?.intValue,
              (1...maxCount).contains(count), (0..<count).contains(index),
              let data = message[WatchLink.data] as? Data, data.count <= size else { return nil }
        let info = index == 0 ? Info(threadID: threadID, durationSec: (message[WatchLink.durationSec] as? NSNumber)?.doubleValue ?? 0,
                                     levels: (message[WatchLink.levels] as? [NSNumber])?.map(\.doubleValue) ?? [],
                                     diag: message[WatchLink.diag] as? String) : nil
        return Piece(requestID: requestID, threadID: threadID, index: index, count: count, data: data, info: info)
    }

    static func note(from metadata: [String: Any], data: Data?) -> WatchVoiceNote? {
        guard let threadID = metadata[WatchLink.threadID] as? String, !threadID.isEmpty, let data, !data.isEmpty else { return nil }
        let requestID = (metadata[WatchLink.requestID] as? String).flatMap { isSafeID($0) ? $0 : nil } ?? UUID().uuidString
        return WatchVoiceNote(requestID: requestID, threadID: threadID, data: data,
                              durationSec: (metadata[WatchLink.durationSec] as? NSNumber)?.doubleValue ?? 0,
                              levels: (metadata[WatchLink.levels] as? [NSNumber])?.map(\.doubleValue) ?? [],
                              diag: metadata[WatchLink.diag] as? String)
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
                                        durationSec: info.durationSec, levels: info.levels, diag: info.diag))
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
    }

    var entries: [Entry] = []
    static let keep = 200
    static let keepFor: TimeInterval = 7 * 86_400

    func contains(_ id: String) -> Bool { entries.contains { $0.id == id } }

    mutating func insert(_ id: String, now: Date = Date()) {
        entries.removeAll { $0.id == id || now.timeIntervalSince($0.at) > Self.keepFor }
        entries.append(Entry(id: id, at: now))
        if entries.count > Self.keep { entries.removeFirst(entries.count - Self.keep) }
    }
}

actor VoiceInbox {
    typealias Post = @Sendable (WatchVoiceNote) async -> Bool

    private let pieces: VoicePieces
    private var recent: RecentVoiceRequests
    private let saveRecent: @Sendable (RecentVoiceRequests) -> Void
    private var posting: [String: Task<Bool, Never>] = [:]

    init(pieces: VoicePieces, recent: RecentVoiceRequests, saveRecent: @escaping @Sendable (RecentVoiceRequests) -> Void) {
        self.pieces = pieces
        self.recent = recent
        self.saveRecent = saveRecent
    }

    func wasPosted(_ requestID: String) -> Bool { recent.contains(requestID) }

    func add(_ piece: VoiceChunks.Piece, now: Date = Date()) throws -> VoicePieces.Outcome {
        if piece.index == 0 { pieces.sweep(now: now) }
        return try pieces.add(piece, now: now)
    }

    func post(_ note: WatchVoiceNote, using send: @escaping Post) async -> Bool {
        if recent.contains(note.requestID) { return true }
        if let running = posting[note.requestID] { return await running.value }
        let task = Task { await send(note) }
        posting[note.requestID] = task
        let sent = await task.value
        posting[note.requestID] = nil
        if sent {
            recent.insert(note.requestID)
            saveRecent(recent)
        }
        return sent
    }
}

enum VoiceRelay {
    static func reply(to message: [String: Any], inbox: VoiceInbox, send: @escaping VoiceInbox.Post) async -> [String: Any] {
        guard let piece = VoiceChunks.piece(from: message) else { return WatchLink.failure("iPhone couldn't read it") }
        if await inbox.wasPosted(piece.requestID) { return [WatchLink.ok: true, WatchLink.sent: true] }
        let outcome: VoicePieces.Outcome
        do {
            outcome = try await inbox.add(piece)
        } catch {
            return WatchLink.failure("iPhone couldn't keep it")
        }
        guard case .complete(let note) = outcome else { return [WatchLink.ok: true] }
        return await inbox.post(note, using: send) ? [WatchLink.ok: true, WatchLink.sent: true] : WatchLink.failure("the server didn't take it")
    }
}
