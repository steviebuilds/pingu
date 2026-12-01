import Foundation

struct APIError: LocalizedError {
    let status: Int
    let message: String

    static let noServer = APIError(status: 0, message: "Enter your server address in Settings.")

    var errorDescription: String? {
        message.isEmpty ? "Server returned \(status)" : message
    }
}

private struct AnswerBody: Encodable {
    var option: Int?
    var text: String?
    var attachments: [AttachmentPayload]?
}

/// `POST …/questions/:qid/snooze`. `until` is always sent: JSON null brings the question back.
private struct SnoozeBody: Encodable {
    var until: Date?

    private enum CodingKeys: String, CodingKey { case until }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let until {
            try c.encode(until.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)), forKey: .until)
        } else {
            try c.encodeNil(forKey: .until)
        }
    }
}

private struct ReactionBody: Encodable {
    var emoji: String
    var remove: Bool?
}

/// The reaction answer: `{ message }`.
private struct MessageEnvelope: Decodable {
    var message: ChatMessage
}

/// The snooze answer: `{ thread }`.
private struct ThreadEnvelope: Decodable {
    var thread: ChatThread
}

private struct PresenceBody: Encodable {
    let token: String
    let state: String
}

final class APIClient: Sendable {
    let baseURL: URL
    let hasServer: Bool
    private let session: URLSession
    private let streamSession: URLSession

    init(baseURLString: String) {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        if !cleaned.isEmpty, let url = URL(string: cleaned) {
            baseURL = url
            hasServer = true
        } else {
            baseURL = URL(string: "http://server.invalid")!
            hasServer = false
        }

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = ["Accept": "application/json"]
        session = URLSession(configuration: config)

        let streamConfig = URLSessionConfiguration.default
        // Idle timeout: the server pings every 20 s, so 70 s of silence means the stream is dead.
        streamConfig.timeoutIntervalForRequest = 70
        streamConfig.timeoutIntervalForResource = 60 * 60 * 24 * 7
        streamConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        streamSession = URLSession(configuration: streamConfig)
    }

    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        comps.path = (comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path) + path
        if !query.isEmpty { comps.queryItems = query }
        return comps.url!
    }

    /// The same for a path that is already percent-encoded, which `url(_:)` would encode a second time (`%3F` → `%253F`).
    private func url(encodedPath: String) -> URL {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        let base = comps.percentEncodedPath
        comps.percentEncodedPath = (base.hasSuffix("/") ? String(base.dropLast()) : base) + encodedPath
        return comps.url!
    }

    /// `Q?1` → `Q%3F1`: a path segment with everything but letters, digits and `-._~` encoded.
    private static func segment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? value
    }

    private static func idPath(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
    }

    @discardableResult
    private func raw(_ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil, timeout: TimeInterval? = nil, encodedPath: Bool = false, using: URLSession? = nil) async throws -> Data {
        guard hasServer else { throw APIError.noServer }
        var request = URLRequest(url: encodedPath ? url(encodedPath: path) : url(path, query: query))
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await (using ?? session).data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONDecoder().decode(ServerErrorBody.self, from: data).error)
                ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw APIError(status: http.statusCode, message: message)
        }
        return data
    }

    private func request<T: Decodable>(_ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil, timeout: TimeInterval? = nil, encodedPath: Bool = false) async throws -> T {
        let data = try await raw(method, path, query: query, body: body, timeout: timeout, encodedPath: encodedPath)
        return try JSONDecoder.pingu.decode(T.self, from: data)
    }

    /// Uploads carry base64 attachments, so they get far longer than a normal request.
    private static let uploadTimeout: TimeInterval = 300

    // MARK: Endpoints

    func health() async throws -> Health { try await request("GET", "/api/health") }

    func bots() async throws -> [Bot] { try await request("GET", "/api/bots") }

    /// Changes a bot's name, emoji or photo. The server answers with the whole bot.
    func patchBot(_ id: String, _ patch: BotPatch) async throws -> Bot {
        try await request("PATCH", "/api/bots/\(Self.idPath(id))", body: patch, timeout: 60)
    }

    /// A bot's photo as the server stores it, or nil when it has none (404).
    func botAvatar(_ id: String, version: String) async throws -> Data? {
        guard hasServer else { throw APIError.noServer }
        var urlRequest = URLRequest(url: url("/api/bots/\(Self.idPath(id))/avatar", query: [URLQueryItem(name: "v", value: version)]))
        urlRequest.setValue("image/*", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 404 { return nil }
        guard (200..<300).contains(http.statusCode) else { throw APIError(status: http.statusCode, message: "") }
        return data
    }

    /// Routines in schedule order. One malformed entry is dropped rather than failing the list.
    func routines() async throws -> [Routine] {
        let items: [Lossy<Routine>] = try await request("GET", "/api/routines")
        return items.compactMap(\.value)
    }

    func models() async throws -> ModelsInfo { try await request("GET", "/api/models") }

    func threads(bot: String?, archived: String = "false", limit: Int = 100) async throws -> [ChatThread] {
        var query = [URLQueryItem(name: "archived", value: archived), URLQueryItem(name: "limit", value: String(limit))]
        if let bot { query.append(URLQueryItem(name: "bot", value: bot)) }
        return try await request("GET", "/api/threads", query: query)
    }

    /// A routine's threads, promoted or not, newest first (server 1.30.0).
    func threads(routine: String, limit: Int = 20) async throws -> [ChatThread] {
        let query = [URLQueryItem(name: "routine", value: routine), URLQueryItem(name: "archived", value: "false"),
                     URLQueryItem(name: "limit", value: String(limit))]
        return try await request("GET", "/api/threads", query: query)
    }

    func inbox() async throws -> [ChatThread] { try await request("GET", "/api/inbox") }

    func createThread(_ body: CreateThreadBody) async throws -> ChatThread {
        try await request("POST", "/api/threads", body: body, timeout: body.attachments?.isEmpty == false ? Self.uploadTimeout : nil)
    }

    func thread(_ id: String, limit: Int? = nil, before: String? = nil, through: String? = nil,
                timeout: TimeInterval? = nil, freshConnection: Bool = false) async throws -> ThreadDetail {
        let fresh = freshConnection ? URLSession(configuration: session.configuration) : nil
        defer { fresh?.finishTasksAndInvalidate() }
        var query: [URLQueryItem] = []
        if let limit {
            query.append(URLQueryItem(name: "limit", value: String(limit)))
            if let before { query.append(URLQueryItem(name: "before", value: before)) }
            if let through { query.append(URLQueryItem(name: "through", value: through)) }
        }
        #if DEBUG
        let started = Date()
        let data: Data
        do {
            data = try await raw("GET", "/api/threads/\(Self.idPath(id))", query: query, timeout: timeout, using: fresh)
        } catch {
            DebugLog.note("thread.fetch.failed", ["thread": id, "ms": Int(Date().timeIntervalSince(started) * 1000), "error": "\(error)".prefix(120).description])
            throw error
        }
        DebugLog.note("thread.fetch", ["thread": id, "query": query.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&"),
                                       "bytes": data.count, "ms": Int(Date().timeIntervalSince(started) * 1000), "fresh": freshConnection])
        return try JSONDecoder.pingu.decode(ThreadDetail.self, from: data)
        #else
        let data = try await raw("GET", "/api/threads/\(Self.idPath(id))", query: query, timeout: timeout, using: fresh)
        return try JSONDecoder.pingu.decode(ThreadDetail.self, from: data)
        #endif
    }

    func patchThread(_ id: String, _ patch: ThreadPatch) async throws -> ChatThread {
        try await request("PATCH", "/api/threads/\(Self.idPath(id))", body: patch)
    }

    func sendMessage(_ id: String, text: String, attachments: [AttachmentPayload]?) async throws -> ChatMessage {
        try await request("POST", "/api/threads/\(Self.idPath(id))/messages", body: SendMessageBody(text: text, attachments: attachments), timeout: attachments?.isEmpty == false ? Self.uploadTimeout : nil)
    }

    /// Every open question card across the threads, then the snoozed ones. 404 from a server older than 1.20.0.
    func questions() async throws -> QuestionList { try await request("GET", "/api/questions") }

    private func questionPath(_ threadID: String, _ qid: String, _ action: String) -> String {
        "/api/threads/\(Self.segment(threadID))/questions/\(Self.segment(qid))/\(action)"
    }

    func answerQuestion(threadID: String, qid: String, option: Int? = nil, text: String? = nil, attachments: [AttachmentPayload]? = nil) async throws -> ChatMessage {
        let body = AnswerBody(option: option, text: text, attachments: attachments?.isEmpty == false ? attachments : nil)
        return try await request("POST", questionPath(threadID, qid, "answer"), body: body,
                                 timeout: body.attachments == nil ? nil : Self.uploadTimeout, encodedPath: true)
    }

    /// "Not now" until a time, or back now with nil. The server answers with the thread (its `openQuestions` and `needsYou`).
    func snoozeQuestion(threadID: String, qid: String, until: Date?) async throws -> ChatThread {
        let envelope: ThreadEnvelope = try await request("POST", questionPath(threadID, qid, "snooze"), body: SnoozeBody(until: until), encodedPath: true)
        return envelope.thread
    }

    func closeQuestion(threadID: String, qid: String) async throws -> ChatThread {
        let envelope: ThreadEnvelope = try await request("POST", questionPath(threadID, qid, "close"), body: [String: String](), encodedPath: true)
        return envelope.thread
    }

    func react(threadID: String, messageID: String, emoji: String, remove: Bool) async throws -> ChatMessage {
        let path = "/api/threads/\(Self.segment(threadID))/messages/\(Self.segment(messageID))/reactions"
        let envelope: MessageEnvelope = try await request("POST", path, body: ReactionBody(emoji: emoji, remove: remove ? true : nil), encodedPath: true)
        return envelope.message
    }

    /// Downloads a file the server serves (`/api/attachments/<threadId>/<file>`) to a temporary file.
    func download(_ path: String) async throws -> URL {
        guard hasServer else { throw APIError.noServer }
        var request = URLRequest(url: url(path))
        request.timeoutInterval = 60
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let (file, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: file)
            throw APIError(status: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "")
        }
        return file
    }

    /// Asks the server to load its transcription model now, because a voice note is being recorded. Errors
    /// (including 404 from an older server) are ignored.
    func warmVoice() async {
        _ = try? await raw("POST", "/api/voice/warm")
    }

    func stop(_ id: String) async throws -> ChatThread {
        try await request("POST", "/api/threads/\(Self.idPath(id))/stop")
    }

    /// Returns the raw response so the caller can read optional fields.
    func registerDevice(_ body: DeviceRegistration) async throws -> Data {
        try await raw("POST", "/api/devices", body: body)
    }

    func unregisterDevice(token: String) async throws {
        try await raw("DELETE", "/api/devices/\(Self.idPath(token))")
    }

    func presence(token: String, state: String) async throws {
        try await raw("POST", "/api/presence", body: PresenceBody(token: token, state: state), timeout: 20)
    }

    /// The same call for app quit: blocks the calling thread for at most `timeout` seconds and ignores every failure.
    func presenceBlocking(token: String, state: String, timeout: TimeInterval) {
        guard hasServer else { return }
        var request = URLRequest(url: url("/api/presence"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.httpBody = try? JSONEncoder().encode(PresenceBody(token: token, state: state))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let semaphore = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: request) { _, _, _ in semaphore.signal() }
        task.resume()
        if semaphore.wait(timeout: .now() + timeout) == .timedOut { task.cancel() }
    }

    func deleteThread(_ id: String) async throws {
        try await raw("DELETE", "/api/threads/\(Self.idPath(id))")
    }

    // MARK: Claude logins (server 1.27.0; 404 from older servers)

    /// The Claude accounts whose login is dead or expiring soon.
    func logins() async throws -> [ClaudeLogin] {
        let list: LoginList = try await request("GET", "/api/accounts/logins")
        return list.logins
    }

    /// Starts a re-sign-in, or returns the one already running. The server waits up to 30 s for the sign-in page.
    func startLogin(_ account: String) async throws -> ClaudeLogin {
        try await request("POST", "/api/accounts/\(Self.segment(account))/login", timeout: 60, encodedPath: true)
    }

    /// Hands the server the code from the sign-in page. It answers once the CLI has finished and a test run has
    /// passed or failed: `{ fixed: true }`, or the login with a failed flow.
    func sendLoginCode(_ account: String, code: String) async throws -> ClaudeLogin {
        try await request("POST", "/api/accounts/\(Self.segment(account))/login/code", body: LoginCodeBody(code: code), timeout: 180, encodedPath: true)
    }

    func cancelLogin(_ account: String) async throws {
        try await raw("DELETE", "/api/accounts/\(Self.segment(account))/login", encodedPath: true)
    }

    // MARK: Server-sent events

    func eventStream() -> AsyncThrowingStream<SSEItem, Error> {
        guard hasServer else { return AsyncThrowingStream { $0.finish(throwing: APIError.noServer) } }
        return SSEReader.stream(url: url("/api/events"), session: streamSession)
    }
}
