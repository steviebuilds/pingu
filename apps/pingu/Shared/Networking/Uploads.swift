import Foundation

struct AttachmentPayload: Codable, Hashable, Sendable {
    var name: String
    var mime: String
    var dataBase64: String?
    var uploadId: String?
    var voice: VoicePayload?
    var video: VideoPayload?

    init(name: String, mime: String, dataBase64: String, voice: VoicePayload? = nil) {
        self.name = name
        self.mime = mime
        self.dataBase64 = dataBase64
        self.voice = voice
    }

    init(uploadID: String, name: String, mime: String, video: VideoPayload?) {
        self.name = name
        self.mime = mime
        uploadId = uploadID
        self.video = video
    }
}

struct VoicePayload: Codable, Hashable, Sendable {
    var durationSec: Double
    var levels: [Double]
    var diag: String? = nil
}

struct VideoPayload: Codable, Hashable, Sendable {
    var original: Bool
    var durationSec: Double?
    var width: Int?
    var height: Int?
}

struct UploadCreateBody: Codable, Hashable, Sendable {
    var name: String
    var mime: String
    var size: Int64
    var sha256: String?
}

struct UploadStatus: Codable, Hashable, Sendable {
    var id: String
    var size: Int64
    var received: Int64
    var chunkBytes: Int64?
}

struct UploadCursor: Equatable, Sendable {
    static let defaultChunkBytes: Int64 = 8 * 1024 * 1024
    static let retryBudget: TimeInterval = 120
    static let minFailures = 5

    let size: Int64
    let chunkBytes: Int64
    private(set) var received: Int64 = 0
    private(set) var failures = 0
    private(set) var failingSince: Date?

    init(size: Int64, chunkBytes: Int64? = nil) {
        self.size = max(0, size)
        let chunk = chunkBytes ?? Self.defaultChunkBytes
        self.chunkBytes = chunk > 0 ? chunk : Self.defaultChunkBytes
    }

    var isComplete: Bool { received >= size }
    var fraction: Double { size == 0 ? 1 : Double(received) / Double(size) }

    func exhausted(at now: Date) -> Bool {
        guard let failingSince, failures >= Self.minFailures else { return false }
        return now.timeIntervalSince(failingSince) >= Self.retryBudget
    }

    var next: Range<Int64>? {
        guard received < size else { return nil }
        return received..<min(size, received + chunkBytes)
    }

    var remaining: [Range<Int64>] {
        stride(from: received, to: size, by: Int(chunkBytes)).map { $0..<min(size, $0 + chunkBytes) }
    }

    mutating func sync(received serverReceived: Int64) {
        let clamped = min(max(0, serverReceived), size)
        if clamped > received { cleared() }
        received = clamped
    }

    mutating func failed(at now: Date) {
        failures += 1
        if failingSince == nil { failingSince = now }
    }

    private mutating func cleared() {
        failures = 0
        failingSince = nil
    }

    var backoff: Double { failures == 0 ? 0 : min(8, pow(2, Double(failures - 1))) }

    enum Answer: Equatable { case accepted, resume, retry, fatal }

    mutating func answer(status: Int, received serverReceived: Int64?, chunk: Range<Int64>, at now: Date) -> Answer {
        switch status {
        case 200..<300:
            received = min(max(0, serverReceived ?? chunk.upperBound), size)
            cleared()
            return .accepted
        case 409:
            if let serverReceived, min(max(0, serverReceived), size) != received {
                sync(received: serverReceived)
                return .resume
            }
            failed(at: now)
            return .retry
        case 408, 429, 500...:
            failed(at: now)
            return .retry
        default:
            return .fatal
        }
    }
}

struct UploadInterrupted: Error {
    var uploadID: String?
    var underlying: Error
}
