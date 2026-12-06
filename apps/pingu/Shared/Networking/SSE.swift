import Foundation

struct ServerEvent: Sendable {
    let name: String
    let data: Data
}

/// A server event decoded off the main actor, so the store only applies finished values.
enum PinguEvent: Sendable {
    case threadUpdated(ChatThread)
    case threadDeleted(String)
    /// `completed` is true for message.completed, false for message.created.
    case message(ChatMessage, completed: Bool)
    /// `message.deleted`: a bare NO_REPLY the server dropped.
    case messageDeleted(threadID: String, id: String)
    case delta(MessageDelta)
    /// `server.status`: the server is draining for a deploy, or is back to normal.
    case serverStatus(draining: Bool)
    /// A bot's name, emoji or photo changed (on any device).
    case botUpdated(Bot)
    /// `accounts.logins`: the whole list of dead or expiring Claude logins (server 1.27.0).
    case accountsLogins([ClaudeLogin])
    case artifactUpdated(Artifact)
    case artifactDeleted(String)
    case other

    init(_ event: ServerEvent) {
        let decoder = JSONDecoder.pingu
        switch event.name {
        case "thread.updated":
            if let thread = try? decoder.decode(ChatThread.self, from: event.data) {
                self = .threadUpdated(thread)
                return
            }
        case "thread.deleted":
            if let ref = try? decoder.decode(IDRef.self, from: event.data) {
                self = .threadDeleted(ref.id)
                return
            }
        case "message.created", "message.completed", "message.updated":
            // `message.updated` is a user message whose meta changed (a voice note's transcript landed); it carries the
            // whole message, so it is applied like a completed one: the message with that id is replaced.
            if let message = try? decoder.decode(ChatMessage.self, from: event.data) {
                self = .message(message, completed: event.name != "message.created")
                return
            }
        case "message.deleted":
            if let ref = try? decoder.decode(MessageRef.self, from: event.data) {
                self = .messageDeleted(threadID: ref.threadId, id: ref.id)
                return
            }
        case "message.delta":
            if let delta = try? decoder.decode(MessageDelta.self, from: event.data) {
                self = .delta(delta)
                return
            }
        case "server.status":
            // Lenient: any JSON object counts, and a missing or odd `draining` means not draining.
            if let object = (try? JSONSerialization.jsonObject(with: event.data)) as? [String: Any] {
                self = .serverStatus(draining: (object["draining"] as? Bool) ?? false)
                return
            }
        case "bot.updated":
            if let bot = try? decoder.decode(Bot.self, from: event.data) {
                self = .botUpdated(bot)
                return
            }
        case "artifact.updated":
            if let envelope = try? decoder.decode(ArtifactEnvelope.self, from: event.data) {
                self = .artifactUpdated(envelope.artifact)
                return
            }
        case "artifact.deleted":
            if let ref = try? decoder.decode(IDRef.self, from: event.data) {
                self = .artifactDeleted(ref.id)
                return
            }
        case "accounts.logins":
            if let list = try? decoder.decode(LoginList.self, from: event.data) {
                self = .accountsLogins(list.logins)
                return
            }
        default:
            break
        }
        self = .other
    }
}

private struct ArtifactEnvelope: Decodable {
    var artifact: Artifact
}

enum SSEItem: Sendable {
    case open
    case event(PinguEvent)
}

/// Minimal text/event-stream reader. `AsyncBytes.lines` drops the blank lines that end
/// each event, so this splits bytes itself.
enum SSEReader {
    static func stream(url: URL, session: URLSession) -> AsyncThrowingStream<SSEItem, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    var request = URLRequest(url: url)
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                    guard http.statusCode == 200 else {
                        throw APIError(status: http.statusCode, message: "Event stream returned \(http.statusCode)")
                    }
                    continuation.yield(.open)
                    var parser = SSEParser()
                    var line: [UInt8] = []
                    line.reserveCapacity(1024)
                    for try await byte in bytes {
                        if byte == 0x0A {
                            if let event = parser.feed(line) { continuation.yield(.event(PinguEvent(event))) }
                            line.removeAll(keepingCapacity: true)
                        } else if byte != 0x0D {
                            line.append(byte)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

struct SSEParser {
    private var eventName = ""
    private var dataLines: [String] = []

    mutating func feed(_ bytes: [UInt8]) -> ServerEvent? {
        if bytes.isEmpty {
            defer {
                eventName = ""
                dataLines = []
            }
            guard !dataLines.isEmpty else { return nil }
            let payload = dataLines.joined(separator: "\n")
            return ServerEvent(name: eventName.isEmpty ? "message" : eventName, data: Data(payload.utf8))
        }
        let line = String(decoding: bytes, as: UTF8.self)
        if line.hasPrefix(":") { return nil }
        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = Substring(line)
            value = ""
        }
        switch field {
        case "event": eventName = String(value)
        case "data": dataLines.append(String(value))
        default: break
        }
        return nil
    }
}
