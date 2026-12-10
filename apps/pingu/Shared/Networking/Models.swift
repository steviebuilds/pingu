import Foundation

// Objects from server/API.md. Decoding is lenient so a newer server never breaks the app.

enum ThreadStatus: String, Codable, Hashable {
    case idle, queued, running, failed, unknown

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = ThreadStatus(rawValue: raw) ?? .unknown
    }

    var isActive: Bool { self == .running || self == .queued }
}

struct Bot: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var description: String?
    var model: String?
    var effort: String?
    var emoji: String?
    var avatarVersion: String?
    /// Fast mode is on by default for this bot's new threads.
    var fast: Bool

    init(id: String, name: String, description: String? = nil, model: String? = nil, effort: String? = nil, emoji: String? = nil, avatarVersion: String? = nil, fast: Bool = false) {
        self.id = id
        self.name = name
        self.description = description
        self.model = model
        self.effort = effort
        self.emoji = emoji
        self.avatarVersion = avatarVersion
        self.fast = fast
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? id
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        effort = try? c.decodeIfPresent(String.self, forKey: .effort)
        emoji = try? c.decodeIfPresent(String.self, forKey: .emoji)
        // Absent in an older cache file or from an older server: no photo.
        avatarVersion = try? c.decodeIfPresent(String.self, forKey: .avatarVersion)
        fast = (try? c.decodeIfPresent(Bool.self, forKey: .fast)) ?? false
    }

    static let defaults: [Bot] = [
        Bot(id: PinguDefaults.chiefOfStaff, name: "Chief of Staff", model: "claude-opus-5-5", effort: "high"),
    ]
}

struct ChatThread: Codable, Identifiable, Hashable {
    var id: String
    var bot: String
    var title: String
    var model: String?
    var effort: String?
    /// Fast mode is requested for this thread's runs.
    var fast: Bool
    var status: ThreadStatus
    var unread: Bool
    var needsYou: Bool
    var archived: Bool
    var pinned: Bool
    var source: String?
    /// Set when a bot started this thread for its own thread (a child thread).
    var parentThreadId: String?
    var account: String?
    var preview: String?
    /// Questions in this thread that are open (or back from a snooze): the row's "N questions". 0 from an older server.
    var openQuestions: Int
    /// The routine (a `schedules.json` key) that started this thread; nil for every other thread and on older servers.
    var routine: String?
    var promoted: Bool
    var promotedAt: Date?
    var helpers: ThreadHelpers?
    var artifactId: String?
    var createdAt: Date
    var updatedAt: Date

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        bot = (try? c.decodeIfPresent(String.self, forKey: .bot)) ?? ""
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        effort = try? c.decodeIfPresent(String.self, forKey: .effort)
        fast = (try? c.decodeIfPresent(Bool.self, forKey: .fast)) ?? false
        status = (try? c.decodeIfPresent(ThreadStatus.self, forKey: .status)) ?? .idle
        unread = (try? c.decodeIfPresent(Bool.self, forKey: .unread)) ?? false
        needsYou = (try? c.decodeIfPresent(Bool.self, forKey: .needsYou)) ?? false
        archived = (try? c.decodeIfPresent(Bool.self, forKey: .archived)) ?? false
        pinned = (try? c.decodeIfPresent(Bool.self, forKey: .pinned)) ?? false
        source = try? c.decodeIfPresent(String.self, forKey: .source)
        parentThreadId = try? c.decodeIfPresent(String.self, forKey: .parentThreadId)
        account = try? c.decodeIfPresent(String.self, forKey: .account)
        preview = try? c.decodeIfPresent(String.self, forKey: .preview)
        openQuestions = max(0, (try? c.decodeIfPresent(Int.self, forKey: .openQuestions)) ?? 0)
        routine = try? c.decodeIfPresent(String.self, forKey: .routine)
        promoted = (try? c.decodeIfPresent(Bool.self, forKey: .promoted)) ?? false
        promotedAt = try? c.decodeIfPresent(Date.self, forKey: .promotedAt)
        helpers = try? c.decodeIfPresent(ThreadHelpers.self, forKey: .helpers)
        artifactId = try? c.decodeIfPresent(String.self, forKey: .artifactId)
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? createdAt
    }

    var isInbox: Bool { needsYou && !archived }
    var hasNews: Bool { (unread || needsYou) && !archived }
    /// A routine run that hasn't been promoted: it shows only under Routines, never in a bot's list (server 1.30.0).
    var isInRoutines: Bool { routine != nil && !promoted }
    /// In its bot's list: open and not kept in Routines.
    var isListed: Bool { !archived && !isInRoutines }
    var displayTitle: String { title.isEmpty ? "New thread" : title }
}

struct ThreadHelpers: Codable, Hashable {
    var waiting: Bool
    var items: [ThreadHelper]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        waiting = (try? c.decodeIfPresent(Bool.self, forKey: .waiting)) ?? false
        items = ((try? c.decodeIfPresent([Lossy<ThreadHelper>].self, forKey: .items)) ?? []).compactMap(\.value)
    }

    var summary: String {
        let count = items.count == 1 ? "1 helper" : "\(items.count) helpers"
        return "\(count): " + items.map { "\($0.description) \($0.state)" }.joined(separator: ", ")
    }
}

struct ThreadHelper: Codable, Hashable {
    var description: String
    var state: String

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let text = ((try? c.decodeIfPresent(String.self, forKey: .description)) ?? "")
            .split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        description = text.isEmpty ? "helper" : text
        let state = (try? c.decodeIfPresent(String.self, forKey: .state)) ?? ""
        self.state = state.isEmpty ? "running" : state
    }
}

/// Decodes to nil instead of throwing, so one bad entry doesn't fail a whole list.
struct Lossy<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

enum RoutineKind: String, Hashable {
    /// Sends `prompt` to the bot.
    case prompt
    /// Runs a model-free script that may start a thread.
    case script
    case unknown
}

/// A scheduled run (a systemd timer on the server). Read-only in the app.
struct Routine: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    /// The bot whose threads this starts.
    var bot: String
    var description: String
    var kind: RoutineKind
    /// The role file or script it follows.
    var follows: String?
    var prompt: String?
    var schedule: String
    /// Raw systemd OnCalendar.
    var onCalendar: String?
    /// Zone the schedule is in; nil means the same in every zone (hourly).
    var timeZone: String?
    var active: Bool
    var nextRun: Date?
    var lastRun: Date?
    var lastThreadId: String?
    var lastThreadAt: Date?
    /// Its unread runs still in Routines, as the server counted them (server 1.30.0). Nil from an older server, which
    /// also means it has no recent runs to list.
    var unread: Int?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? id
        bot = (try? c.decodeIfPresent(String.self, forKey: .bot)) ?? ""
        description = (try? c.decodeIfPresent(String.self, forKey: .description)) ?? ""
        kind = RoutineKind(rawValue: (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? "") ?? .unknown
        follows = try? c.decodeIfPresent(String.self, forKey: .follows)
        prompt = try? c.decodeIfPresent(String.self, forKey: .prompt)
        schedule = (try? c.decodeIfPresent(String.self, forKey: .schedule)) ?? ""
        onCalendar = try? c.decodeIfPresent(String.self, forKey: .onCalendar)
        timeZone = try? c.decodeIfPresent(String.self, forKey: .timeZone)
        active = (try? c.decodeIfPresent(Bool.self, forKey: .active)) ?? true
        nextRun = try? c.decodeIfPresent(Date.self, forKey: .nextRun)
        lastRun = try? c.decodeIfPresent(Date.self, forKey: .lastRun)
        lastThreadId = try? c.decodeIfPresent(String.self, forKey: .lastThreadId)
        lastThreadAt = try? c.decodeIfPresent(Date.self, forKey: .lastThreadAt)
        unread = try? c.decodeIfPresent(Int.self, forKey: .unread)
    }

    enum CodingKeys: String, CodingKey {
        case id, name, bot, description, kind, follows, prompt, schedule, onCalendar, timeZone, active
        case nextRun, lastRun, lastThreadId, lastThreadAt, unread
    }
}

enum MessageRole: String, Codable, Hashable {
    case user, assistant, activity, error, unknown

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = MessageRole(rawValue: raw) ?? .unknown
    }
}

struct MessageAttachmentRef: Codable, Hashable {
    var name: String
    var mime: String?
    var path: String?
    /// Where the file is served from: `/api/attachments/<threadId>/<file>`.
    var url: String?
    /// Set on a voice note: its length, waveform and transcript.
    var voice: VoiceMeta?
    var size: Int64?
    var sha256: String?
    var video: VideoMeta?
    var localFile: URL?

    private enum CodingKeys: String, CodingKey { case name, mime, path, url, voice, size, sha256, video }

    init(name: String, mime: String? = nil, path: String? = nil, url: String? = nil, voice: VoiceMeta? = nil, video: VideoMeta? = nil, localFile: URL? = nil) {
        self.name = name
        self.mime = mime
        self.path = path
        self.url = url
        self.voice = voice
        self.video = video
        self.localFile = localFile
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        mime = try? c.decodeIfPresent(String.self, forKey: .mime)
        path = try? c.decodeIfPresent(String.self, forKey: .path)
        url = try? c.decodeIfPresent(String.self, forKey: .url)
        // A malformed voice block costs the bubble, not the whole message.
        voice = try? c.decodeIfPresent(VoiceMeta.self, forKey: .voice)
        size = try? c.decodeIfPresent(Int64.self, forKey: .size)
        sha256 = try? c.decodeIfPresent(String.self, forKey: .sha256)
        video = try? c.decodeIfPresent(VideoMeta.self, forKey: .video)
    }
}

struct VideoMeta: Codable, Hashable {
    var original: Bool?
    var durationSec: Double?
    var width: Int?
    var height: Int?
    var codec: String?
    var posterUrl: String?
}

/// `meta.attachments[i].voice` on a voice note. Every field is optional so an older or newer server never breaks decoding.
struct VoiceMeta: Codable, Hashable {
    var durationSec: Double?
    /// Up to 120 values from 0 to 1: the waveform.
    var levels: [Double]?
    /// "transcribing", "done" or "failed".
    var status: String?
    var transcript: String?
    var error: String?

    init(durationSec: Double? = nil, levels: [Double]? = nil, status: String? = nil, transcript: String? = nil, error: String? = nil) {
        self.durationSec = durationSec
        self.levels = levels
        self.status = status
        self.transcript = transcript
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        durationSec = try? c.decodeIfPresent(Double.self, forKey: .durationSec)
        levels = try? c.decodeIfPresent([Double].self, forKey: .levels)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
        transcript = try? c.decodeIfPresent(String.self, forKey: .transcript)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
    }

    var isTranscribing: Bool { status == "transcribing" }
    var isFailed: Bool { status == "failed" }
    var cleanTranscript: String? {
        let text = transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }
}

/// `meta.fast` on a reply. Every field is optional so a newer server never breaks decoding.
struct FastOutcome: Codable, Hashable {
    var requested: Bool?
    /// "fast" or "standard": what the account really ran at.
    var speed: String?
    var state: String?
    var reason: String?

    init(requested: Bool? = nil, speed: String? = nil, state: String? = nil, reason: String? = nil) {
        self.requested = requested
        self.speed = speed
        self.state = state
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requested = try? c.decodeIfPresent(Bool.self, forKey: .requested)
        speed = try? c.decodeIfPresent(String.self, forKey: .speed)
        state = try? c.decodeIfPresent(String.self, forKey: .state)
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
    }

    var ranFast: Bool { speed == "fast" }

    /// "Fast unavailable: <reason>" when it was asked for and didn't happen; nil when there is nothing to say.
    var unavailableNote: String? {
        guard !ranFast, requested == true else { return nil }
        // Only when the server says it didn't run fast; "on" with no speed is nothing to report.
        guard speed == "standard" || state == "off" || !(reason ?? "").isEmpty else { return nil }
        guard let reason, !reason.isEmpty else { return "Fast unavailable" }
        return "Fast unavailable: \(Labels.fastReason(reason))"
    }
}

struct MessageMeta: Codable, Hashable {
    var tool: String?
    var model: String?
    var account: String?
    var durationMs: Double?
    var costUsd: Double?
    var source: String?
    /// Bot id that wrote this message into the thread (reports from child threads).
    var from: String?
    var childThreadId: String?
    var attachments: [MessageAttachmentRef]?
    /// What fast mode did for this reply; present when it was requested or the run came back fast.
    var fast: FastOutcome?
    /// On a drain message: how many reports it batches.
    var reports: Int?
    /// Set (to the retry count) on the message the server sends to continue a run after a restart.
    var autoContinue: Int?
    /// Set (to the continuation count) on the message the server's stall watchdog sends to continue a stopped run.
    var stallContinue: Int?
    var questions: [Question]?
    /// The reply without its question blocks (`text` holds them as fallback markdown). May be empty.
    var body: String?

    init(tool: String? = nil, model: String? = nil, durationMs: Double? = nil, account: String? = nil,
         source: String? = nil, from: String? = nil, childThreadId: String? = nil, attachments: [MessageAttachmentRef]? = nil,
         fast: FastOutcome? = nil, reports: Int? = nil, autoContinue: Int? = nil, stallContinue: Int? = nil, questions: [Question]? = nil, body: String? = nil) {
        self.questions = questions
        self.body = body
        self.reports = reports
        self.autoContinue = autoContinue
        self.stallContinue = stallContinue
        self.tool = tool
        self.model = model
        self.durationMs = durationMs
        self.account = account
        self.source = source
        self.from = from
        self.childThreadId = childThreadId
        self.attachments = attachments
        self.fast = fast
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fast = try? c.decodeIfPresent(FastOutcome.self, forKey: .fast)
        reports = try? c.decodeIfPresent(Int.self, forKey: .reports)
        autoContinue = try? c.decodeIfPresent(Int.self, forKey: .autoContinue)
        stallContinue = try? c.decodeIfPresent(Int.self, forKey: .stallContinue)
        source = try? c.decodeIfPresent(String.self, forKey: .source)
        from = try? c.decodeIfPresent(String.self, forKey: .from)
        childThreadId = try? c.decodeIfPresent(String.self, forKey: .childThreadId)
        attachments = try? c.decodeIfPresent([MessageAttachmentRef].self, forKey: .attachments)
        tool = try? c.decodeIfPresent(String.self, forKey: .tool)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        account = try? c.decodeIfPresent(String.self, forKey: .account)
        durationMs = try? c.decodeIfPresent(Double.self, forKey: .durationMs)
        costUsd = try? c.decodeIfPresent(Double.self, forKey: .costUsd)
        // One malformed question costs that card, not the message.
        let decoded = (try? c.decodeIfPresent([Lossy<Question>].self, forKey: .questions))?.compactMap(\.value)
        questions = decoded?.isEmpty == false ? decoded : nil
        body = try? c.decodeIfPresent(String.self, forKey: .body)
    }
}

enum QuestionState: String, Codable, Hashable {
    case open, answered, snoozed, closed

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = QuestionState(rawValue: raw) ?? .open
    }
}

/// One answer a question offers. `index` is the server's, in the order the bot wrote them, and is what an answer posts.
struct QuestionOption: Codable, Hashable {
    var index: Int
    var text: String
    var recommended: Bool
    /// Kept only on the recommended option: why.
    var reason: String?

    init(index: Int, text: String, recommended: Bool = false, reason: String? = nil) {
        self.index = index
        self.text = text
        self.recommended = recommended
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = (try? c.decodeIfPresent(Int.self, forKey: .index)) ?? -1
        text = try c.decode(String.self, forKey: .text)
        recommended = (try? c.decodeIfPresent(Bool.self, forKey: .recommended)) ?? false
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
    }
}

struct Question: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var context: String?
    /// ISO 8601 with an offset, or a date only (`2026-11-06`), as the bot wrote it.
    var due: String?
    var business: String?
    var options: [QuestionOption]
    var state: QuestionState
    var answer: String?
    var answeredAt: Date?
    var snoozeUntil: Date?
    var closedAt: Date?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? id
        context = (try? c.decodeIfPresent(String.self, forKey: .context)).flatMap { $0.isEmpty ? nil : $0 }
        due = try? c.decodeIfPresent(String.self, forKey: .due)
        business = (try? c.decodeIfPresent(String.self, forKey: .business)).flatMap { $0.isEmpty ? nil : $0 }
        let decoded = ((try? c.decodeIfPresent([Lossy<QuestionOption>].self, forKey: .options)) ?? []).compactMap(\.value)
        // An option without an index takes its place in the list, which is how the server numbers them.
        options = decoded.enumerated().map { position, option in
            var option = option
            if option.index < 0 { option.index = position }
            return option
        }
        state = (try? c.decodeIfPresent(QuestionState.self, forKey: .state)) ?? .open
        answer = try? c.decodeIfPresent(String.self, forKey: .answer)
        answeredAt = try? c.decodeIfPresent(Date.self, forKey: .answeredAt)
        snoozeUntil = try? c.decodeIfPresent(Date.self, forKey: .snoozeUntil)
        closedAt = try? c.decodeIfPresent(Date.self, forKey: .closedAt)
    }

    /// The recommended option first (only the first marked one counts), then the rest in the bot's order.
    var orderedOptions: [QuestionOption] {
        guard let first = options.firstIndex(where: \.recommended) else { return options }
        var rest = options
        let recommended = rest.remove(at: first)
        return [recommended] + rest.map { var option = $0; option.recommended = false; return option }
    }

    /// Snoozed until a time that has passed counts as open again, as the server's `openQuestions` does.
    func isOpen(now: Date = .now) -> Bool {
        switch state {
        case .open: true
        case .answered, .closed: false
        case .snoozed: (snoozeUntil ?? .distantPast) <= now
        }
    }

    /// `due` as a date, and whether it named a time or only a day. Nil when it doesn't parse.
    var dueDate: (date: Date, hasTime: Bool)? {
        guard let due = due?.trimmingCharacters(in: .whitespaces), !due.isEmpty else { return nil }
        if let date = try? Date(due, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return (date, true) }
        if let date = try? Date(due, strategy: .iso8601) { return (date, true) }
        let parts = due.split(separator: "-").compactMap { Int($0) }
        if due.count == 10, parts.count == 3,
           let date = Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) {
            return (date, false)
        }
        return nil
    }

    /// The business's display name for the known ids; anything else as written.
    var businessName: String? {
        guard let business, !business.isEmpty else { return nil }
        if business.count <= 3 { return business.uppercased() }
        return business.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

/// One row of `GET /api/questions`: the newest card for a question id in a thread, with its live state.
struct QuestionItem: Decodable, Hashable, Identifiable {
    var threadId: String
    var threadTitle: String
    var bot: String
    var botName: String?
    /// The message holding the newest card for this id: the thread opens at it.
    var messageId: String?
    var askedAt: Date?
    var question: Question

    var id: String { "\(threadId)/\(question.id)" }

    private enum CodingKeys: String, CodingKey { case threadId, threadTitle, bot, botName, messageId, askedAt, question }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        threadId = try c.decode(String.self, forKey: .threadId)
        question = try c.decode(Question.self, forKey: .question)
        threadTitle = (try? c.decodeIfPresent(String.self, forKey: .threadTitle)) ?? ""
        bot = (try? c.decodeIfPresent(String.self, forKey: .bot)) ?? ""
        botName = try? c.decodeIfPresent(String.self, forKey: .botName)
        messageId = try? c.decodeIfPresent(String.self, forKey: .messageId)
        askedAt = try? c.decodeIfPresent(Date.self, forKey: .askedAt)
    }
}

/// `GET /api/questions`: every open card across the threads (`open`, what the Questions row shows), then the snoozed ones.
struct QuestionList: Decodable {
    var open: Int
    var snoozed: Int
    var questions: [QuestionItem]

    init(open: Int = 0, snoozed: Int = 0, questions: [QuestionItem] = []) {
        self.open = open
        self.snoozed = snoozed
        self.questions = questions
    }

    private enum CodingKeys: String, CodingKey { case open, snoozed, questions }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // One malformed item costs that card, not the list.
        questions = ((try? c.decodeIfPresent([Lossy<QuestionItem>].self, forKey: .questions)) ?? []).compactMap(\.value)
        open = max(0, (try? c.decodeIfPresent(Int.self, forKey: .open)) ?? questions.filter { $0.question.isOpen() }.count)
        snoozed = max(0, (try? c.decodeIfPresent(Int.self, forKey: .snoozed)) ?? 0)
    }
}

enum SystemMessageKind: Hashable {
    case drain(reports: Int?)
    case schedule
    case heartbeat
    case continuation
    case watchdog
    case other

    var label: String {
        switch self {
        case .drain(let reports): reports.map { "Reports batch (\($0))" } ?? "Reports batch"
        case .schedule: "Scheduled run"
        case .heartbeat: "Heartbeat"
        case .continuation: "Continued after server restart"
        case .watchdog: "Continued after a stall"
        case .other: "Automatic message"
        }
    }

    var symbol: String {
        switch self {
        case .drain: "tray.full"
        case .schedule: "clock"
        case .heartbeat: "waveform.path.ecg"
        case .continuation: "arrow.clockwise"
        case .watchdog: "exclamationmark.arrow.circlepath"
        case .other: "gearshape"
        }
    }
}

struct MessageReaction: Codable, Hashable, Sendable {
    var emoji: String
    var count: Int
    var by: [String]

    static let owner = "steve"

    var mine: Bool { by.contains(Self.owner) }

    init(emoji: String, count: Int, by: [String]) {
        self.emoji = emoji
        self.count = count
        self.by = by
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        emoji = try c.decode(String.self, forKey: .emoji)
        by = (try? c.decodeIfPresent([String].self, forKey: .by)) ?? []
        count = max((try? c.decodeIfPresent(Int.self, forKey: .count)) ?? 0, by.count)
    }

    enum CodingKeys: String, CodingKey { case emoji, count, by }
}

struct ChatMessage: Codable, Identifiable, Hashable {
    var id: String
    var threadId: String
    var role: MessageRole
    var text: String
    var createdAt: Date
    var meta: MessageMeta?
    /// Emoji reactions, oldest emoji first. Absent or unreadable means none.
    var reactions: [MessageReaction] = []

    init(id: String, threadId: String, role: MessageRole, text: String, createdAt: Date = Date(), meta: MessageMeta? = nil) {
        self.id = id
        self.threadId = threadId
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.meta = meta
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        threadId = (try? c.decodeIfPresent(String.self, forKey: .threadId)) ?? ""
        role = (try? c.decodeIfPresent(MessageRole.self, forKey: .role)) ?? .unknown
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        meta = try? c.decodeIfPresent(MessageMeta.self, forKey: .meta)
        reactions = ((try? c.decodeIfPresent([Lossy<MessageReaction>].self, forKey: .reactions)) ?? [])
            .compactMap(\.value).filter { !$0.emoji.isEmpty && $0.count > 0 }
    }

    var takesReactions: Bool { (role == .user || role == .assistant) && !isPending }

    mutating func setOwnerReaction(_ emoji: String, on: Bool) {
        let owner = MessageReaction.owner
        if let index = reactions.firstIndex(where: { $0.emoji == emoji }) {
            guard reactions[index].mine != on else { return }
            if on {
                reactions[index].by.append(owner)
                reactions[index].count += 1
            } else {
                reactions[index].by.removeAll { $0 == owner }
                reactions[index].count -= 1
                if reactions[index].count <= 0 { reactions.remove(at: index) }
            }
        } else if on {
            reactions.append(MessageReaction(emoji: emoji, count: 1, by: [owner]))
        }
    }

    /// A bare "NO_REPLY" from the bot means "nothing to say". The server no longer stores these;
    /// old ones in the database are hidden here.
    var isBareNoReply: Bool {
        role == .assistant && text.trimmingCharacters(in: .whitespacesAndNewlines) == "NO_REPLY"
    }

    var isPending: Bool { id.hasPrefix("local_") }

    var botSender: String? {
        guard role == .user, let meta, meta.autoContinue == nil, meta.stallContinue == nil else { return nil }
        let sourceBot = meta.source.flatMap { $0.hasPrefix("bot:") ? String($0.dropFirst(4)) : nil }
        guard meta.childThreadId != nil || sourceBot != nil else { return nil }
        return meta.from ?? sourceBot ?? ""
    }

    var systemKind: SystemMessageKind? {
        guard role == .user, botSender == nil, let meta else { return nil }
        if meta.autoContinue != nil { return .continuation }
        if meta.stallContinue != nil { return .watchdog }
        switch meta.source {
        case nil, "steve", "owner": return nil
        case "drain": return .drain(reports: meta.reports ?? drainCountFromText)
        case "schedule": return .schedule
        case "heartbeat": return .heartbeat
        default: return .other
        }
    }

    var isFromOwner: Bool { role == .user && botSender == nil && systemKind == nil }

    /// N from the server's "Drain: N report(s) arrived since the last run." text, for older drain messages.
    private var drainCountFromText: Int? {
        guard text.hasPrefix("Drain: ") else { return nil }
        return Int(text.dropFirst(7).prefix(while: \.isNumber))
    }

    /// A report's text without its "Report from <Bot> (<title>):" first line, plus that title.
    var reportBody: (title: String?, text: String) {
        guard text.hasPrefix("Report from "), let newline = text.firstIndex(of: "\n") else { return (nil, text) }
        let first = text[..<newline].trimmingCharacters(in: .whitespaces)
        guard first.hasSuffix(":") else { return (nil, text) }
        var title: String?
        if let open = first.firstIndex(of: "("), let close = first.lastIndex(of: ")"), open < close {
            title = String(first[first.index(after: open)..<close])
        }
        let rest = text[newline...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (title, rest)
    }
}

struct ModelOption: Codable, Hashable, Identifiable {
    var id: String
    var label: String

    static let fallback: [ModelOption] = [
        ModelOption(id: "claude-opus-5-5", label: "Opus 5.5"),
        ModelOption(id: "claude-sonnet-5-5", label: "Sonnet 5.5"),
        ModelOption(id: "claude-haiku-5-5", label: "Haiku 5.5"),
    ]
    static let fallbackEfforts = ["low", "medium", "high", "xhigh", "max"]
}

struct ModelsInfo: Decodable {
    var models: [ModelOption]
    var efforts: [String]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        models = (try? c.decodeIfPresent([ModelOption].self, forKey: .models)) ?? []
        efforts = (try? c.decodeIfPresent([String].self, forKey: .efforts)) ?? []
    }

    enum CodingKeys: String, CodingKey { case models, efforts }
}

struct Health: Decodable, Equatable {
    var ok: Bool
    var version: String?
    var via: String?
    var user: String?
    var authorized: Bool?
    /// The server is holding new runs for a deploy. Older servers don't say; nil means not draining.
    var draining: Bool?
    var hostName: String?
    var sharing: Bool?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decodeIfPresent(Bool.self, forKey: .ok)) ?? false
        hostName = try? c.decodeIfPresent(String.self, forKey: .hostName)
        via = try? c.decodeIfPresent(String.self, forKey: .via)
        user = try? c.decodeIfPresent(String.self, forKey: .user)
        authorized = try? c.decodeIfPresent(Bool.self, forKey: .authorized)
        draining = try? c.decodeIfPresent(Bool.self, forKey: .draining)
        sharing = try? c.decodeIfPresent(Bool.self, forKey: .sharing)
        if let s = try? c.decodeIfPresent(String.self, forKey: .version) {
            version = s
        } else if let n = try? c.decodeIfPresent(Double.self, forKey: .version) {
            version = String(n)
        } else {
            version = nil
        }
    }

    enum CodingKeys: String, CodingKey { case ok, version, via, user, authorized, draining, hostName, sharing }
}

struct ThreadDetail: Decodable {
    var thread: ChatThread
    var messages: [ChatMessage]
    var hasMore: Bool?
}

/// A Claude account whose login is dead, or will expire soon (`GET /api/accounts/logins`, server 1.27.0). The account
/// drops out of the list once its login works again.
struct ClaudeLogin: Decodable, Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable { case dead, expiring }
    enum Method: String, Sendable { case login, token }

    var account: String
    var email: String?
    var kind: Kind
    var method: Method
    /// Dead: the first failure.
    var since: Date?
    /// When the login's refresh token runs out, when known.
    var expiresAt: Date?
    /// The "Claude login expired" alert thread.
    var alertThreadId: String?
    /// An in-app re-sign-in in progress.
    var flow: LoginFlow?
    /// Only on the answer to a code: the login works again.
    var fixed: Bool

    var id: String { account }

    init(account: String, email: String? = nil, kind: Kind = .dead, method: Method = .login, since: Date? = nil,
         expiresAt: Date? = nil, alertThreadId: String? = nil, flow: LoginFlow? = nil, fixed: Bool = false) {
        self.account = account
        self.email = email
        self.kind = kind
        self.method = method
        self.since = since
        self.expiresAt = expiresAt
        self.alertThreadId = alertThreadId
        self.flow = flow
        self.fixed = fixed
    }

    private enum CodingKeys: String, CodingKey { case account, email, kind, method, since, expiresAt, alertThreadId, flow, fixed }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The answer to a code that fixed the login may be just `{ fixed: true }`.
        account = (try? c.decodeIfPresent(String.self, forKey: .account)) ?? ""
        email = (try? c.decodeIfPresent(String.self, forKey: .email)).flatMap { $0.isEmpty ? nil : $0 }
        // Before `kind` every listed login was a dead one.
        kind = (try? c.decodeIfPresent(String.self, forKey: .kind)).flatMap(Kind.init(rawValue:)) ?? .dead
        // Before `method` (server 1.28.0) every seat signed in through the browser; an unknown one is treated so too.
        method = (try? c.decodeIfPresent(String.self, forKey: .method)).flatMap(Method.init(rawValue:)) ?? .login
        since = try? c.decodeIfPresent(Date.self, forKey: .since)
        expiresAt = try? c.decodeIfPresent(Date.self, forKey: .expiresAt)
        alertThreadId = (try? c.decodeIfPresent(String.self, forKey: .alertThreadId)).flatMap { $0.isEmpty ? nil : $0 }
        flow = try? c.decodeIfPresent(LoginFlow.self, forKey: .flow)
        fixed = (try? c.decodeIfPresent(Bool.self, forKey: .fixed)) ?? false
    }

    func renewCommand(host: String) -> String? {
        let plain: (String) -> Bool = { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) } }
        let host = host.lowercased()
        return plain(account) && plain(host) ? "ssh -t \(host) 'CLAUDE_CONFIG_DIR=$(mktemp -d) claude setup-token'" : nil
    }
}

struct LoginFlow: Decodable, Equatable, Sendable {
    enum State: String, Sendable {
        case starting
        case waitingCode = "waiting-code"
        case verifying
        case failed
    }

    var state: State
    /// The sign-in page, from `waiting-code` on.
    var url: URL?
    /// Why it failed.
    var error: String?
    var expiresAt: Date?

    init(state: State, url: URL? = nil, error: String? = nil, expiresAt: Date? = nil) {
        self.state = state
        self.url = url
        self.error = error
        self.expiresAt = expiresAt
    }

    private enum CodingKeys: String, CodingKey { case state, url, error, expiresAt }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // An unknown state is a flow the app can't follow: it shows as failed, with Re-sign-in.
        let raw = try c.decode(String.self, forKey: .state)
        state = State(rawValue: raw) ?? .failed
        url = (try? c.decodeIfPresent(String.self, forKey: .url)).flatMap(Self.signInPage)
        error = (try? c.decodeIfPresent(String.self, forKey: .error)).flatMap { $0.isEmpty ? nil : $0 }
        expiresAt = try? c.decodeIfPresent(Date.self, forKey: .expiresAt)
    }

    /// Only Claude's own sign-in pages open: https on claude.com, claude.ai or anthropic.com (or a subdomain), with no
    /// port or user part, as the server's `OAUTH_URL` allows. Anything else is no link at all.
    static func signInPage(_ string: String) -> URL? {
        guard let parts = URLComponents(string: string), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.path.hasPrefix("/"),
              let host = parts.host?.lowercased(),
              ["claude.com", "claude.ai", "anthropic.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) })
        else { return nil }
        return parts.url
    }
}

/// `GET /api/accounts/logins` and the `accounts.logins` event. One malformed entry costs that banner, not the list.
struct LoginList: Decodable {
    var logins: [ClaudeLogin]

    private enum CodingKeys: String, CodingKey { case logins }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        logins = try c.decode([Lossy<ClaudeLogin>].self, forKey: .logins).compactMap(\.value).filter { !$0.account.isEmpty }
    }
}

/// `POST /api/accounts/:name/login/code`.
struct LoginCodeBody: Encodable {
    var code: String
}

struct MessageDelta: Decodable {
    var threadId: String
    var messageId: String
    var text: String
}

struct Artifact: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var path: String
    var bot: String
    var version: Int
    var sha: String
    var size: Int
    var updatedAt: Date
    var updatedBy: String
    var createdAt: Date
    var chatThreadId: String?
    var archived: Bool
    var preview: String
    var kind: String = "doc"
    var viewUrl: String?
    var shareable: Bool = false
    var activeShares: Int = 0

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? "doc"
        viewUrl = try? c.decodeIfPresent(String.self, forKey: .viewUrl)
        shareable = (try? c.decodeIfPresent(Bool.self, forKey: .shareable)) ?? false
        activeShares = (try? c.decodeIfPresent(Int.self, forKey: .activeShares)) ?? 0
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? id
        path = (try? c.decodeIfPresent(String.self, forKey: .path)) ?? ""
        bot = (try? c.decodeIfPresent(String.self, forKey: .bot)) ?? PinguDefaults.chiefOfStaff
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 0
        sha = (try? c.decodeIfPresent(String.self, forKey: .sha)) ?? ""
        size = (try? c.decodeIfPresent(Int.self, forKey: .size)) ?? 0
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? createdAt
        updatedBy = (try? c.decodeIfPresent(String.self, forKey: .updatedBy)) ?? ""
        chatThreadId = try? c.decodeIfPresent(String.self, forKey: .chatThreadId)
        archived = (try? c.decodeIfPresent(Bool.self, forKey: .archived)) ?? false
        preview = (try? c.decodeIfPresent(String.self, forKey: .preview)) ?? ""
    }

    var displayTitle: String { title.isEmpty ? "Untitled" : title }
    var isBoard: Bool { kind == "board" }
}

struct ArtifactDetail: Decodable, Sendable {
    var artifact: Artifact
    var content: String
    var merged: Bool?
}

struct ArtifactSaveBody: Encodable {
    var content: String
    var baseVersion: Int
}

struct ArtifactCreateBody: Encodable {
    var title: String
    var bot: String?
    var content: String?
}

struct ArtifactChatReply: Decodable, Sendable {
    var thread: ChatThread
    var message: ChatMessage?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        thread = try c.decode(ChatThread.self, forKey: .thread)
        message = try? c.decodeIfPresent(ChatMessage.self, forKey: .message)
    }

    private enum CodingKeys: String, CodingKey { case thread, message }
}

struct ServerErrorBody: Decodable {
    var error: String
}

struct IDRef: Decodable {
    var id: String
}

/// `message.deleted`: the server dropped a message (a bare NO_REPLY).
struct MessageRef: Decodable {
    var threadId: String
    var id: String
}

struct CreateThreadBody: Encodable {
    var bot: String
    var text: String
    var title: String?
    var model: String?
    var effort: String?
    var fast: Bool?
    var attachments: [AttachmentPayload]?
}

struct SendMessageBody: Encodable {
    var text: String
    var attachments: [AttachmentPayload]?
}

struct ThreadPatch: Encodable {
    var title: String? = nil
    var model: String? = nil
    var effort: String? = nil
    var fast: Bool? = nil
    var archived: Bool? = nil
    var unread: Bool? = nil
    var needsYou: Bool? = nil
    var pinned: Bool? = nil
}

/// One field of a PATCH body: left out, cleared with JSON null, or set.
enum PatchField<Value: Sendable>: Sendable {
    case unchanged
    case clear
    case set(Value)
}

/// A photo for `PATCH /api/bots/:id`: base64 bytes and their type.
struct AvatarUpload: Encodable, Sendable {
    var data: String
    var mime: String
}

/// `PATCH /api/bots/:id`. A field left `.unchanged` isn't sent at all, so it keeps its value.
struct BotPatch: Encodable {
    var name: String?
    var emoji: PatchField<String> = .unchanged
    var avatar: PatchField<AvatarUpload> = .unchanged

    private enum CodingKeys: String, CodingKey { case name, emoji, avatar }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name)
        switch emoji {
        case .unchanged: break
        case .clear: try c.encodeNil(forKey: .emoji)
        case .set(let value): try c.encode(value, forKey: .emoji)
        }
        switch avatar {
        case .unchanged: break
        case .clear: try c.encodeNil(forKey: .avatar)
        case .set(let value): try c.encode(value, forKey: .avatar)
        }
    }
}

extension JSONDecoder {
    static let pingu: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) {
                if let d = try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return d }
                if let d = try? Date(s, strategy: .iso8601) { return d }
            }
            if let n = try? c.decode(Double.self) {
                return Date(timeIntervalSince1970: n > 1e11 ? n / 1000 : n)
            }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unrecognised date")
        }
        return decoder
    }()
}
