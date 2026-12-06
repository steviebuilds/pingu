import Foundation
import Network
import Observation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum SidebarItem: Hashable {
    /// Every open question card across the threads (`GET /api/questions`), at the top of the sidebar.
    case questions
    case bot(String)
    case archived
    case routines
    case artifacts

    /// Where the app opens: the Chief of Staff's list.
    static var home: SidebarItem { .bot(PinguDefaults.chiefOfStaff) }
}

enum ThreadSelection: Hashable {
    case thread(String)
    case new(String)
}

/// A card to scroll a thread's chat to: its message and question id.
struct ChatScrollTarget: Hashable {
    let threadID: String
    let messageID: String?
    let questionID: String
}

enum ComposerMode: Hashable {
    case thread(String)
    case new(String)
    case artifact(String)

    var draftKey: String {
        switch self {
        case .thread(let id): "t:\(id)"
        case .new(let bot): "n:\(bot)"
        case .artifact(let id): "a:\(id)"
        }
    }
}

/// When a failure to connect counts as certain. The one place the rule lives: views read
/// `AppStore.connectionProblem`, never the raw connection state, to decide whether to complain.
enum ConnectionRules {
    /// Failed attempts in one outage.
    static let failedAttempts = 3
    /// Seconds since the outage began (the first attempt of a launch or reconnect, or the moment a
    /// live stream dropped), even if that first attempt hasn't failed yet.
    static let seconds: TimeInterval = 10

    /// An outage is confirmed immediately when the network is known to be down, after
    /// `failedAttempts` failures, or once `seconds` have passed without a connection.
    static func isConfirmed(failures: Int, outageStart: Date?, now: Date, networkUnavailable: Bool) -> Bool {
        if networkUnavailable || failures >= failedAttempts { return true }
        guard let outageStart else { return false }
        return now.timeIntervalSince(outageStart) >= seconds
    }
}

/// What this device is waiting on for a Claude login: the sign-in page, the code's check, or a cancel.
enum LoginRequest: Equatable {
    case starting
    case verifying
    case cancelling
}

enum ConnectionState: Equatable {
    case idle
    case connecting(attempt: Int)
    case connected
    case offline(message: String, retryAt: Date?)
}

@Observable
@MainActor
final class AppStore {
    static let shared = AppStore()

    private enum Keys {
        static let serverURL = "serverURL"
        static let notifications = "notificationsEnabled"
        static let leadsExpanded = "leadsExpanded"
    }

    // MARK: Settings
    private(set) var serverURLString: String
    private(set) var notificationsEnabled: Bool

    // MARK: Data
    var bots: [Bot] = Bot.defaults {
        didSet { scheduleCacheSave(); refreshCommandState() }
    }
    var models: [ModelOption] = ModelOption.fallback
    var efforts: [String] = ModelOption.fallbackEfforts
    var threads: [String: ChatThread] = [:] {
        didSet { scheduleCacheSave(); holdOpenThread(); refreshCommandState() }
    }
    let messages = MessageStore()
    let artifacts = ArtifactsModel()
    var loadingThreadIDs: Set<String> = []
    /// Archived threads as last fetched (the app only lists them in the Archived destination).
    private(set) var archivedFetched: [ChatThread] = []
    /// Parents of child threads fetched on demand, for the "From …" link. Kept apart from `threads` so a
    /// thread outside the lists doesn't show up in them.
    private(set) var fetchedParents: [String: ChatThread] = [:]
    @ObservationIgnored private var missingParents: Set<String> = []
    private(set) var archivedLoaded = false
    var draftAttachments: [String: [PendingAttachment]] = [:]
    private(set) var uploadProgress: [String: UploadProgress] = [:]
    @ObservationIgnored private var uploadTasks: [String: Task<[AttachmentPayload], Error>] = [:]
    @ObservationIgnored private var videoUploads: [UUID: VideoUpload] = [:]
    /// The composer attachments of servers not on screen, by `ThreadCache.key(server)`, so switching server
    /// neither shows them in the other server's composers nor loses them. Memory only, like all attachments.
    @ObservationIgnored private var heldAttachments: [String: [String: [PendingAttachment]]] = [:]
    var connection: ConnectionState = .idle {
        didSet { if connection != oldValue { updateConnectionProblem() } }
    }
    var health: Health?
    /// True once the server has answered with live data. Until then `threads` may hold the cache.
    var hasLoadedOnce = false {
        didSet { if hasLoadedOnce != oldValue { updateConnectionProblem() } }
    }
    /// Why the app can't reach the server, once that is certain; nil while it is still trying.
    /// Every view that shows a failure reads this one value (rules: `ConnectionRules`).
    private(set) var connectionProblem: String?
    /// The server is draining for a deploy, or restarting after one. Views show "Server updating…"
    /// instead of "Connecting…" or a failure, and `connectionProblem` stays nil for the duration.
    /// Rules: `setServerUpdating`.
    private(set) var serverUpdating = false {
        didSet { if serverUpdating != oldValue { updateConnectionProblem() } }
    }
    /// Connecting, or connected and waiting for the first live data: shown as a quiet indicator.
    /// Not while the server is updating, which has its own indicator.
    var isConnecting: Bool { !needsServerURL && !serverUpdating && connectionProblem == nil && (connection != .connected || !hasLoadedOnce) }
    var needsServerURL: Bool { serverURLString.isEmpty }
    var serverName: String {
        if let name = health?.hostName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return URL(string: serverURLString)?.host() ?? "your server"
    }
    var pushStatus: PushStatus = .off {
        didSet { if pushStatus != oldValue { pushStatusDidChange?() } }
    }
    /// Presence reporting (Mac): called when `pushStatus` changes, and just before notifications are switched
    /// off and the device is unregistered, so the monitor can say "away" while the server still knows the token.
    @ObservationIgnored var pushStatusDidChange: (() -> Void)?
    @ObservationIgnored var beforeUnregister: ((String) async -> Void)?
    /// Called with the old server's client and the presence token just before the server URL changes, and
    /// after the change; and when the event stream connects (or reconnects).
    @ObservationIgnored var beforeServerChange: ((APIClient, String) async -> Void)?
    @ObservationIgnored var serverDidChange: (() -> Void)?
    @ObservationIgnored var streamDidConnect: (() -> Void)?
    var toast: String?
    /// The message whose emoji picker is open: the system palette on the Mac, the emoji keyboard on the iPhone.
    var reactionPicker: String?
    /// Counts presses of an add-reaction button, so a press on a message whose picker is already open opens it again.
    var reactionPickerPress = 0
    #if DEBUG
    /// Debug hook `reacthover`: shows the add-reaction buttons that otherwise wait for the pointer.
    var debugReactionHover = false
    #endif
    /// Messages with reaction posts on their way: how many, and the reactions the server last reported for the
    /// message (its answers and `message.updated` events), which the pills show once the last post is answered.
    @ObservationIgnored private var reactionPosts: [String: (pending: Int, server: [MessageReaction])] = [:]
    /// Scheduled runs as last fetched (read-only; the server owns the timers).
    private(set) var routines: [Routine] = []
    private(set) var routinesLoaded = false
    private(set) var routinesError: String?
    /// The server answered 404: it is older than the app and doesn't list routines yet.
    private(set) var routinesUnsupported = false
    /// The running fetch. The store owns it, so a view going away can't cancel it half way.
    @ObservationIgnored private var routinesTask: Task<Void, Never>?
    @ObservationIgnored private var routinesFetchedAt: Date?
    /// Routines whose recent runs were fetched (server 1.30.0). Until then a routine's dot comes from the server's
    /// `unread` count; after, from the runs held here, which SSE keeps current.
    private(set) var routineRunsFetched: Set<String> = []
    /// Routines whose runs are being fetched for the first time, for the loading row.
    private(set) var routineRunsLoading: Set<String> = []

    // MARK: Questions (GET /api/questions)
    /// The open cards across the threads, then the snoozed ones, as last fetched and changed since by answers and
    /// snoozes on this device. `open` is what the Questions row shows.
    private(set) var questionList = QuestionList()
    @ObservationIgnored private var questionsTask: Task<Void, Never>?
    @ObservationIgnored private var questionsDebounce: Task<Void, Never>?
    @ObservationIgnored private var snoozeTimer: Task<Void, Never>?
    /// Bumped by each answer or snooze on this device, so a fetch that began before it can't put the card back.
    @ObservationIgnored private var questionsVersion = 0
    /// "Open the thread at this card": the chat scrolls to it once the thread is on screen, then clears it.
    var chatScrollTarget: ChatScrollTarget?

    // MARK: Claude logins (GET /api/accounts/logins, the `accounts.logins` event; server 1.27.0)
    /// Accounts whose Claude login is dead or expiring soon, dead ones first. Empty on older servers.
    private(set) var claudeLogins: [ClaudeLogin] = []
    /// A request this device has out for an account; its banner shows a spinner meanwhile.
    private(set) var loginRequests: [String: LoginRequest] = [:]
    /// Why this device's last request for an account failed, until the next try.
    private(set) var loginErrors: [String: String] = [:]
    /// The code typed or pasted into each account's banner. Held here, so it survives the list being rebuilt.
    var loginCodes: [String: String] = [:]
    /// Accounts whose re-sign-in this device started: their code field takes the keyboard.
    private(set) var loginsStartedHere: Set<String> = []
    /// Bumped by every event and answer, so a list asked for before one can't put an older state back.
    @ObservationIgnored private var loginsVersion = 0
    /// Cancels on their way to the server, so a Re-sign-in straight after one goes after it.
    @ObservationIgnored private var loginCancels: [String: Task<Void, Never>] = [:]
    /// Each account's latest request: an answer counts only while its own request is still the latest, so a late
    /// answer to a sign-in cancelled and started again can't end the new one.
    @ObservationIgnored private var loginTokens: [String: Int] = [:]
    @ObservationIgnored private var lastLoginToken = 0
    #if DEBUG
    /// Sign-in pages a test run would have opened (Debug hooks and `-PinguDebugLog` runs log them instead).
    @ObservationIgnored var debugOpenedLoginPages: [String] = []
    @ObservationIgnored var debugCopiedCommands: [String] = []
    #endif

    // MARK: Selection
    var sidebarSelection: SidebarItem? = .home {
        didSet {
            // A lead that's open must be visible, however the navigation started
            // (menu bar, notification, sidebar, New Thread). Not isLead: bots may not have loaded yet. On iPhone
            // this is a backstop: code that picks a lead goes through `show`, which opens Leads a turn earlier.
            if case .bot(let botID) = sidebarSelection, botID != PinguDefaults.chiefOfStaff { setLeadsExpanded(true) }
            if sidebarSelection != oldValue, !threadSearch.isEmpty { threadSearch = "" }
            refreshCommandState()
        }
    }
    var selection: ThreadSelection? {
        didSet { holdOpenThread(); refreshCommandState() }
    }
    private(set) var heldThreadID: String?
    /// Bumped whenever code (not a tap on a row) opens a thread or New Thread. On iPhone the root view
    /// answers by pushing the detail column. A counter, because `selection` alone can't say so when
    /// it ends up holding the value it already had (the same thread opened again, New Thread twice).
    private(set) var detailRequest = 0
    /// The Settings sheet on iPhone. Held here, not in the home screen, so it is one sheet above the
    /// whole stack however the app got there, and navigating by code can close it.
    var showingSettings = false
    /// The routine open in the Routines destination (its ID). Another routine (or none) closes a run opened from it.
    var routineSelection: String? {
        didSet {
            guard routineSelection != oldValue, sidebarSelection == .routines, case .thread = selection else { return }
            selection = nil
        }
    }
    private(set) var isWindowFocused = false
    /// Whether the Leads group in the sidebar is open. Remembered per device.
    private(set) var leadsExpanded = UserDefaults.standard.bool(forKey: Keys.leadsExpanded)
    var composerFocusRequest = 0
    /// Bumped when a draft is changed from outside the composer (a Mac capture), so an open composer reloads it.
    var draftRevision = 0
    /// Attachments whose thumbnail is kept out of sight while a Mac capture flies in to land on it.
    var landingIDs: Set<UUID> = []

    // MARK: Keyboard and search (AppStore+Keyboard.swift)
    /// What the menu bar shows. Only refreshCommandState() sets it, and only when it changes, so events for
    /// other threads don't rebuild the menu bar.
    var commandState = CommandState()
    /// Narrows the thread list by title, preview and bot name, on this device. Cleared when the sidebar item changes.
    var threadSearch = ""
    /// Bumped to put the keyboard in the search field (⌘F).
    var searchFocusRequest = 0
    /// Bumped to put the keyboard in the thread list (⇧Tab from the composer, Return in the search field).
    var listFocusRequest = 0

    // MARK: Presentation
    var renamingThread: ChatThread?
    var deletingThread: ChatThread?
    /// The bot whose Bot Settings sheet is open.
    var editingBotID: String?

    /// Unsent composer text by `ComposerMode.draftKey`. Saved to disk shortly after each change.
    @ObservationIgnored var drafts: [String: String] = [:] {
        didSet { draftsChanged(from: oldValue) }
    }
    @ObservationIgnored var showMainWindow: (() -> Void)?
    @ObservationIgnored private(set) var api: APIClient
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshQueued = false
    /// Bumped when the server URL changes, so a refresh against the old server is discarded.
    @ObservationIgnored private var apiGeneration = 0
    @ObservationIgnored private var lastVoiceWarm: Date?
    /// Threads changed by events or responses since the running refresh began; the refresh
    /// snapshot must not overwrite them, and deleted ones must not come back.
    @ObservationIgnored private var touchedDuringRefresh: Set<String> = []
    @ObservationIgnored private var deletedDuringRefresh: Set<String> = []
    @ObservationIgnored private var fetchingSnapshot = false
    /// Bumped whenever an event, optimistic edit or delete changes a thread. A response to a
    /// request started before the bump is stale and is skipped (updatedAt can't tell: the
    /// server doesn't bump it for status changes or PATCHes).
    @ObservationIgnored private var threadVersion: [String: Int] = [:]
    /// Bumped for a bot whenever our own PATCH's answer or a `bot.updated` event replaces it. A bots list
    /// asked for before the bump is older than the copy held, so a refresh keeps that copy.
    @ObservationIgnored private var botVersion: [String: Int] = [:]
    /// Each thread's latest send, by server generation and thread. The next send to the thread waits for it, so two
    /// sent close together (voice notes, which can go while another is sending) reach the server in the order sent.
    @ObservationIgnored private var sendChain: [String: Task<Bool, Never>] = [:]
    /// Streamed assistant text for threads with no message list, keyed by message ID, so
    /// opening a running thread doesn't start mid-sentence.
    @ObservationIgnored private var liveText: [String: (threadId: String, text: String)] = [:]
    /// Thread IDs with a message list, most recently opened first.
    @ObservationIgnored private var recentThreadIDs: [String] = []
    private static let maxCachedLists = 12
    nonisolated static let pageSize = 30
    @ObservationIgnored private var threadLoads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pageCache: [CachedPage] = []
    @ObservationIgnored private var pageCacheServer = ""
    @ObservationIgnored private var pageCacheDirty = false
    @ObservationIgnored private var pageCacheSaveTask: Task<Void, Never>?
    @ObservationIgnored private var keepUnreadID: String?
    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored let notifier = Notifier.shared
    @ObservationIgnored private var pendingDeltas: [String: (threadId: String, text: String)] = [:]
    @ObservationIgnored private var pendingDeltaOrder: [String] = []
    @ObservationIgnored private var deltaFlushScheduled = false
    @ObservationIgnored private var pushToken: String?
    @ObservationIgnored private var pushRegistering = false
    // Outage bookkeeping for `connectionProblem`.
    /// When the current outage began: the first attempt of a launch or reconnect, or the moment an open stream dropped.
    @ObservationIgnored private var outageStart: Date?
    @ObservationIgnored private var outageFailures = 0
    @ObservationIgnored private var lastFailure: String?
    /// Requests that failed while the event stream was up, before the first live data arrived.
    @ObservationIgnored private var refreshFailures = 0
    @ObservationIgnored private var refreshFailure: String?
    @ObservationIgnored private var networkUnavailable = false
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var problemTimer: Task<Void, Never>?
    @ObservationIgnored private var refreshRetryTask: Task<Void, Never>?
    // Server updating: the stream dropping after a drain is the restart, not an outage.
    /// The event stream dropped while the server was updating, so the next successful refresh means it is back.
    @ObservationIgnored private var updatingStreamDropped = false
    /// Gives up on "updating" if the server hasn't come back by then.
    @ObservationIgnored private var updatingGiveUpTask: Task<Void, Never>?
    static let updatingGiveUp: Duration = .seconds(180)
    #if DEBUG
    /// `-PinguDebugServerUpdating YES`: hold the state on for screenshots.
    @ObservationIgnored private let debugServerUpdating = UserDefaults.standard.bool(forKey: "PinguDebugServerUpdating")
    #endif
    // The cache: threads read from disk are provisional until the first live refresh replaces them.
    @ObservationIgnored private var cacheOnlyIDs: Set<String> = []
    @ObservationIgnored private var cacheSaveTask: Task<Void, Never>?
    /// Live data changed since the last write, so a focus loss only rewrites the file when needed.
    @ObservationIgnored private var cacheDirty = false
    // Drafts on disk: see `DraftCache`.
    /// When each draft last changed, so old ones can be dropped.
    @ObservationIgnored private var draftUpdated: [String: Date] = [:]
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?
    /// When the oldest change not yet written was made, so steady typing is still saved every couple of seconds.
    @ObservationIgnored private var draftFirstChange: Date?
    /// A draft changed since the last write.
    @ObservationIgnored private var draftsDirty = false
    /// Set while drafts are read from disk, so that reading them isn't taken for a change.
    @ObservationIgnored private var loadingDrafts = false
    /// The drafts file was there but couldn't be read, so nothing is written over it until a later read works.
    @ObservationIgnored private var draftsUnreadable = false
    /// A thread opened from the cache whose auto mark-as-read waits for live data.
    @ObservationIgnored private var deferredMarkReadID: String?

    init() {
        let defaults = UserDefaults.standard
        let url = Self.resolveServerURL(saved: defaults.string(forKey: Keys.serverURL))
        serverURLString = url
        notificationsEnabled = defaults.object(forKey: Keys.notifications) as? Bool ?? true
        #if DEBUG
        // external: a Debug copy has the installed app's bundle id, so it shares its UserDefaults and push identity;
        // it stays quiet unless launched with -PinguDebugNotifications YES.
        if !defaults.bool(forKey: "PinguDebugNotifications") { notificationsEnabled = false }
        #endif
        api = APIClient(baseURLString: url)
        #if DEBUG
        if let override = Self.presenceTokenOverride { pushToken = override }
        #endif
        loadCache()
        loadPageCache()
        loadDrafts()
        #if DEBUG
        applyDebugBotOverrides()
        #endif
        refreshCommandState()
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        AttachmentPreview.sweep()
        VideoImport.sweep()
        VoiceRecorder.sweep()
        VoiceCache.sweep()
        BotAvatarCache.sweep()
        notifier.onOpenThread = { [weak self] id in self?.openThread(id) }
        notifier.shouldPresent = { [weak self] id in !(self?.isOnScreen(id) ?? false) }
        notifier.onRemoteBadge = { [weak self] badge in self?.applyRemoteBadge(badge) }
        notifier.activate()
        #if DEBUG
        applyDebugDraftArguments()
        #endif
        var askForNotifications = notificationsEnabled
        #if DEBUG
        // Screenshot runs (`-PinguDebugRoutines YES`) shouldn't sit behind the permission prompt.
        if UserDefaults.standard.bool(forKey: "PinguDebugRoutines") { askForNotifications = false }
        #endif
        if askForNotifications {
            notifier.requestAuthorization()
            startPush()
        }
        #if DEBUG
        // Screenshots: `-PinguDebugNewThread YES` opens the New Thread composer for the Chief of Staff.
        if UserDefaults.standard.bool(forKey: "PinguDebugNewThread") {
            sidebarSelection = .bot(PinguDefaults.chiefOfStaff)
            selection = .new(PinguDefaults.chiefOfStaff)
        }
        // Screenshots: `-PinguDebugSidebar routines` or `routine:<id>` opens that destination.
        if let target = UserDefaults.standard.string(forKey: "PinguDebugSidebar") {
            if target == "none" { sidebarSelection = nil }
            if target == "archived" { sidebarSelection = .archived }
            // There is no Inbox any more: older scripts that ask for it get the Chief of Staff's list.
            if target == "inbox" { sidebarSelection = .home }
            if target == "questions" { sidebarSelection = .questions }
            if target.hasPrefix("routine") { sidebarSelection = .routines }
            if target.hasPrefix("routine:") { routineSelection = String(target.dropFirst(8)) }
        }
        // Screenshots: `-PinguDebugOpenThread <id> -PinguDebugOpenAt launch` opens that sample thread before the
        // window exists, as a notification tap that launched the app does. Without `-PinguDebugOpenAt` it opens
        // after the first refresh. `-PinguDebugReopen <seconds>` opens it again after that long.
        if UserDefaults.standard.string(forKey: "PinguDebugOpenAt") == "launch",
           let id = UserDefaults.standard.string(forKey: "PinguDebugOpenThread") {
            for thread in ChatThread.samples { threads[thread.id] = thread }
            Self.debugOpenedThread = true
            openThread(id)
        }
        // Screenshots: `-PinguDebugSettings YES` opens the Settings sheet at launch (iPhone).
        if UserDefaults.standard.bool(forKey: "PinguDebugSettings") { showingSettings = true }
        // Screenshots: `-PinguDebugBotSettings <botID>` opens that bot's settings sheet.
        if let botID = UserDefaults.standard.string(forKey: "PinguDebugBotSettings") { editingBotID = botID }
        #endif
        #if DEBUG
        if debugServerUpdating { serverUpdating = true }
        #endif
        startPathMonitor()
        connectEvents()
        Task { await refreshAll() }
    }

    /// Retries now. Retry, the network coming back and a server change start a fresh judgement of the
    /// outage; a window gaining focus passes `continuingOutage` so an Offline card already shown stays.
    func reconnectNow(continuingOutage: Bool = false) {
        connectEvents(continuingOutage: continuingOutage)
        Task { await refreshAll() }
    }

    func setWindowFocused(_ focused: Bool) {
        isWindowFocused = focused
        if focused {
            retryUnreadableDrafts()
            if let id = selectedThreadID { autoMarkRead(id) }
            let longAway = backgroundedAt.map { Date().timeIntervalSince($0) > 20 } ?? false
            backgroundedAt = nil
            // Evidence from before a long absence is stale, so that starts a fresh outage.
            if longAway {
                reconnectNow()
            } else if connection != .connected {
                reconnectNow(continuingOutage: true)
            }
        } else {
            if backgroundedAt == nil {
                backgroundedAt = Date()
                saveCacheNow()
            }
            // On every loss of focus, not just the first: text put back after a failed send can arrive in between.
            saveDraftsNow()
            artifacts.flushInBackground()
        }
    }

    // MARK: Settings

    nonisolated static func resolveServerURL(saved: String?) -> String {
        let trimmed = saved?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? PinguDefaults.serverURL : trimmed
    }

    func setServerURL(_ value: String) {
        let url = Self.resolveServerURL(saved: value)
        if url != serverURLString, let token = presenceToken, let before = beforeServerChange {
            let oldAPI = api
            Task { await before(oldAPI, token) }
        }
        savePages(wait: false)
        // The drafts on screen belong to the server being left; the new one's are read back below.
        let changedServer = ThreadCache.key(url) != ThreadCache.key(serverURLString)
        if changedServer {
            saveDraftsNow()
            let attached = draftAttachments.filter { !$0.value.isEmpty }
            heldAttachments[ThreadCache.key(serverURLString)] = attached.isEmpty ? nil : attached
        }
        serverURLString = url
        #if DEBUG
        // external: a Debug copy shares the installed app's UserDefaults, so a -serverURL launch against a mock
        // server must not save that address for the installed app.
        let keepSetting = ProcessInfo.processInfo.arguments.contains("-serverURL")
        #else
        let keepSetting = false
        #endif
        if !keepSetting { UserDefaults.standard.set(url, forKey: Keys.serverURL) }
        api = APIClient(baseURLString: url)
        apiGeneration += 1
        reactionPosts = [:]
        threads = [:]
        // The old server's cards: not in the Questions list, not due back on a timer, not a card to scroll to.
        questionList = QuestionList()
        snoozeTimer?.cancel()
        chatScrollTarget = nil
        QuestionAnswering.discardAll()
        // The old server's logins: its banners, and whatever this device had going for them.
        claudeLogins = []
        loginRequests = [:]
        loginErrors = [:]
        loginCodes = [:]
        loginsStartedHere = []
        loginTokens = [:]
        loginsVersion += 1
        archivedFetched = []
        fetchedParents = [:]
        missingParents = []
        archivedLoaded = false
        routines = []
        routinesLoaded = false
        artifacts.reset()
        routinesError = nil
        routinesUnsupported = false
        routineSelection = nil
        routineRunsFetched = []
        routineRunsLoading = []
        routinesFetchedAt = nil
        routinesTask?.cancel()
        routinesTask = nil
        messages.removeAll()
        recentThreadIDs = []
        threadVersion = [:]
        liveText = [:]
        pendingDeltas = [:]
        pendingDeltaOrder = []
        selection = nil
        hasLoadedOnce = false
        cacheOnlyIDs = []
        deferredMarkReadID = nil
        refreshFailures = 0
        refreshFailure = nil
        refreshRetryTask?.cancel()
        refreshRetryTask = nil
        health = nil
        setServerUpdating(false)
        loadCache()
        loadPageCache()
        if changedServer {
            loadDrafts()
            draftAttachments = heldAttachments.removeValue(forKey: ThreadCache.key(url)) ?? [:]
            draftRevision += 1
        }
        if pushStatus != .off { pushStatus = pushToken == nil ? .waitingForToken : .registering }
        serverDidChange?()
        reconnectNow()
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        notificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Keys.notifications)
        if enabled {
            notifier.requestAuthorization()
            startPush()
        } else {
            pushStatus = .off
            // Stop server pushes too; the token stays so turning this back on re-registers it.
            if let token = pushToken {
                let api = self.api
                let before = beforeUnregister
                Task {
                    await before?(token)
                    try? await api.unregisterDevice(token: token)
                }
            }
        }
    }

    // MARK: Push

    /// True once the server holds this device's token and can send pushes; local alerts then stop.
    var pushActive: Bool { pushStatus == .registered }

    func startPush() {
        if pushToken == nil { pushStatus = .waitingForToken }
        notifier.registerForRemoteNotifications()
    }

    /// Called on every launch (APNs hands the token over each time) and when it changes.
    func didRegisterForPush(token: Data) {
        let hex = PushSupport.hex(token)
        if hex != pushToken {
            pushToken = hex
        }
        guard notificationsEnabled else { return }
        Task { await registerDevice() }
    }

    func didFailToRegisterForPush(_ error: Error) {
        pushStatus = .failed(error.localizedDescription)
    }

    func registerDevice() async {
        guard notificationsEnabled || Self.presenceTokenOverride != nil, let token = pushToken, !pushRegistering, !needsServerURL else { return }
        pushRegistering = true
        defer { pushRegistering = false }
        pushStatus = .registering
        let body = DeviceRegistration(
            token: token,
            platform: PushSupport.platform,
            bundleId: Bundle.main.bundleIdentifier ?? "",
            environment: PushSupport.apsEnvironment()
        )
        do {
            let response = try await api.registerDevice(body)
            pushStatus = PushSupport.serverCanSend(response) ? .registered : .serverNotReady
        } catch {
            pushStatus = .failed(Self.describe(error))
        }
    }

    // MARK: Presence

    #if DEBUG
    /// `-PinguPresenceToken <hex>`: report presence under this token even without notifications or an APNs
    /// token (unsigned scratch builds get none). Debug builds only.
    static let presenceTokenOverride: String? = UserDefaults.standard.string(forKey: "PinguPresenceToken").flatMap { $0.isEmpty ? nil : $0 }
    #else
    static let presenceTokenOverride: String? = nil
    #endif

    /// The token to report presence under, or nil while the server isn't known to hold this device
    /// (notifications off, no APNs token, or not registered yet).
    var presenceToken: String? {
        if let override = Self.presenceTokenOverride { return override }
        guard notificationsEnabled, pushActive else { return nil }
        return pushToken
    }

    func sendPresence(token: String, state: String) async throws {
        try await api.presence(token: token, state: state)
    }

    /// For app quit: blocks the main thread for at most `timeout` seconds.
    func sendPresenceBlocking(token: String, state: String, timeout: TimeInterval) {
        api.presenceBlocking(token: token, state: state, timeout: timeout)
    }

    /// While the app has live data, the inbox count is the server's badge; before that, trust the push.
    private func applyRemoteBadge(_ badge: Int) {
        if hasLoadedOnce {
            updateBadge()
        } else {
            notifier.setBadge(badge)
        }
    }

    func checkHealth() async -> Result<Health, Error> {
        do {
            let h = try await api.health()
            health = h
            applyHealthDraining(h)
            return .success(h)
        } catch {
            return .failure(error)
        }
    }

    // MARK: Derived state

    var selectedThreadID: String? {
        if case .thread(let id) = selection { return id }
        return nil
    }

    var currentBotID: String? {
        if case .bot(let id) = sidebarSelection { return id }
        if sidebarSelection == .routines { return nil }
        if let id = selectedThreadID { return threads[id]?.bot }
        return nil
    }

    var inboxThreads: [ChatThread] {
        threads.values.filter { $0.isInbox && !$0.isInRoutines }.sorted(by: Self.order)
    }

    var inboxCount: Int {
        threads.values.reduce(0) { $0 + ($1.isInbox && !$1.isInRoutines ? 1 : 0) }
    }

    /// Archived threads, newest first: the last fetch, kept in step with live thread events.
    var archivedList: [ChatThread] {
        var byID = Dictionary(archivedFetched.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for thread in threads.values { byID[thread.id] = thread.archived ? thread : nil }
        return byID.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    var chiefBot: Bot? { bot(PinguDefaults.chiefOfStaff) }

    /// Every other bot the server lists, in server order. They sit in the collapsible Leads group.
    var leadBots: [Bot] { bots.filter { $0.id != PinguDefaults.chiefOfStaff } }

    /// A bot the server lists other than the Chief of Staff, so counts match the rows in the group.
    func isLead(_ botID: String) -> Bool {
        botID != PinguDefaults.chiefOfStaff && bots.contains { $0.id == botID }
    }

    var leadsRunning: Bool {
        threads.values.contains { isLead($0.bot) && $0.status == .running && $0.isListed }
    }

    /// A bot's open threads. Routine runs still in Routines are left out (server 1.30.0).
    func threads(for botID: String) -> [ChatThread] {
        threads.values.filter { $0.bot == botID && $0.isListed }.sorted(by: Self.order)
    }

    func isBotRunning(_ botID: String) -> Bool {
        threads.values.contains { $0.bot == botID && $0.status == .running && $0.isListed }
    }

    func threadsNeedingYouFirst(for botID: String) -> [ChatThread] {
        let list = threads(for: botID)
        return list.filter(headsList).sorted { $0.updatedAt > $1.updatedAt } + list.filter { !headsList($0) }
    }

    func headsList(_ thread: ChatThread) -> Bool {
        thread.isInbox || (thread.id == heldThreadID && !thread.archived)
    }

    private func holdOpenThread() {
        let open = selectedThreadID
        let held = open.flatMap { id in id == heldThreadID || threads[id]?.isInbox == true ? id : nil }
        if held != heldThreadID { heldThreadID = held }
    }

    func needsYouCount(bot botID: String) -> Int {
        threads.values.reduce(0) { $0 + (($1.bot == botID && $1.isInbox && !$1.isInRoutines) ? 1 : 0) }
    }

    var leadsNeedsYouCount: Int {
        threads.values.reduce(0) { $0 + (($1.isInbox && !$1.isInRoutines && isLead($1.bot)) ? 1 : 0) }
    }

    func unreadOnlyCount(bot botID: String) -> Int {
        threads.values.reduce(0) { $0 + (($1.bot == botID && $1.hasNews && !$1.needsYou && !$1.isInRoutines) ? 1 : 0) }
    }

    var leadsUnreadOnlyCount: Int {
        threads.values.reduce(0) { $0 + (($1.hasNews && !$1.needsYou && !$1.isInRoutines && isLead($1.bot)) ? 1 : 0) }
    }

    /// The observable message list a chat view watches; created on first use.
    func messageList(_ threadID: String) -> ThreadMessages { messages.list(threadID) }

    func bot(_ id: String) -> Bot? { bots.first { $0.id == id } }

    func botName(_ id: String) -> String { bot(id)?.name ?? id }

    /// A thread this device holds in any form: the lists, the archive fetch, or a fetched parent.
    func knownThread(_ id: String) -> ChatThread? {
        threads[id] ?? archivedFetched.first { $0.id == id } ?? fetchedParents[id]
    }

    /// The parent of a child thread, when known. `loadParent(of:)` fetches it when it isn't.
    func parent(of thread: ChatThread) -> ChatThread? {
        thread.parentThreadId.flatMap { knownThread($0) }
    }

    /// Fetches the parent of a child thread this device doesn't hold, for the "From …" link.
    /// A parent the server no longer has is remembered as missing, so the link simply doesn't show.
    func loadParent(of thread: ChatThread) async {
        guard let parentID = thread.parentThreadId, knownThread(parentID) == nil, !missingParents.contains(parentID) else { return }
        let generation = apiGeneration
        do {
            let detail = try await api.thread(parentID, limit: 1)
            guard generation == apiGeneration else { return }
            fetchedParents[parentID] = detail.thread
        } catch {
            guard generation == apiGeneration else { return }
            if (error as? APIError)?.status == 404 { missingParents.insert(parentID) }
        }
    }

    // MARK: Bot settings

    func editBot(_ id: String) { editingBotID = id }

    /// A bot's photo from the cache or the server (see `BotAvatarCache`), on whichever server the app now uses.
    func loadAvatar(botID: String, version: String) async -> AvatarBitmap? {
        await BotAvatarCache.shared.load(botID: botID, version: version, api: api)
    }

    /// Changes a bot's name, emoji or photo on the server and swaps the answer into `bots`, so every
    /// view that shows the bot updates at once. Throws the server's message when it refuses.
    @discardableResult
    func updateBot(id: String, name: String? = nil, emoji: PatchField<String> = .unchanged, avatar: PatchField<PreparedAvatar> = .unchanged) async throws -> Bot {
        var patch = BotPatch(name: name, emoji: emoji)
        var prepared: PreparedAvatar?
        switch avatar {
        case .unchanged: break
        case .clear: patch.avatar = .clear
        case .set(let photo):
            patch.avatar = .set(photo.upload)
            prepared = photo
        }
        let updated = try await api.patchBot(id, patch)
        // The new photo is already decoded here, so seed the cache and the sidebar never waits for a download.
        if let prepared, let version = updated.avatarVersion {
            BotAvatarCache.shared.insert(prepared.bitmap, botID: id, version: version)
        }
        applyBot(updated)
        return updated
    }

    /// Replaces a bot with the server's newer copy (the answer to our own PATCH, or a `bot.updated` event).
    private func applyBot(_ bot: Bot) {
        guard let index = bots.firstIndex(where: { $0.id == bot.id }) else {
            Task { await refreshAll() }
            return
        }
        botVersion[bot.id, default: 0] += 1
        if bots[index] != bot { bots[index] = bot }
    }

    func modelLabel(_ id: String?) -> String { Labels.model(id, options: models) }

    static func order(_ a: ChatThread, _ b: ChatThread) -> Bool {
        if a.pinned != b.pinned { return a.pinned }
        return a.updatedAt > b.updatedAt
    }

    private func isOnScreen(_ id: String) -> Bool {
        selectedThreadID == id && isWindowFocused
    }

    // MARK: Navigation

    func setLeadsExpanded(_ expanded: Bool) {
        guard expanded != leadsExpanded else { return }
        leadsExpanded = expanded
        UserDefaults.standard.set(expanded, forKey: Keys.leadsExpanded)
    }

    func selectSidebar(_ item: SidebarItem?) {
        show(item) { [self] in sidebarChanged() }
    }

    private func show(_ item: SidebarItem?, restLater: Bool = false, then rest: @escaping @MainActor () -> Void = {}) {
        #if os(iOS)
        if case .bot(let botID)? = item, botID != PinguDefaults.chiefOfStaff, !leadsExpanded {
            setLeadsExpanded(true)
            Task { @MainActor [self] in
                sidebarSelection = item
                rest()
            }
            return
        }
        if restLater {
            sidebarSelection = item
            Task { @MainActor in rest() }
            return
        }
        #endif
        sidebarSelection = item
        rest()
    }

    /// Keeps the open thread when it belongs to the new sidebar item; otherwise clears it.
    func sidebarChanged() {
        // Routines (and anything else new) keep no thread open: the default case clears it.
        switch (sidebarSelection, selection) {
        case (_, nil):
            break
        case (.bot(let botID), .new(let newBot)) where botID == newBot:
            break
        case (.bot(let botID), .thread(let id)) where threads[id]?.bot == botID && threads[id]?.isInRoutines != true:
            break
        case (.archived, .thread(let id)) where threads[id]?.archived == true:
            break
        case (.routines, .thread(let id)) where routineSelection != nil && threads[id]?.routine == routineSelection:
            // A run opened from its routine's recent runs.
            break
        default:
            selection = nil
        }
    }

    func startNewThread(bot botID: String? = nil) {
        let target = botID ?? currentBotID ?? PinguDefaults.chiefOfStaff
        show(.bot(target)) { [self] in
            selection = .new(target)
            composerFocusRequest += 1
            requestDetail()
        }
    }

    /// Asks the iPhone to show the chat column, and closes the sheets, alert and dialog that would cover it.
    private func requestDetail() {
        showingSettings = false
        editingBotID = nil
        renamingThread = nil
        deletingThread = nil
        detailRequest += 1
    }

    func selectBot(at index: Int) {
        guard bots.indices.contains(index) else { return }
        selectSidebar(.bot(bots[index].id))
    }

    /// Opens a thread from a notification, the menu bar or Questions, with its bot's list beside it.
    func openThread(_ id: String) {
        showMainWindow?()
        if let thread = threads[id] {
            markRecent(id)
            navigate(to: thread)
        } else {
            Task {
                // A list from the start catches deltas that arrive during the fetch. One kept from an earlier
                // open whose fetch failed already holds the streamed text: it stays.
                if messages[id] == nil { seedList(id) }
                markRecent(id)
                let version = threadVersion[id, default: 0]
                let detail: ThreadDetail
                messages.list(id).heldMessages = [:]
                do {
                    detail = try await api.thread(id, limit: Self.pageSize)
                } catch {
                    let gone = (error as? APIError)?.status == 404
                    if gone {
                        messages[id] = nil
                        recentThreadIDs.removeAll { $0 == id }
                        dropLiveText(for: id)
                    } else {
                        // Keep the text already streamed for it: the list stays (it is merged with the
                        // server's when the thread loads), and only an empty one is dropped.
                        flushDeltas()
                        if messages[id]?.isEmpty ?? true {
                            messages[id] = nil
                            recentThreadIDs.removeAll { $0 == id }
                        }
                    }
                    showToast(gone ? "That thread was deleted" : "Couldn't open that thread")
                    return
                }
                flushDeltas()
                applyThread(detail.thread, ifVersion: version)
                applyNewestPage(id, detail)
                navigate(to: detail.thread)
            }
        }
    }

    private func navigate(to thread: ChatThread) {
        if thread.isInRoutines, !thread.archived, let routine = thread.routine {
            openRun(thread.id, routine: routine)
            return
        }
        let leavingRoutine = routineSelection != nil
        routineSelection = nil
        show(thread.archived ? .archived : .bot(thread.bot), restLater: leavingRoutine) { [self] in
            selection = .thread(thread.id)
            requestDetail()
        }
    }

    func chatClosed(_ id: String) {
        if keepUnreadID == id { keepUnreadID = nil }
    }

    // MARK: Loading

    /// Refreshes everything. A request that arrives while a refresh is running isn't dropped:
    /// it runs once more when the current one finishes, so nothing before the stream opened is missed.
    /// Callers wait for the whole thing, including a queued rerun, without a second refresh
    /// ever running alongside the first.
    func refreshAll() async {
        guard !needsServerURL else { return }
        if let running = refreshTask {
            refreshQueued = true
            await running.value
            return
        }
        let task = Task {
            repeat {
                refreshQueued = false
                await refreshOnce()
            } while refreshQueued
            refreshTask = nil
        }
        refreshTask = task
        await task.value
    }

    private func refreshOnce() async {
        let api = self.api
        let generation = apiGeneration
        let botVersionAtStart = botVersion
        touchedDuringRefresh = []
        deletedDuringRefresh = []
        fetchingSnapshot = true
        defer { fetchingSnapshot = false }
        do {
            async let botsRequest = api.bots()
            async let allRequest = api.threads(bot: nil, limit: 200)
            async let inboxRequest = api.inbox()
            let (newBots, all, inbox) = try await (botsRequest, allRequest, inboxRequest)
            var fresh: [String: ChatThread] = [:]
            for t in all { fresh[t.id] = t }
            for t in inbox { fresh[t.id] = t }
            if case .bot(let botID) = sidebarSelection, let list = try? await api.threads(bot: botID, limit: 100) {
                for t in list { fresh[t.id] = t }
            }
            // The open routine's runs, which may be older than the 200 newest threads.
            if sidebarSelection == .routines, let routineID = routineSelection, routineRunsFetched.contains(routineID),
               let list = try? await api.threads(routine: routineID, limit: 20) {
                for t in list where t.routine == routineID { fresh[t.id] = t }
            }
            guard generation == apiGeneration else { return }
            if !newBots.isEmpty {
                let held = Dictionary(bots.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                bots = newBots.map { fresh in
                    guard botVersion[fresh.id] != botVersionAtStart[fresh.id], let kept = held[fresh.id] else { return fresh }
                    return kept
                }
            }
            #if DEBUG
            applyDebugBotOverrides()
            #endif
            threads = mergeSnapshot(fresh)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "PinguDebugRoutines") {
                for thread in ChatThread.samples { threads[thread.id] = thread }
            }
            if UserDefaults.standard.bool(forKey: "PinguDebugRows") { applyDebugRows() }
            if UserDefaults.standard.bool(forKey: "PinguDebugChat") {
                // Screenshots: a local sample chat, opened once. Its thread goes in the list too: without it the
                // chat opens with no title or bot, and `sidebarChanged()` closes a thread it can't find.
                let sampleID = ChatMessage.sampleThreadID
                if threads[sampleID] == nil, let sample = ChatThread.samples.first(where: { $0.id == sampleID }) {
                    threads[sampleID] = sample
                }
                if messages[ChatMessage.sampleThreadID] == nil, UserDefaults.standard.double(forKey: "PinguDebugChatDelay") == 0 {
                    messages[ChatMessage.sampleThreadID] = ChatMessage.samples
                }
                if selection == nil {
                    sidebarSelection = .bot(PinguDefaults.chiefOfStaff)
                    selection = .thread(ChatMessage.sampleThreadID)
                }
            }
            if let id = UserDefaults.standard.string(forKey: "PinguDebugOpenThread"), !Self.debugOpenedThread {
                Self.debugOpenedThread = true
                openThread(id)
            }
            let reopen = UserDefaults.standard.double(forKey: "PinguDebugReopen")
            if let id = UserDefaults.standard.string(forKey: "PinguDebugOpenThread"), reopen > 0, !Self.debugReopened {
                Self.debugReopened = true
                Task {
                    try? await Task.sleep(for: .seconds(reopen))
                    openThread(id)
                }
            }
            #endif
            hasLoadedOnce = true
            // The first answer after the restart means the update is over, even if the status event was missed.
            if updatingStreamDropped, connection == .connected { setServerUpdating(false) }
            cacheOnlyIDs = []
            refreshFailures = 0
            refreshFailure = nil
            scheduleCacheSave()
            updateBadge()
            // Opened from the cache, its auto mark-as-read waited for live data.
            if let id = deferredMarkReadID {
                deferredMarkReadID = nil
                if selectedThreadID == id, isWindowFocused { autoMarkRead(id) }
            }
        } catch {
            // The connection footer says when the server is out of reach. A first load that fails
            // while the stream is up is retried quietly, and reported once it fails twice.
            if generation == apiGeneration, !hasLoadedOnce {
                refreshFailures += 1
                refreshFailure = Self.describe(error)
                updateConnectionProblem()
                scheduleRefreshRetry()
            }
        }
        fetchingSnapshot = false
        if sidebarSelection == .archived { await loadArchived() }
        // Elsewhere too: the server's `unread` counts give the Routines dot its first value.
        await loadRoutines(force: sidebarSelection == .routines)
        guard generation == apiGeneration else { return }
        await loadQuestions()
        await loadLogins()
        if let info = try? await api.models() {
            if !info.models.isEmpty { models = info.models }
            if !info.efforts.isEmpty { efforts = info.efforts }
        }
        if let h = try? await api.health() {
            health = h
            if generation == apiGeneration { applyHealthDraining(h) }
        }
        if let selected = selectedThreadID { await loadThread(selected, join: false) }
    }

    /// Combines a fetched snapshot with what events brought in while it was in flight.
    /// The later `updatedAt` wins (the snapshot on a tie, unless touched meanwhile), threads touched during the fetch
    /// survive even if the snapshot lacks them, and ones deleted meanwhile stay deleted.
    private func mergeSnapshot(_ snapshot: [String: ChatThread]) -> [String: ChatThread] {
        var merged = snapshot
        for (id, current) in threads {
            // A copy read from the cache never outranks the server's list, and never survives it.
            if !hasLoadedOnce, cacheOnlyIDs.contains(id), !touchedDuringRefresh.contains(id), id != selectedThreadID { continue }
            if let incoming = snapshot[id] {
                // updatedAt doesn't move for PATCHes or status changes, so a thread an event or
                // edit touched during the fetch keeps its copy on a tie.
                if current.updatedAt > incoming.updatedAt
                    || (touchedDuringRefresh.contains(id) && current.updatedAt >= incoming.updatedAt) {
                    merged[id] = current
                }
            } else if touchedDuringRefresh.contains(id) || (id == selectedThreadID && !deletedDuringRefresh.contains(id)) {
                merged[id] = current
            }
        }
        for id in deletedDuringRefresh { merged[id] = nil }
        return merged
    }

    /// Stores a thread unless a newer copy is already held. Pass the `threadVersion` read
    /// before the request; if an event or edit changed the thread since, the response is stale.
    @discardableResult
    private func applyThread(_ thread: ChatThread, ifVersion version: Int? = nil) -> Bool {
        if let version, threadVersion[thread.id, default: 0] != version { return false }
        // A copy from the cache is provisional: the server's wins whatever its date.
        if let current = threads[thread.id], !cacheOnlyIDs.contains(thread.id), current.updatedAt > thread.updatedAt { return false }
        threads[thread.id] = thread
        noteTouched(thread.id)
        threadWentLive(thread.id)
        return true
    }

    /// A thread read from the cache now has a live copy; the auto mark-as-read it waited for can run.
    private func threadWentLive(_ id: String) {
        guard cacheOnlyIDs.remove(id) != nil, deferredMarkReadID == id else { return }
        deferredMarkReadID = nil
        if selectedThreadID == id, isWindowFocused { autoMarkRead(id) }
    }

    private func noteTouched(_ id: String) {
        guard fetchingSnapshot else { return }
        touchedDuringRefresh.insert(id)
        deletedDuringRefresh.remove(id)
    }

    func loadThreads(bot botID: String) async {
        let versions = threadVersion
        guard let list = try? await api.threads(bot: botID, limit: 100) else { return }
        let ids = Set(list.map(\.id))
        if list.count < 100 {
            let stale = threads.values
                .filter { $0.bot == botID && $0.isListed && !ids.contains($0.id) && $0.id != selectedThreadID }
                .map(\.id)
            for id in stale { threads[id] = nil }
        }
        for t in list { applyThread(t, ifVersion: versions[t.id, default: 0]) }
        updateBadge()
    }

    /// Fetches the archived threads, newest first (up to 100).
    func loadArchived() async {
        guard let list = try? await api.threads(bot: nil, archived: "true", limit: 100) else {
            // Not connected: the connection card says so, and the list loads once it is back.
            if connection == .connected {
                showToast("Couldn't load archived threads")
                archivedLoaded = true
            }
            return
        }
        archivedFetched = list.sorted { $0.updatedAt > $1.updatedAt }
        // Selecting a row opens it straight away, so it must be known before the chat loads.
        for thread in list where threads[thread.id] == nil { threads[thread.id] = thread }
        archivedLoaded = true
    }

    /// Fetches the routines. A fetch that's running answers every caller, and one that just
    /// finished answers them too unless `force` is set.
    func loadRoutines(force: Bool = false) async {
        if let running = routinesTask {
            await running.value
            return
        }
        if !force, let at = routinesFetchedAt, Date().timeIntervalSince(at) < 5 { return }
        let generation = apiGeneration
        let task = Task {
            await fetchRoutines(generation: generation)
            if generation == apiGeneration { routinesTask = nil }
        }
        routinesTask = task
        await task.value
    }

    private func fetchRoutines(generation: Int) async {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "PinguDebugRoutines") {
            routines = Routine.samples
            routinesError = nil
            routinesUnsupported = false
            routinesLoaded = true
            routinesFetchedAt = Date()
            return
        }
        #endif
        do {
            let list = try await api.routines()
            guard generation == apiGeneration else { return }
            routines = list
            routinesError = nil
            routinesUnsupported = false
        } catch {
            // A cancelled fetch (the server changed) says nothing about the routines.
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            guard generation == apiGeneration else { return }
            if (error as? APIError)?.status == 404 {
                // An older server: not an error, the routines arrive once it is updated.
                routinesUnsupported = true
                routinesError = nil
            } else if connection == .connected {
                // The stream is up but this request failed: that is the failure.
                routinesError = Self.describe(error)
            } else {
                // Still connecting (or out of reach): the loader, or the connection problem once it
                // is certain, says so. The routines load again when the connection is up.
                return
            }
        }
        routinesLoaded = true
        routinesFetchedAt = Date()
    }

    /// Opens the last thread a routine started: the bot's list (Leads opens if needed) with
    /// the thread selected, fetching the thread first if this device doesn't hold it yet.
    func openLastThread(of routine: Routine) {
        guard let id = routine.lastThreadId else { return }
        openThread(id)
    }

    // MARK: Routine runs (server 1.30.0)

    /// Whether the server lists routine runs: it sends `unread` on every routine. An older one keeps Open Last Thread.
    func listsRuns(_ routine: Routine) -> Bool { routine.unread != nil }

    /// A routine's recent runs, promoted or not, newest first: at most 20.
    func routineRuns(_ routineID: String) -> [ChatThread] {
        Array(threads.values.filter { $0.routine == routineID && !$0.archived }
            .sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
            .prefix(20))
    }

    /// The routine row's dot: one of its runs still in Routines is unread. Until its runs are fetched, the server's
    /// count stands in for the runs this device doesn't hold.
    func routineHasUnread(_ routine: Routine) -> Bool {
        if threads.values.contains(where: { $0.routine == routine.id && $0.isInRoutines && $0.unread && !$0.archived }) { return true }
        return !routineRunsFetched.contains(routine.id) && (routine.unread ?? 0) > 0
    }

    /// The Routines destination's dot: any run still in Routines is unread.
    var routinesHaveUnread: Bool {
        threads.values.contains { $0.isInRoutines && $0.unread && !$0.archived } || routines.contains { routineHasUnread($0) }
    }

    /// Fetches a routine's recent runs into the thread list, so rows open at once and SSE keeps them current.
    func loadRoutineRuns(_ routineID: String) async {
        let generation = apiGeneration
        let first = !routineRunsFetched.contains(routineID)
        if first { routineRunsLoading.insert(routineID) }
        defer { if generation == apiGeneration { routineRunsLoading.remove(routineID) } }
        let versions = threadVersion
        guard let list = try? await api.threads(routine: routineID, limit: 20), generation == apiGeneration else { return }
        // An older server ignores `routine` and lists every thread: only the routine's own count.
        for thread in list where thread.routine == routineID {
            applyThread(thread, ifVersion: versions[thread.id, default: 0])
        }
        routineRunsFetched.insert(routineID)
        updateBadge()
    }

    /// Opens a run inside Routines, beside its routine (Back returns to it), wherever it was asked from.
    func openRun(_ id: String, routine routineID: String) {
        markRecent(id)
        if sidebarSelection == .routines, routineSelection == routineID {
            selection = .thread(id)
            requestDetail()
            return
        }
        let entering = sidebarSelection != .routines
        show(.routines, restLater: entering) { [self] in
            if routineSelection != routineID { routineSelection = routineID }
            #if os(iOS)
            Task { @MainActor in
                self.selection = .thread(id)
                self.requestDetail()
            }
            #else
            selection = .thread(id)
            requestDetail()
            #endif
        }
    }

    func loadThread(_ id: String, join: Bool = true) async {
        #if DEBUG
        if id == ChatMessage.sampleThreadID, UserDefaults.standard.bool(forKey: "PinguDebugChat") {
            // `-PinguDebugChatDelay 2` hands over the sample messages two seconds after the chat opens,
            // like a slow load.
            let delay = UserDefaults.standard.double(forKey: "PinguDebugChatDelay")
            if delay > 0, messages[id] == nil {
                loadingThreadIDs.insert(id)
                try? await Task.sleep(for: .seconds(delay))
                messages[id] = ChatMessage.samples
                loadingThreadIDs.remove(id)
            }
            return
        }
        if id.hasPrefix("thr_row"), UserDefaults.standard.bool(forKey: "PinguDebugRows") { return }
        if id == "thr_dbg1", UserDefaults.standard.bool(forKey: "PinguDebugRoutines") {
            // A child thread of the sample chat, for the "From …" link.
            let now = Date()
            messages[id] = [
                ChatMessage(id: "dbg_c1", threadId: id, role: .user, text: "Draft the release notes for this week's changes.", createdAt: now.addingTimeInterval(-600)),
                ChatMessage(id: "dbg_c2", threadId: id, role: .assistant, text: "The draft is ready and covers **three** changes: the scheduling fix, faster uploads and the new `--dry-run` flag.", createdAt: now.addingTimeInterval(-540)),
            ]
            return
        }
        #endif
        await loadNewest(id, join: join)
    }

    func loadNewest(_ id: String, join: Bool) async {
        if let running = threadLoads[id] {
            await waitForLoad(id, running)
            if join { return }
        }
        let task = Task { await fetchNewest(id) }
        threadLoads[id] = task
        await waitForLoad(id, task)
        if threadLoads[id] == task { threadLoads[id] = nil }
    }

    private func waitForLoad(_ id: String, _ task: Task<Void, Never>) async {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor in
                if self.selectedThreadID != id { task.cancel() }
            }
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled
    }

    private func fetchNewest(_ id: String) async {
        loadingThreadIDs.insert(id)
        defer { loadingThreadIDs.remove(id) }
        if messages[id] == nil { seedList(id) }
        markRecent(id)
        let generation = apiGeneration
        #if DEBUG
        let legacy = UserDefaults.standard.bool(forKey: "PinguDebugLegacyFetch")
        #else
        let legacy = false
        #endif
        for attempt in 0..<(legacy ? 1 : Self.loadAttempts) {
            let version = threadVersion[id, default: 0]
            messages.list(id).heldMessages = [:]
            do {
                let detail = try await api.thread(id, limit: legacy ? nil : Self.pageSize, timeout: legacy ? nil : Self.loadTimeout,
                                                  freshConnection: attempt > 0)
                guard generation == apiGeneration else { return }
                flushDeltas()
                applyThread(detail.thread, ifVersion: version)
                applyNewestPage(id, detail)
                updateBadge()
                return
            } catch let error as APIError where error.status == 404 {
                guard generation == apiGeneration else { return }
                removeThread(id)
                return
            } catch is APIError {
                return
            } catch is DecodingError {
                return
            } catch {
                guard generation == apiGeneration, !Self.isCancellation(error) else { return }
                #if DEBUG
                DebugLog.note("thread.fetch.retry", ["thread": id, "attempt": attempt, "error": Self.describe(error)])
                #endif
            }
        }
    }

    private static let loadAttempts = 3
    private static let loadTimeout: TimeInterval = 10

    private func fetchPage(_ id: String, before: String? = nil, through: String? = nil) async throws -> ThreadDetail {
        do {
            return try await api.thread(id, limit: Self.pageSize, before: before, through: through, timeout: Self.loadTimeout)
        } catch {
            guard !(error is APIError), !(error is DecodingError), !Self.isCancellation(error) else { throw error }
            return try await api.thread(id, limit: Self.pageSize, before: before, through: through, timeout: Self.loadTimeout,
                                        freshConnection: true)
        }
    }

    func showStoredMessages(_ id: String) -> Bool {
        if messages[id] == nil, pageCache.contains(where: { $0.threadID == id }) { seedList(id) }
        return messages[id]?.isEmpty == false
    }

    private func seedList(_ id: String) {
        let live = adoptLiveText(for: id)
        guard let cached = pageCache.first(where: { $0.threadID == id }), !cached.messages.isEmpty else {
            messages[id] = live
            return
        }
        let have = Set(cached.messages.map(\.id))
        messages[id] = cached.messages + live.filter { !have.contains($0.id) }
        let list = messages.list(id)
        list.hasOlder = cached.hasOlder
        list.fromCache = true
        list.cachedIDs = have
    }

    private func applyNewestPage(_ id: String, _ detail: ThreadDetail) {
        let list = messages.list(id)
        let local = messages[id] ?? []
        let active = detail.thread.status.isActive
        let merged = list.dropOlder
            ? (items: Self.merge(local: local, fetched: detail.messages, active: active, cached: list.cachedIDs),
               hasOlder: detail.hasMore ?? false)
            : Self.mergePage(local: local, localHasOlder: list.hasOlder, fetched: detail.messages, hasMore: detail.hasMore,
                             active: active, cached: list.cachedIDs)
        list.dropOlder = false
        let held = list.heldMessages.values
        list.heldMessages = [:]
        messages[id] = merged.items
        list.hasOlder = merged.hasOlder
        list.fromCache = false
        list.cachedIDs.subtract(detail.messages.map(\.id))
        if let items = messages[id] {
            for message in held where items.contains(where: { $0.id == message.id }) {
                upsertMessage(message, completed: true)
            }
        }
        notePage(id)
    }

    func loadOlder(_ id: String, force: Bool = false) async {
        let list = messages.list(id)
        guard list.isPresent, list.hasOlder, !list.loadingOlder, !list.fromCache, force || !list.olderBackingOff,
              let oldest = list.items.first(where: { !$0.isPending }) else { return }
        list.loadingOlder = true
        defer { list.loadingOlder = false }
        let generation = apiGeneration
        do {
            let detail = try await fetchPage(id, before: oldest.id)
            list.olderFailedAt = nil
            guard generation == apiGeneration, let current = messages[id], current.first?.id == oldest.id else { return }
            let have = Set(current.map(\.id))
            list.olderPageAt = .now
            messages[id] = detail.messages.filter { !have.contains($0.id) } + current
            list.hasOlder = detail.hasMore ?? false
        } catch let error as APIError where error.status == 404 {
            guard generation == apiGeneration else { return }
            list.olderFailedAt = .now
            list.dropOlder = true
            await loadNewest(id, join: false)
        } catch {
            list.olderFailedAt = .now
        }
    }

    @discardableResult
    func loadThrough(_ id: String, messageID: String) async -> Bool {
        if messages[id]?.contains(where: { $0.id == messageID }) == true { return true }
        guard messages.list(id).hasOlder || messages[id] == nil else { return false }
        let generation = apiGeneration
        let version = threadVersion[id, default: 0]
        messages.list(id).heldMessages = [:]
        do {
            let detail = try await fetchPage(id, through: messageID)
            guard generation == apiGeneration else { return false }
            flushDeltas()
            applyThread(detail.thread, ifVersion: version)
            applyNewestPage(id, detail)
        } catch let error as APIError where error.status == 404 {
            guard generation == apiGeneration else { return false }
            await loadNewest(id, join: false)
        } catch {
        }
        return messages[id]?.contains(where: { $0.id == messageID }) == true
    }

    /// Server list wins; keeps optimistic sends, newer streamed text and messages that
    /// arrived over the event stream after the snapshot.
    static func merge(local: [ChatMessage], fetched: [ChatMessage], active: Bool, cached: Set<String> = []) -> [ChatMessage] {
        var result = fetched
        let fetchedIDs = Dictionary(fetched.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        let latest = fetched.last?.createdAt ?? .distantPast
        for message in local {
            if let index = fetchedIDs[message.id] {
                if active, message.role == .assistant, !cached.contains(message.id), message.text.count > result[index].text.count {
                    result[index].text = message.text
                }
            } else if cached.contains(message.id) {
                continue
            } else if message.isPending || message.createdAt >= latest {
                if message.isPending, result.contains(where: { $0.role == .user && $0.text == message.text && $0.createdAt >= message.createdAt.addingTimeInterval(-60) }) {
                    continue
                }
                result.append(message)
            }
        }
        return result
    }

    static func mergePage(local: [ChatMessage], localHasOlder: Bool, fetched: [ChatMessage], hasMore: Bool?, active: Bool,
                          cached: Set<String> = []) -> (items: [ChatMessage], hasOlder: Bool) {
        guard hasMore == true, let first = fetched.first else {
            return (merge(local: local, fetched: fetched, active: active, cached: cached), false)
        }
        let join = fetched.first(where: { !$0.isBareNoReply }) ?? first
        guard let overlap = local.firstIndex(where: { $0.id == join.id }) else {
            return (merge(local: local, fetched: fetched, active: active, cached: cached), true)
        }
        let older = local[..<overlap].filter { !$0.isPending && $0.createdAt <= first.createdAt }
        let rest = merge(local: Array(local[overlap...]), fetched: fetched, active: active, cached: cached)
        return (older + rest, older.isEmpty ? true : localHasOlder)
    }

    // MARK: Message list cache

    /// Marks a thread's message list as freshly used and drops lists beyond the newest few.
    private func markRecent(_ id: String) {
        recentThreadIDs.removeAll { $0 == id }
        recentThreadIDs.insert(id, at: 0)
        guard recentThreadIDs.count > Self.maxCachedLists else { return }
        let keep = recentThreadIDs.prefix(Self.maxCachedLists)
        var kept = Array(keep)
        for old in recentThreadIDs.dropFirst(Self.maxCachedLists) {
            let busy = old == selectedThreadID
                || loadingThreadIDs.contains(old)
                || messages[old]?.contains(where: \.isPending) == true
                || threads[old]?.status.isActive == true
            if busy {
                kept.append(old)
            } else {
                messages[old] = nil
            }
        }
        recentThreadIDs = kept
    }

    // MARK: Events

    private func connectEvents(continuingOutage: Bool = false) {
        eventsTask?.cancel()
        guard !needsServerURL else {
            eventsTask = nil
            outageStart = nil
            connection = .idle
            updateConnectionProblem()
            return
        }
        let api = self.api
        // A fresh start (launch, Retry, network back, long away) is judged afresh: the loader shows
        // until `ConnectionRules` says the server really can't be reached. Gaining focus while already
        // offline just tries again, keeping the outage as it was.
        if !(continuingOutage && outageStart != nil) {
            outageStart = Date()
            outageFailures = 0
            lastFailure = nil
        }
        eventsTask = Task {
            var attempt = 0
            while !Task.isCancelled {
                connection = .connecting(attempt: attempt)
                var opened = false
                var message = "Connection closed"
                do {
                    for try await item in api.eventStream() {
                        switch item {
                        case .open:
                            opened = true
                            attempt = 0
                            outageStart = nil
                            outageFailures = 0
                            lastFailure = nil
                            refreshFailures = 0
                            // Reconnected: if this server was updating, the next status or refresh says whether it is
                            // over. A server that is still draining resends draining:true, which resets this; one
                            // that restarted into an older version never will, so the give-up timer keeps running.
                            if serverUpdating { updatingStreamDropped = true }
                            connection = .connected
                            streamDidConnect?()
                            Task { await self.refreshAll() }
                            if !pushActive { Task { await self.registerDevice() } }
                        case .event(let event):
                            handle(event)
                        }
                    }
                } catch {
                    message = Self.describe(error)
                }
                if Task.isCancelled { return }
                // A stream that was up and dropped starts a new outage now, not when it opened.
                // The drop itself isn't a failed attempt, so a quick server restart isn't an outage.
                if opened {
                    outageStart = Date()
                    outageFailures = 0
                } else {
                    outageFailures += 1
                }
                lastFailure = message
                // A stream that drops during a drain is the restart. Wait for it quietly, for a while.
                if serverUpdating {
                    updatingStreamDropped = true
                    armUpdatingGiveUp()
                }
                attempt = opened ? 1 : attempt + 1
                let delay = min(30, pow(2, Double(attempt - 1))) * Double.random(in: 0.85...1.15)
                connection = .offline(message: message, retryAt: Date().addingTimeInterval(delay))
                updateConnectionProblem()
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    // MARK: Connection problem

    /// Recomputes `connectionProblem` from `ConnectionRules` and arms a timer for the moment the
    /// time rule would confirm it.
    private func updateConnectionProblem() {
        var problem: String?
        if serverUpdating {
            // Updating is not a problem: the restart's dropped stream and failed attempts are expected.
        } else if needsServerURL {
        } else if connection == .connected {
            // The stream is up, so only a first load that keeps failing is a problem.
            if !hasLoadedOnce, refreshFailures >= 2 { problem = refreshFailure ?? "Server isn't answering." }
        } else if ConnectionRules.isConfirmed(failures: outageFailures, outageStart: outageStart, now: Date(), networkUnavailable: networkUnavailable) {
            problem = networkUnavailable ? "No network connection." : (lastFailure ?? "Server isn't answering.")
        }
        if problem != connectionProblem { connectionProblem = problem }
        problemTimer?.cancel()
        problemTimer = nil
        if problem == nil, !serverUpdating, connection != .connected, let start = outageStart {
            let wait = start.addingTimeInterval(ConnectionRules.seconds + 0.05).timeIntervalSinceNow
            problemTimer = Task {
                try? await Task.sleep(for: .seconds(max(0, wait)))
                if !Task.isCancelled { updateConnectionProblem() }
            }
        }
    }

    // MARK: Server updating

    /// `server.status` and `/api/health` are the only things that turn it on. It turns off when the
    /// server says it is no longer draining, or when the first refresh succeeds after the stream
    /// dropped and came back (the restart). Old servers never send either, so it never turns on.
    private func setServerUpdating(_ updating: Bool) {
        if updating {
            serverUpdating = true
            // A fresh drain: a drop from here on is its restart.
            if connection == .connected { updatingStreamDropped = false }
            // The stream is already down (the status came from the health check): start the clock.
            if connection != .connected { armUpdatingGiveUp() }
        } else {
            #if DEBUG
            if debugServerUpdating { return }
            #endif
            updatingGiveUpTask?.cancel()
            updatingGiveUpTask = nil
            updatingStreamDropped = false
            serverUpdating = false
        }
    }

    private func applyHealthDraining(_ health: Health) {
        guard let draining = health.draining else { return }
        if draining {
            setServerUpdating(true)
        } else if serverUpdating, connection == .connected {
            setServerUpdating(false)
        }
    }

    /// About three minutes of failed reconnects ends "updating"; the normal outage rules then apply.
    private func armUpdatingGiveUp() {
        guard updatingGiveUpTask == nil else { return }
        updatingGiveUpTask = Task {
            try? await Task.sleep(for: Self.updatingGiveUp)
            guard !Task.isCancelled else { return }
            updatingGiveUpTask = nil
            if connection != .connected || updatingStreamDropped { setServerUpdating(false) }
        }
    }

    /// After a failed first load with the stream up, try again every few seconds without a word.
    private func scheduleRefreshRetry() {
        guard refreshRetryTask == nil, connection == .connected else { return }
        refreshRetryTask = Task {
            try? await Task.sleep(for: .seconds(5))
            // Whoever cancelled this has already cleared or replaced the handle.
            guard !Task.isCancelled else { return }
            refreshRetryTask = nil
            if !Task.isCancelled, !hasLoadedOnce, connection == .connected { await refreshAll() }
        }
    }

    /// Watches the network path: "no network" is certain at once, and coming back retries at once.
    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let unavailable = path.status == .unsatisfied
            Task { @MainActor in self?.networkPathChanged(unavailable: unavailable) }
        }
        monitor.start(queue: DispatchQueue(label: "\(PinguDefaults.bundleID).path", qos: .utility))
        pathMonitor = monitor
    }

    private func networkPathChanged(unavailable: Bool) {
        guard unavailable != networkUnavailable else { return }
        networkUnavailable = unavailable
        // "No network connection." is certain at once and wins over a waiting-for-restart state.
        if unavailable { setServerUpdating(false) }
        if !unavailable, connection != .connected {
            reconnectNow()
        } else {
            updateConnectionProblem()
        }
    }

    // MARK: Cache

    /// Shows the last list at launch (or after switching servers) until live data replaces it.
    private func loadCache() {
        #if DEBUG
        if Self.debugSampleRun { return }
        #endif
        guard let snapshot = ThreadCache.load(server: serverURLString) else { return }
        if !snapshot.bots.isEmpty { bots = snapshot.bots }
        // Whatever was running when the file was written isn't known to be running now.
        let cached = snapshot.threads.filter { !$0.archived }.map { thread -> ChatThread in
            var idle = thread
            if idle.status.isActive { idle.status = .idle }
            return idle
        }
        threads = Dictionary(cached.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        cacheOnlyIDs = Set(threads.keys)
    }

    private func loadPageCache() {
        #if DEBUG
        let defaults = UserDefaults.standard
        if (Self.debugSampleRun && !defaults.bool(forKey: "PinguDebugPageCache")) || defaults.bool(forKey: "PinguDebugNoPageCache") { return }
        #endif
        let server = ThreadCache.key(serverURLString)
        pageCacheServer = server
        pageCache = []
        MessagePageCache.loadInBackground(server: server) { [weak self] pages in
            guard let self, self.pageCacheServer == server else { return }
            let held = Set(self.pageCache.map(\.threadID))
            self.pageCache += pages.filter { !held.contains($0.threadID) }
            if self.pageCache.count > MessagePageCache.maxThreads {
                self.pageCache.removeLast(self.pageCache.count - MessagePageCache.maxThreads)
            }
            for id in self.loadingThreadIDs where self.messages[id]?.isEmpty == true && !held.contains(id) {
                self.messages[id] = nil
                self.seedList(id)
            }
            #if DEBUG
            DebugLog.note("pages.loaded", ["count": pages.count])
            #endif
        }
    }

    private func notePage(_ id: String) {
        guard !pageCacheServer.isEmpty, let items = messages[id], !items.isEmpty else { return }
        let page = MessagePageCache.page(threadID: id, items: items, hasOlder: messages.list(id).hasOlder)
        pageCache.removeAll { $0.threadID == id }
        pageCache.insert(page, at: 0)
        if pageCache.count > MessagePageCache.maxThreads { pageCache.removeLast(pageCache.count - MessagePageCache.maxThreads) }
        pageCacheDirty = true
        guard pageCacheSaveTask == nil else { return }
        pageCacheSaveTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            pageCacheSaveTask = nil
            savePages(wait: false)
        }
    }

    private func savePages(wait: Bool) {
        pageCacheSaveTask?.cancel()
        pageCacheSaveTask = nil
        guard !pageCacheServer.isEmpty, !pageCache.isEmpty || pageCacheDirty else { return }
        var changed = pageCacheDirty
        for index in pageCache.indices {
            let id = pageCache[index].threadID
            let list = messages.list(id)
            guard list.isPresent, !list.fromCache, !list.items.isEmpty else { continue }
            let fresh = MessagePageCache.page(threadID: id, items: list.items, hasOlder: list.hasOlder)
            if fresh.messages != pageCache[index].messages || fresh.hasOlder != pageCache[index].hasOlder {
                pageCache[index] = fresh
                changed = true
            }
        }
        guard changed else { return }
        pageCacheDirty = false
        MessagePageCache.save(PageSnapshot(server: pageCacheServer, pages: pageCache), wait: wait)
    }

    /// Only live data is ever saved, never what was read from the cache.
    private func cacheSnapshot() -> ThreadCacheSnapshot? {
        guard hasLoadedOnce else { return nil }
        #if DEBUG
        if Self.debugSampleRun { return nil }
        #endif
        let list = threads.values.filter { !$0.archived }.sorted(by: Self.order).prefix(ThreadCache.maxThreads)
        return ThreadCacheSnapshot(server: ThreadCache.key(serverURLString), savedAt: Date(), bots: bots, threads: Array(list))
    }

    /// At most one write every few seconds, however often threads change; encoded and written off the main thread.
    private func scheduleCacheSave() {
        guard hasLoadedOnce else { return }
        cacheDirty = true
        guard cacheSaveTask == nil else { return }
        cacheSaveTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            cacheSaveTask = nil
            if let snapshot = cacheSnapshot() {
                cacheDirty = false
                ThreadCache.save(snapshot)
            }
        }
    }

    /// For the app going to the background or quitting: written before returning.
    func saveCacheNow() {
        savePages(wait: true)
        cacheSaveTask?.cancel()
        cacheSaveTask = nil
        guard cacheDirty, let snapshot = cacheSnapshot() else { return }
        cacheDirty = false
        ThreadCache.save(snapshot, wait: true)
    }

    #if DEBUG
    /// Screenshots: `-PinguDebugBotOverride <file.json>` with `{"chief-of-staff":{"name":"Test Name","emoji":"🦊","photo":"/tmp/p.png"}}`
    /// changes how a bot looks on this device only. Nothing is sent to the server.
    private func applyDebugBotOverrides() {
        // The value is JSON, or the path of a JSON file (a launch argument that looks like a plist is mangled by the system).
        guard let raw = UserDefaults.standard.string(forKey: "PinguDebugBotOverride") else { return }
        let data = raw.hasPrefix("/") ? try? Data(contentsOf: URL(fileURLWithPath: raw)) : Data(raw.utf8)
        guard let data, let overrides = try? JSONDecoder().decode([String: DebugBotOverride].self, from: data) else { return }
        for (id, change) in overrides {
            guard let index = bots.firstIndex(where: { $0.id == id }) else { continue }
            if let name = change.name { bots[index].name = name }
            if let emoji = change.emoji { bots[index].emoji = emoji }
            if let photo = change.photo {
                bots[index].avatarVersion = "debug-" + URL(fileURLWithPath: photo).lastPathComponent
                BotAvatarCache.debugFiles[id] = URL(fileURLWithPath: photo)
            }
        }
    }

    private struct DebugBotOverride: Decodable {
        var name: String?
        var emoji: String?
        var photo: String?
    }

    private static var debugOpenedThread = false
    private static var debugReopened = false

    /// Screenshot runs with sample data neither read nor write the cache.
    private static var debugSampleRun: Bool {
        let defaults = UserDefaults.standard
        return defaults.bool(forKey: "PinguDebugRoutines") || defaults.bool(forKey: "PinguDebugChat") || defaults.bool(forKey: "PinguDebugRows")
            || defaults.string(forKey: "PinguDebugBotOverride") != nil || defaults.string(forKey: "PinguDebugOpenThread") != nil
    }

    /// Sample runs leave the drafts file alone, unless `-PinguDebugDrafts YES` asks for drafts there too
    /// (a draft check that opens a thread with `-PinguDebugOpenThread`).
    private static var debugDraftsOff: Bool { debugSampleRun && !UserDefaults.standard.bool(forKey: "PinguDebugDrafts") }

    /// `-PinguDebugDumpDrafts <path>` writes the drafts in memory and the drafts file as JSON 8 s after launch.
    /// A bare file name goes into Documents (the iPhone app's container).
    private func applyDebugDraftArguments() {
        guard let path = UserDefaults.standard.string(forKey: "PinguDebugDumpDrafts"), !path.isEmpty else { return }
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path)
            : FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(path)
        Task {
            try? await Task.sleep(for: .seconds(8))
            let file = DraftCache.fileURL(server: serverURLString).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "<no file>"
            let info: [String: Any] = ["drafts": drafts, "file": file, "hasLoadedOnce": hasLoadedOnce, "selection": String(describing: selection)]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: url)
            }
        }
    }

    /// Row layout checks (`-PinguDebugRows YES`): only the sample rows, in their current state.
    func applyDebugRows() {
        threads = Dictionary(uniqueKeysWithValues: ChatThread.rowSamples.map { ($0.id, $0) })
    }

    /// Voice note send without a server (`-PinguDebugVoiceFakeSend YES`): writes the request body, minus the audio, to
    /// `-PinguDebugVoicePayloadFile <path>`, answers like the server (status "transcribing"), then sends the
    /// `message.updated` event two seconds later through the same decoder and handler as a real one.
    private func debugFakeSend(text: String, payload: [AttachmentPayload], notes: [PendingAttachment], pending: ChatMessage) async {
        let threadID = pending.threadId
        if let path = UserDefaults.standard.string(forKey: "PinguDebugVoicePayloadFile") {
            let stripped = payload.map { item -> [String: Any] in
                var entry: [String: Any] = ["name": item.name, "mime": item.mime, "dataBase64": "<\(item.dataBase64?.count ?? 0) base64 chars>"]
                if let voice = item.voice { entry["voice"] = ["durationSec": voice.durationSec, "levels": voice.levels] }
                return entry
            }
            let body: [String: Any] = ["text": text, "attachments": stripped]
            if let data = try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        let id = "dbg_sent_\(UUID().uuidString.prefix(6))"
        func json(status: String, transcript: String?) -> Data {
            let attachments = notes.enumerated().map { index, note -> [String: Any] in
                var voice: [String: Any] = ["durationSec": note.voice?.durationSec ?? 0, "levels": note.voice?.levels ?? [], "status": status]
                if let transcript { voice["transcript"] = transcript }
                return ["name": note.name, "mime": note.mime, "path": "/state/attachments/\(threadID)/\(id)-\(index).m4a",
                        "url": "/api/attachments/\(threadID)/\(id)-\(index).m4a", "voice": voice]
            }
            let message: [String: Any] = ["id": id, "threadId": threadID, "role": "user", "text": text,
                                          "createdAt": Date().formatted(.iso8601), "meta": ["source": "steve", "attachments": attachments]]
            return (try? JSONSerialization.data(withJSONObject: message)) ?? Data()
        }
        if let sent = try? JSONDecoder.pingu.decode(ChatMessage.self, from: json(status: "transcribing", transcript: nil)) {
            upsertMessage(sent, completed: false)
            adoptVoiceFiles(notes, sent: sent)
        }
        try? await Task.sleep(for: .seconds(2))
        let transcript = "Hi. Can you check the build on the test Mac and tell me when the voice note work is ready to look at?"
        handle(PinguEvent(ServerEvent(name: "message.updated", data: json(status: "done", transcript: transcript))))
    }
    #endif

    static func describe(_ error: Error) -> String {
        if let interrupted = error as? UploadInterrupted { return describe(interrupted.underlying) }
        if let api = error as? APIError {
            if api.status == 403 { return "Not authorised. Is Tailscale signed in with an account this server allows?" }
            return api.localizedDescription
        }
        if let url = error as? URLError {
            switch url.code {
            case .cannotFindHost, .dnsLookupFailed: return "Can't find the server. Is Tailscale on?"
            case .cannotConnectToHost: return "Server isn't answering."
            case .notConnectedToInternet: return "No network connection."
            case .timedOut: return "Connection timed out."
            default: return url.localizedDescription
            }
        }
        return error.localizedDescription
    }

    /// Events arrive already decoded (see `PinguEvent`), so this only applies them.
    private func handle(_ event: PinguEvent) {
        switch event {
        case .threadUpdated(let thread):
            let old = threads[thread.id]
            applyThreadEvent(thread)
            // A question moved in or out of the list (answered, snoozed, back, new cards, archived).
            if old?.openQuestions != thread.openQuestions || old?.archived != thread.archived
                || questionList.questions.contains(where: { $0.threadId == thread.id }) && old?.title != thread.title {
                scheduleQuestionsRefresh()
            }
            // The Chief of Staff can add bots; reload the list when one we don't know starts a thread.
            if !bots.contains(where: { $0.id == thread.bot }) { Task { await refreshAll() } }
        case .threadDeleted(let id):
            removeThread(id)
            if questionList.questions.contains(where: { $0.threadId == id }) { scheduleQuestionsRefresh() }
        case .message(let message, let completed):
            upsertMessage(message, completed: completed)
            if completed, message.meta?.questions != nil { scheduleQuestionsRefresh() }
        case .messageDeleted(let threadID, let id):
            removeMessage(id, from: threadID)
        case .delta(let delta):
            applyDelta(delta)
        case .serverStatus(let draining):
            setServerUpdating(draining)
        case .botUpdated(let bot):
            applyBot(bot)
        case .accountsLogins(let logins):
            loginsVersion += 1
            setLogins(logins)
        case .artifactUpdated(let artifact):
            artifacts.apply(artifact)
        case .artifactDeleted(let id):
            artifacts.remove(id)
        case .other:
            break
        }
    }

    private func applyThreadEvent(_ thread: ChatThread) {
        let old = threads[thread.id]
        // A fetched parent follows its events (a rename); its own copy in the lists wins from here.
        if fetchedParents[thread.id] != nil { fetchedParents[thread.id] = thread }
        threads[thread.id] = thread
        noteTouched(thread.id)
        bumpVersion(thread.id)
        threadWentLive(thread.id)
        if !thread.status.isActive { dropLiveText(for: thread.id) }
        defer { updateBadge() }
        guard hasLoadedOnce, !thread.archived else { return }
        let becameUnread = thread.unread && old?.unread != true
        let becameNeedsYou = thread.needsYou && old?.needsYou != true
        let finishedNeedingYou = (old?.status.isActive ?? false) && !thread.status.isActive && thread.needsYou
        let alert = becameNeedsYou || finishedNeedingYou
        guard becameUnread || alert else { return }
        if isOnScreen(thread.id) {
            autoMarkRead(thread.id)
        } else if alert && notificationsEnabled && !pushActive {
            // Fallback only: with push registered the server sends the alert, even when the app is closed.
            notifier.post(thread: thread, botName: botName(thread.bot))
        }
    }

    private func bumpVersion(_ id: String) {
        threadVersion[id, default: 0] += 1
    }

    private func dropLiveText(for threadID: String) {
        liveText = liveText.filter { $0.value.threadId != threadID }
    }

    /// Moves buffered streamed text for a thread into message objects for its new list.
    private func adoptLiveText(for threadID: String) -> [ChatMessage] {
        let mine = liveText.filter { $0.value.threadId == threadID }
        guard !mine.isEmpty else { return [] }
        dropLiveText(for: threadID)
        return mine.map { ChatMessage(id: $0.key, threadId: threadID, role: .assistant, text: $0.value.text) }
    }

    private func upsertMessage(_ message: ChatMessage, completed: Bool) {
        // Apply buffered text first so a completed message can't be overwritten by older deltas.
        if pendingDeltas[message.id] != nil {
            pendingDeltas[message.id] = nil
            pendingDeltaOrder.removeAll { $0 == message.id }
        }
        flushDeltas()
        // Only lists that are loaded are kept up to date; opening a thread fetches fresh.
        guard var list = messages[message.threadId] else {
            // No list: keep only the text of a reply that is still streaming.
            if message.role == .assistant {
                if completed {
                    liveText[message.id] = nil
                } else {
                    liveText[message.id] = (message.threadId, message.text)
                }
            }
            return
        }
        if let index = list.firstIndex(where: { $0.id == message.id }) {
            if completed, messages.list(message.threadId).fromCache {
                messages.list(message.threadId).heldMessages[message.id] = message
            }
            var message = message
            if var posts = reactionPosts[message.id] {
                posts.server = message.reactions
                reactionPosts[message.id] = posts
                message.reactions = list[index].reactions
            }
            list[index] = message
            messages.list(message.threadId).cachedIDs.remove(message.id)
        } else if messages.list(message.threadId).hasOlder, let oldest = list.first(where: { !$0.isPending }), message.createdAt < oldest.createdAt {
            return
        } else if message.role == .user, let index = list.firstIndex(where: { $0.isPending && $0.text == message.text }) {
            list[index] = message
        } else if completed, messages.list(message.threadId).fromCache {
            messages.list(message.threadId).heldMessages[message.id] = message
            return
        } else {
            list.append(message)
        }
        messages[message.threadId] = list
    }

    /// Streamed text is buffered and applied at most ~10 times a second, so a fast stream
    /// doesn't re-render (and re-parse) the reply for every token.
    private func applyDelta(_ delta: MessageDelta) {
        guard messages[delta.threadId] != nil else {
            let existing = liveText[delta.messageId]?.text ?? ""
            liveText[delta.messageId] = (delta.threadId, existing + delta.text)
            return
        }
        if var pending = pendingDeltas[delta.messageId] {
            pending.text += delta.text
            pendingDeltas[delta.messageId] = pending
        } else {
            pendingDeltas[delta.messageId] = (delta.threadId, delta.text)
            pendingDeltaOrder.append(delta.messageId)
        }
        guard !deltaFlushScheduled else { return }
        deltaFlushScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            flushDeltas()
        }
    }

    private func flushDeltas() {
        deltaFlushScheduled = false
        guard !pendingDeltas.isEmpty else { return }
        let order = pendingDeltaOrder
        let pending = pendingDeltas
        pendingDeltas = [:]
        pendingDeltaOrder = []
        var updated: [String: [ChatMessage]] = [:]
        for messageID in order {
            guard let delta = pending[messageID],
                  var list = updated[delta.threadId] ?? messages[delta.threadId] else { continue }
            if let index = list.lastIndex(where: { $0.id == messageID }) {
                list[index].text += delta.text
            } else {
                list.append(ChatMessage(id: messageID, threadId: delta.threadId, role: .assistant, text: delta.text))
            }
            updated[delta.threadId] = list
        }
        for (threadID, list) in updated { messages[threadID] = list }
    }

    private func removeThread(_ id: String) {
        archivedFetched.removeAll { $0.id == id }
        fetchedParents[id] = nil
        threads[id] = nil
        cacheOnlyIDs.remove(id)
        messages[id] = nil
        recentThreadIDs.removeAll { $0 == id }
        dropLiveText(for: id)
        if pageCache.contains(where: { $0.threadID == id }) {
            pageCache.removeAll { $0.threadID == id }
            pageCacheDirty = true
            savePages(wait: false)
        }
        bumpVersion(id)
        if fetchingSnapshot {
            deletedDuringRefresh.insert(id)
            touchedDuringRefresh.remove(id)
        }
        if selectedThreadID == id { selection = nil }
        notifier.clear(threadID: id)
        updateBadge()
    }

    private func removeMessage(_ id: String, from threadID: String) {
        pendingDeltas[id] = nil
        pendingDeltaOrder.removeAll { $0 == id }
        liveText[id] = nil
        guard var list = messages[threadID] else { return }
        list.removeAll { $0.id == id }
        messages[threadID] = list
    }

    private func updateBadge() {
        // Until the first load, leave the badge the last push set.
        guard hasLoadedOnce else { return }
        notifier.setBadge(inboxCount)
    }

    // MARK: Actions

    func markRead(_ id: String) {
        keepUnreadID = nil
        guard threads[id]?.unread == true else { return }
        patch(id, ThreadPatch(unread: false)) { $0.unread = false }
        notifier.clear(threadID: id)
    }

    func autoMarkRead(_ id: String) {
        guard keepUnreadID != id else { return }
        // A thread from the cache may already be read elsewhere; wait for live data before touching it.
        if cacheOnlyIDs.contains(id) {
            deferredMarkReadID = id
            return
        }
        markRead(id)
    }

    func markUnread(_ id: String) {
        keepUnreadID = id
        patch(id, ThreadPatch(unread: true)) { $0.unread = true }
    }

    func resolve(_ id: String) {
        patch(id, ThreadPatch(needsYou: false)) { $0.needsYou = false }
        notifier.clear(threadID: id)
    }

    // MARK: Reactions

    func toggleReaction(_ picked: String, messageID: String, in threadID: String) {
        guard let current = messages[threadID]?.first(where: { $0.id == messageID }), current.takesReactions else { return }
        // A pill's own spelling when the emoji is already there with or without U+FE0F, so a pick joins or takes it away.
        let emoji = current.reactions.first { ReactionEmoji.same($0.emoji, picked) }?.emoji ?? picked
        let adding = !current.reactions.contains { $0.emoji == emoji && $0.mine }
        // With no post on its way, the message shows what the server holds: the state to go back to if every post fails.
        reactionPosts[messageID, default: (pending: 0, server: current.reactions)].pending += 1
        setOwnerReaction(emoji, on: adding, messageID: messageID, in: threadID)
        let api = self.api
        let generation = apiGeneration
        Task {
            var saved: [MessageReaction]?
            var failure: Error?
            do {
                saved = try await api.react(threadID: threadID, messageID: messageID, emoji: emoji, remove: !adding).reactions
            } catch {
                failure = error
            }
            guard generation == apiGeneration, var posts = reactionPosts[messageID] else { return }
            if let saved { posts.server = saved }
            posts.pending -= 1
            if let failure { showToast("Couldn't react with \(emoji): \(Self.describe(failure))") }
            guard posts.pending == 0 else {
                reactionPosts[messageID] = posts
                return
            }
            reactionPosts[messageID] = nil
            guard var list = messages[threadID], let index = list.firstIndex(where: { $0.id == messageID }),
                  list[index].reactions != posts.server else { return }
            list[index].reactions = posts.server
            messages[threadID] = list
        }
    }

    private func setOwnerReaction(_ emoji: String, on: Bool, messageID: String, in threadID: String) {
        guard var list = messages[threadID], let index = list.firstIndex(where: { $0.id == messageID }) else { return }
        list[index].setOwnerReaction(emoji, on: on)
        messages[threadID] = list
    }

    // MARK: Question cards

    func answerQuestion(_ qid: String, option: QuestionOption?, text: String? = nil, voice: PendingAttachment? = nil,
                        in threadID: String, done: (@MainActor (Bool) -> Void)? = nil) {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let words = trimmed.isEmpty ? nil : trimmed
        guard option != nil || words != nil || voice != nil else {
            done?(false)
            return
        }
        // As the server stores it: "<option> — <words>", with " + voice note" when one goes along.
        let said = [option?.text, words].compactMap { $0 }.joined(separator: " — ")
        let label = voice == nil ? said : (said.isEmpty ? "Voice note" : "\(said) + voice note")
        let undo = updateQuestions(qid, in: threadID) {
            $0.state = .answered
            $0.answer = label
            $0.answeredAt = .now
            $0.snoozeUntil = nil
        }
        bumpVersion(threadID)
        markRecent(threadID)
        let api = self.api
        let generation = apiGeneration
        Task {
            do {
                var attachments: [AttachmentPayload]?
                if let voice { attachments = await PendingAttachment.payloads([voice]) }
                let sent = try await api.answerQuestion(threadID: threadID, qid: qid, option: option?.index, text: words, attachments: attachments)
                guard generation == apiGeneration else { return }
                // The event stream may have brought it first; otherwise it joins the thread as a send does.
                if var list = messages[threadID], !list.contains(where: { $0.id == sent.id }) {
                    list.append(sent)
                    messages[threadID] = list
                }
                done?(true)
            } catch {
                guard generation == apiGeneration else { return }
                // 409: another device answered it first. Otherwise put the card back, then read what the server has
                // (a lost response may still have answered it).
                if (error as? APIError)?.status != 409 {
                    undo()
                    showToast("Couldn't answer \(qid): \(Self.describe(error))")
                }
                done?(false)
                await loadThread(threadID, join: false)
            }
        }
    }

    /// "Not now" until a time, or back now with nil.
    func snoozeQuestion(_ qid: String, until: Date?, in threadID: String) {
        let undo = updateQuestions(qid, in: threadID) {
            $0.state = until == nil ? .open : .snoozed
            $0.snoozeUntil = until
        }
        bumpVersion(threadID)
        let version = threadVersion[threadID, default: 0]
        let api = self.api
        let generation = apiGeneration
        Task {
            do {
                let saved = try await api.snoozeQuestion(threadID: threadID, qid: qid, until: until)
                guard generation == apiGeneration else { return }
                applyThread(saved, ifVersion: version)
                updateBadge()
            } catch {
                guard generation == apiGeneration else { return }
                if (error as? APIError)?.status != 409 {
                    undo()
                    showToast("Couldn't snooze \(qid): \(Self.describe(error))")
                }
                await loadThread(threadID, join: false)
            }
        }
    }

    func closeQuestion(_ qid: String, in threadID: String) {
        let undo = updateQuestions(qid, in: threadID) {
            $0.state = .closed
            $0.closedAt = .now
            $0.snoozeUntil = nil
            $0.answer = nil
            $0.answeredAt = nil
        }
        bumpVersion(threadID)
        let version = threadVersion[threadID, default: 0]
        let api = self.api
        let generation = apiGeneration
        Task {
            do {
                let saved = try await api.closeQuestion(threadID: threadID, qid: qid)
                guard generation == apiGeneration else { return }
                applyThread(saved, ifVersion: version)
                updateBadge()
            } catch {
                guard generation == apiGeneration else { return }
                if (error as? APIError)?.status != 409 {
                    undo()
                    showToast("Couldn't close \(qid): \(Self.describe(error))")
                }
                await loadThread(threadID, join: false)
            }
        }
    }

    /// Changes every card with that id in the thread, its row in the Questions list, and the thread's open count to
    /// match, and returns what puts them back: the cards that are still there, the list row, and the count only if
    /// nothing else changed it meanwhile. Works from the list too, when the thread's messages aren't loaded.
    private func updateQuestions(_ qid: String, in threadID: String, _ change: (inout Question) -> Void) -> () -> Void {
        let before = messages[threadID] ?? []
        var saved: [String: [Question]] = [:]
        var list = before
        var wasOpen = false
        var isOpen = false
        for index in list.indices {
            guard var questions = list[index].meta?.questions, questions.contains(where: { $0.id == qid }) else { continue }
            saved[list[index].id] = questions
            for q in questions.indices where questions[q].id == qid {
                wasOpen = wasOpen || questions[q].isOpen()
                change(&questions[q])
                isOpen = isOpen || questions[q].isOpen()
            }
            list[index].meta?.questions = questions
        }
        if !saved.isEmpty { messages[threadID] = list }
        // The Questions list's row: changed in place, so it leaves the open list (or moves to Not now) at once.
        let savedList = questionList
        if let row = questionList.questions.firstIndex(where: { $0.threadId == threadID && $0.question.id == qid }) {
            var item = questionList.questions[row]
            let rowWasOpen = item.question.isOpen()
            change(&item.question)
            let rowIsOpen = item.question.isOpen()
            if saved.isEmpty { wasOpen = rowWasOpen; isOpen = rowIsOpen }
            var updated = questionList
            if item.question.state == .answered || item.question.state == .closed {
                updated.questions.remove(at: row)
            } else {
                updated.questions[row] = item
            }
            if rowWasOpen != rowIsOpen { updated.open = max(0, updated.open + (rowIsOpen ? 1 : -1)) }
            updated.snoozed = updated.questions.filter { $0.question.state == .snoozed && !$0.question.isOpen() }.count
            questionList = updated
            questionsVersion += 1
            armSnoozeTimer()
        } else if saved.isEmpty {
            return {}
        }
        let listAfter = questionList
        let oldCount = threads[threadID]?.openQuestions
        var newCount = oldCount
        if wasOpen != isOpen, var thread = threads[threadID] {
            thread.openQuestions = max(0, thread.openQuestions + (isOpen ? 1 : -1))
            newCount = thread.openQuestions
            threads[threadID] = thread
            noteTouched(threadID)
        }
        return { [weak self] in
            guard let self else { return }
            if !saved.isEmpty, var current = self.messages[threadID] {
                // Only this id's cards go back: another card in the same message may have changed meanwhile.
                for index in current.indices {
                    guard let old = saved[current[index].id], var questions = current[index].meta?.questions else { continue }
                    for q in questions.indices where questions[q].id == qid && q < old.count && old[q].id == qid {
                        questions[q] = old[q]
                    }
                    current[index].meta?.questions = questions
                }
                self.messages[threadID] = current
            }
            // The list goes back only if nothing replaced it meanwhile; a fresh fetch follows either way.
            if self.questionList.questions == listAfter.questions, self.questionList.open == listAfter.open {
                self.questionList = savedList
                self.armSnoozeTimer()
            }
            self.scheduleQuestionsRefresh()
            if let oldCount, var thread = self.threads[threadID], thread.openQuestions == newCount {
                thread.openQuestions = oldCount
                self.threads[threadID] = thread
                self.noteTouched(threadID)
            }
        }
    }

    /// The Questions list's open cards, in the server's order. A snooze that has run out counts as open, as the
    /// server counts it, until the next fetch puts it in its place.
    var openQuestionItems: [QuestionItem] {
        let now = Date.now
        return questionList.questions.filter { $0.question.isOpen(now: now) }
    }

    /// The snoozed cards, soonest back first.
    var snoozedQuestionItems: [QuestionItem] {
        let now = Date.now
        return questionList.questions.filter { !$0.question.isOpen(now: now) && $0.question.state == .snoozed }
    }

    /// What the Questions row shows: the server's open count.
    var questionsOpenCount: Int { questionList.open }

    /// Fetches the Questions list soon, once a burst of events has settled.
    func scheduleQuestionsRefresh() {
        questionsDebounce?.cancel()
        questionsDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await self?.loadQuestions()
        }
    }

    /// Fetches `GET /api/questions`. A 404 (a server older than 1.20.0) shows the empty list, quietly; other
    /// failures keep the last list. One fetch at a time: a call while one runs waits for it, then fetches again.
    func loadQuestions() async {
        if let running = questionsTask { await running.value }
        let api = self.api
        let generation = apiGeneration
        let version = questionsVersion
        let task = Task { [weak self] in
            do {
                let list = try await api.questions()
                guard let self, generation == self.apiGeneration else { return }
                // An answer or snooze made here while it was in flight wins; the event it causes fetches again.
                guard version == self.questionsVersion else { self.scheduleQuestionsRefresh(); return }
                self.questionList = list
                self.armSnoozeTimer()
            } catch {
                guard let self, generation == self.apiGeneration else { return }
                if (error as? APIError)?.status == 404 { self.questionList = QuestionList() }
            }
        }
        questionsTask = task
        await task.value
        if questionsTask == task { questionsTask = nil }
    }

    /// One local timer for the earliest snooze still to run out: when it does, the card is open again (the server
    /// reopens it too) and the list is fetched.
    private func armSnoozeTimer() {
        snoozeTimer?.cancel()
        let now = Date.now
        guard let next = questionList.questions.compactMap({ $0.question.state == .snoozed ? $0.question.snoozeUntil : nil })
            .filter({ $0 > now }).min() else { return }
        snoozeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow) + 1))
            guard !Task.isCancelled, let self else { return }
            // Redraws the list at once (the card is open by its time), then the server's answer settles it.
            self.questionList = self.questionList
            await self.loadQuestions()
        }
    }

    /// Opens a card's thread scrolled to the card. On the iPhone it is pushed from the Questions list. On the Mac the
    /// Questions page fills the window, so the thread opens the usual way: the sidebar goes to the thread's bot (or
    /// Archived), its list in the middle column and the thread in the detail column.
    func openQuestion(_ item: QuestionItem) {
        chatScrollTarget = ChatScrollTarget(threadID: item.threadId, messageID: item.messageId, questionID: item.question.id)
        #if os(iOS)
        if threads[item.threadId] != nil, sidebarSelection == .questions {
            // From the Questions list the list stays in the middle column and the thread opens beside it.
            markRecent(item.threadId)
            selection = .thread(item.threadId)
            requestDetail()
        } else {
            openThread(item.threadId)
        }
        #else
        openThread(item.threadId)
        #endif
    }

    func togglePin(_ id: String) {
        guard let thread = threads[id] else { return }
        let pinned = !thread.pinned
        patch(id, ThreadPatch(pinned: pinned)) { $0.pinned = pinned }
    }

    func rename(_ id: String, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        patch(id, ThreadPatch(title: trimmed)) { $0.title = trimmed }
    }

    func setArchived(_ id: String, _ archived: Bool) {
        if archived, selectedThreadID == id { selection = nil }
        patch(id, ThreadPatch(archived: archived)) { $0.archived = archived } onSuccess: { [self] saved in
            // The open thread no longer belongs in Archived: follow it to its bot, once the server agrees.
            if !archived, selectedThreadID == id, sidebarSelection == .archived { show(.bot(saved.bot)) }
        }
    }

    func setModel(_ model: String, for id: String) {
        patch(id, ThreadPatch(model: model)) { $0.model = model }
    }

    func setEffort(_ effort: String, for id: String) {
        patch(id, ThreadPatch(effort: effort)) { $0.effort = effort }
    }

    func setFast(_ fast: Bool, for id: String) {
        patch(id, ThreadPatch(fast: fast)) { $0.fast = fast }
    }

    func deleteThread(_ id: String) {
        Task {
            do {
                try await api.deleteThread(id)
                removeThread(id)
                // Only here: a thread that vanished some other way keeps its draft until it expires.
                drafts["t:\(id)"] = nil
            } catch {
                showToast("Couldn't delete: \(Self.describe(error))")
            }
        }
    }

    func stop(_ id: String) {
        let version = threadVersion[id, default: 0]
        Task {
            do {
                applyThread(try await api.stop(id), ifVersion: version)
            } catch {
                showToast("Couldn't stop: \(Self.describe(error))")
            }
        }
    }

    func stopSelected() {
        guard let id = selectedThreadID, threads[id]?.status.isActive == true else { return }
        stop(id)
    }

    private func patch(_ id: String, _ body: ThreadPatch, optimistic: (inout ChatThread) -> Void, onSuccess: ((ChatThread) -> Void)? = nil) {
        if var thread = threads[id] {
            optimistic(&thread)
            threads[id] = thread
            noteTouched(id)
            updateBadge()
        }
        bumpVersion(id)
        let version = threadVersion[id, default: 0]
        Task {
            do {
                let saved = try await api.patchThread(id, body)
                applyThread(saved, ifVersion: version)
                updateBadge()
                onSuccess?(saved)
            } catch {
                showToast("Couldn't update thread: \(Self.describe(error))")
                await loadThread(id, join: false)
            }
        }
    }

    func send(text: String, attachments: [PendingAttachment], to threadID: String) async -> Bool {
        // A voice note shows as a playable bubble straight away, from the recording on this device.
        let notes = attachments.filter(\.isVoice)
        let local = notes.map {
            MessageAttachmentRef(name: $0.name, mime: $0.mime, voice: VoiceMeta(durationSec: $0.voice?.durationSec, levels: $0.voice?.levels), localFile: $0.localFile)
        } + attachments.compactMap { attachment in
            attachment.video.map {
                MessageAttachmentRef(name: attachment.name, mime: attachment.mime,
                                     video: VideoMeta(original: !$0.compress, durationSec: $0.durationSec, width: $0.width, height: $0.height),
                                     localFile: $0.file)
            }
        }
        let meta = local.isEmpty ? nil : MessageMeta(source: "steve", attachments: local)
        let pending = ChatMessage(id: "local_\(UUID().uuidString)", threadId: threadID, role: .user, text: text, meta: meta)
        messages[threadID, default: []].append(pending)
        markRecent(threadID)
        let api = self.api
        let generation = apiGeneration
        let key = "\(generation) \(threadID)"
        let previous = sendChain[key]
        let turn = Task { @MainActor in
            _ = await previous?.value
            return await deliver(pending, attachments: attachments, notes: notes, api: api, generation: generation)
        }
        sendChain[key] = turn
        let ok = await turn.value
        if sendChain[key] == turn { sendChain[key] = nil }
        return ok
    }

    private func deliver(_ pending: ChatMessage, attachments: [PendingAttachment], notes: [PendingAttachment], api: APIClient, generation: Int) async -> Bool {
        let threadID = pending.threadId
        let text = pending.text
        do {
            let payload = try await payloads(attachments, key: pending.id, api: api)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "PinguDebugVoiceFakeSend"), !notes.isEmpty {
                await debugFakeSend(text: text, payload: payload ?? [], notes: notes, pending: pending)
                return true
            }
            #endif
            let sent = try await api.sendMessage(threadID, text: text, attachments: payload)
            adoptVoiceFiles(notes, sent: sent)
            sentVideos(attachments)
            guard generation == apiGeneration else { return true }
            var list = messages[threadID] ?? []
            if let index = list.firstIndex(where: { $0.id == pending.id }) {
                if list.contains(where: { $0.id == sent.id }) {
                    list.remove(at: index)
                } else {
                    list[index] = sent
                }
            }
            // Otherwise the event stream got there first: its copy (a voice note's transcript, say) is newer than this answer.
            messages[threadID] = list
            return true
        } catch {
            messages[threadID]?.removeAll { $0.id == pending.id }
            showSendFailure("Couldn't send", error)
            return false
        }
    }

    private func payloads(_ attachments: [PendingAttachment], key: String, api: APIClient) async throws -> [AttachmentPayload]? {
        guard attachments.contains(where: \.isVideo) else { return await PendingAttachment.payloads(attachments) }
        uploadProgress[key] = UploadProgress()
        let report: @MainActor @Sendable (UploadProgress) -> Void = { [weak self] progress in
            guard let self, uploadTasks[key] != nil else { return }
            uploadProgress[key] = progress
        }
        let keep: @MainActor @Sendable (UUID, VideoUpload?) -> Void = { [weak self] id, upload in
            self?.videoUploads[id] = upload
        }
        let saved = videoUploads.filter { id, _ in attachments.contains { $0.id == id } }
        let task = Task { @MainActor in
            do {
                return try await UploadKeepAlive.run { try await Self.upload(attachments, saved: saved, api: api, report: report, keep: keep) }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        }
        uploadTasks[key] = task
        defer {
            uploadTasks[key] = nil
            uploadProgress[key] = nil
        }
        return try await task.value
    }

    nonisolated private static func upload(_ attachments: [PendingAttachment], saved: [UUID: VideoUpload], api: APIClient,
                                           report: @escaping @MainActor @Sendable (UploadProgress) -> Void,
                                           keep: @escaping @MainActor @Sendable (UUID, VideoUpload?) -> Void) async throws -> [AttachmentPayload] {
        var out: [AttachmentPayload] = []
        let share = 1 / Double(max(1, attachments.filter(\.isVideo).count))
        var base = 0.0
        for attachment in attachments {
            try Task.checkCancellation()
            guard let video = attachment.video else {
                out.append(contentsOf: await PendingAttachment.payloads([attachment]) ?? [])
                continue
            }
            let start = base
            let reuse = saved[attachment.id].flatMap { $0.reusable(for: video) ? $0 : nil }
            let prepared: PreparedVideo
            if let reuse {
                prepared = reuse.prepared
            } else {
                prepared = try await VideoImport.prepare(video, name: attachment.name, mime: attachment.mime) { fraction in
                    Task { @MainActor in report(UploadProgress(compressing: true, fraction: start + fraction * share)) }
                }
            }
            do {
                let id = try await api.upload(file: prepared.file, name: prepared.name, mime: prepared.mime, sha256: prepared.sha256,
                                              resume: reuse?.uploadID,
                                              progress: { fraction in
                                                  Task { @MainActor in report(UploadProgress(fraction: start + fraction * share)) }
                                              },
                                              whenActive: { await UploadKeepAlive.whenActive() })
                VideoLog.note("video.uploaded", ["id": id, "bytes": "\(prepared.size)", "sha256": prepared.sha256,
                                                 "original": "\(prepared.video.original)", "mime": prepared.mime,
                                                 "resumed": "\(reuse?.uploadID != nil)"])
                await keep(attachment.id, VideoUpload(prepared: prepared, compress: video.compress, uploadID: id))
                out.append(AttachmentPayload(uploadID: id, name: prepared.name, mime: prepared.mime, video: prepared.video))
            } catch {
                await keep(attachment.id, VideoUpload(prepared: prepared, compress: video.compress, uploadID: (error as? UploadInterrupted)?.uploadID))
                throw error
            }
            base += share
        }
        return out
    }

    func cancelUpload(_ key: String) {
        uploadTasks[key]?.cancel()
    }

    func setCompress(_ on: Bool, attachment id: UUID, in key: String) {
        guard let index = draftAttachments[key]?.firstIndex(where: { $0.id == id }),
              let video = draftAttachments[key]?[index].video, video.compress != on else { return }
        draftAttachments[key]?[index].video?.compress = on
        discardUpload(id, original: video.file)
    }

    private func showSendFailure(_ prefix: String, _ error: Error) {
        guard !(error is CancellationError) else { return }
        showToast(error is VideoCompressFailed ? Self.describe(error) : "\(prefix): \(Self.describe(error))")
    }

    private func sentVideos(_ attachments: [PendingAttachment]) {
        for attachment in attachments {
            guard let video = attachment.video else { continue }
            videoUploads[attachment.id] = nil
            VideoImport.remove(video)
        }
    }

    private func discardUpload(_ id: UUID, original: URL) {
        guard let upload = videoUploads.removeValue(forKey: id) else { return }
        if upload.prepared.file != original { try? FileManager.default.removeItem(at: upload.prepared.file) }
        if let uploadID = upload.uploadID {
            let api = self.api
            Task.detached { await api.deleteUpload(uploadID) }
        }
    }

    @discardableResult
    func createThread(bot botID: String, text: String, model: String?, effort: String?, fast: Bool? = nil, attachments: [PendingAttachment], select: Bool = true, uploadKey: String? = nil) async -> ChatThread? {
        do {
            let body = CreateThreadBody(
                bot: botID,
                text: text,
                title: nil,
                model: model,
                effort: effort,
                fast: fast,
                attachments: try await payloads(attachments, key: uploadKey ?? "new \(botID)", api: api)
            )
            let thread = try await api.createThread(body)
            for note in attachments { if let file = note.localFile { try? FileManager.default.removeItem(at: file) } }
            sentVideos(attachments)
            // An event may already have brought this thread, with newer state.
            if threads[thread.id] == nil { applyThread(thread) }
            if messages[thread.id] == nil { messages[thread.id] = [] }
            markRecent(thread.id)
            if select {
                show(.bot(botID)) { [self] in selection = .thread(thread.id) }
            }
            updateBadge()
            Task { await loadThread(thread.id) }
            return thread
        } catch {
            showSendFailure("Couldn't start thread", error)
            return nil
        }
    }

    func sendArtifactChat(_ artifactID: String, text: String, attachments: [PendingAttachment], uploadKey: String? = nil) async -> Bool {
        if let threadID = artifacts.artifact(artifactID)?.chatThreadId {
            return await send(text: text, attachments: attachments, to: threadID)
        }
        do {
            let reply = try await api.artifactChat(artifactID, text: text, attachments: try await payloads(attachments, key: uploadKey ?? "a:\(artifactID)", api: api))
            for note in attachments { if let file = note.localFile { try? FileManager.default.removeItem(at: file) } }
            sentVideos(attachments)
            let threadID = reply.thread.id
            if threads[threadID] == nil { applyThread(reply.thread) }
            if messages[threadID] == nil { messages[threadID] = [] }
            if let message = reply.message { upsertMessage(message, completed: false) }
            markRecent(threadID)
            artifacts.chatStarted(artifactID, threadID: threadID)
            updateBadge()
            Task { await loadThread(threadID) }
            return true
        } catch {
            showSendFailure("Couldn't send", error)
            return false
        }
    }

    // MARK: Voice notes

    /// Recording has started: tell the server so its transcriber is loaded by the time the note arrives. At most once in 30 s.
    func warmVoiceTranscriber() {
        if let last = lastVoiceWarm, Date().timeIntervalSince(last) < 30 { return }
        lastVoiceWarm = Date()
        let api = self.api
        Task { await api.warmVoice() }
    }

    /// Keeps the recording of a note just sent as the cached copy of what the server now serves, so it plays
    /// without a download.
    private func adoptVoiceFiles(_ notes: [PendingAttachment], sent: ChatMessage) {
        let refs = (sent.meta?.attachments ?? []).filter { $0.voice != nil }
        for (note, ref) in zip(notes, refs) {
            guard let file = note.localFile else { continue }
            if let path = Self.attachmentPath(ref, threadID: sent.threadId) {
                // The bubble keeps playing (and its id changes from the local path to the server path) across the swap.
                VoicePlayer.shared.rekey(from: file.path, to: path)
                VoiceCache.store(file, remote: path)
            } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// `/api/attachments/<threadId>/<file>`: the note's `url`, or built from its stored path (messages from before `url` existed).
    nonisolated static func attachmentPath(_ ref: MessageAttachmentRef, threadID: String) -> String? {
        if let url = ref.url, !url.isEmpty { return url }
        guard let path = ref.path, !path.isEmpty, !threadID.isEmpty else { return nil }
        let name = (path as NSString).lastPathComponent
        let escaped = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? name
        return "/api/attachments/\(threadID)/\(escaped)"
    }

    /// The full address of a message's attachment on the current server.
    func attachmentURL(_ ref: MessageAttachmentRef, threadID: String) -> URL? {
        Self.attachmentPath(ref, threadID: threadID).map { api.url($0) }
    }

    /// The audio file of a voice note: the recording on this device, the cached download, or a fresh download.
    func voiceFile(for ref: MessageAttachmentRef, threadID: String) async -> URL? {
        if let local = ref.localFile, FileManager.default.fileExists(atPath: local.path) { return local }
        guard let path = Self.attachmentPath(ref, threadID: threadID) else { return nil }
        if let cached = VoiceCache.existing(remote: path) { return cached }
        #if DEBUG
        // `-PinguDebugVoiceFile <path>`: sample notes play that file.
        if let file = UserDefaults.standard.string(forKey: "PinguDebugVoiceFile"), !file.isEmpty { return URL(fileURLWithPath: file) }
        if UserDefaults.standard.bool(forKey: "PinguDebugVoiceFakeSend") { return nil }
        #endif
        do {
            let downloaded = try await api.download(path)
            return VoiceCache.store(downloaded, remote: path)
        } catch {
            showToast("Couldn't load the voice note: \(Self.describe(error))")
            return nil
        }
    }

    // MARK: Drafts

    func addAttachments(_ attachments: [PendingAttachment], to key: String) {
        addAttachments(AttachmentBatch(attachments: attachments), to: key)
    }

    /// Adds what fits: each file up to 25 MB and 28 MB across the message. Anything left
    /// out is named in a toast.
    func addAttachments(_ batch: AttachmentBatch, to key: String) {
        let (accepted, note) = Self.fitting(batch, after: draftAttachments[key] ?? [])
        if !accepted.isEmpty { draftAttachments[key, default: []].append(contentsOf: accepted) }
        if let note { showToast(note) }
    }

    func restoreAttachments(_ files: [PendingAttachment], for key: String, server: String) {
        guard !files.isEmpty else { return }
        let serverKey = ThreadCache.key(server)
        guard serverKey == ThreadCache.key(serverURLString) else {
            let (accepted, note) = Self.fitting(AttachmentBatch(attachments: files), after: heldAttachments[serverKey]?[key] ?? [])
            if !accepted.isEmpty { heldAttachments[serverKey, default: [:]][key, default: []].append(contentsOf: accepted) }
            // After the send's own "Couldn't send: …", so both show.
            let failure = toast.map { shown in ".!?".contains(shown.last ?? ".") ? shown : shown + "." }
            let kept = "It's back in its composer on \(Self.serverLabel(server))."
            showToast([failure, kept, note].compactMap { $0 }.joined(separator: " "))
            return
        }
        addAttachments(files, to: key)
    }

    /// "host:port" of a server URL, for messages.
    static func serverLabel(_ server: String) -> String {
        guard let parts = URLComponents(string: server), let host = parts.host else { return server }
        return parts.port.map { "\(host):\($0)" } ?? host
    }

    /// What of `batch` fits next to `existing`: each file up to 25 MB and 28 MB across the message, and a
    /// note naming anything left out.
    private static func fitting(_ batch: AttachmentBatch, after existing: [PendingAttachment]) -> ([PendingAttachment], String?) {
        var tooLarge = batch.tooLarge
        var overTotal: [String] = []
        var videosTooLarge = batch.videosTooLarge
        var total = existing.filter { !$0.isVideo }.reduce(0) { $0 + $1.data.count }
        var accepted: [PendingAttachment] = []
        for attachment in batch.attachments {
            if let video = attachment.video {
                if video.size > VideoImport.maxBytes {
                    videosTooLarge.append(attachment.name)
                    VideoImport.remove(video)
                } else {
                    accepted.append(attachment)
                }
                continue
            }
            let size = attachment.data.count
            if size > AttachmentLoader.maxBytes {
                tooLarge.append(attachment.name)
            } else if total + size > AttachmentLoader.maxTotalBytes {
                overTotal.append(attachment.name)
            } else {
                total += size
                accepted.append(attachment)
            }
        }
        var notes: [String] = []
        if !tooLarge.isEmpty { notes.append("Files over 25 MB can't be attached. Left out: \(Self.nameList(tooLarge)).") }
        if !overTotal.isEmpty { notes.append("One message can carry 28 MB of attachments. Left out: \(Self.nameList(overTotal)).") }
        if !videosTooLarge.isEmpty { notes.append("Videos over 4 GB can't be attached. Left out: \(Self.nameList(videosTooLarge)).") }
        return (accepted, notes.isEmpty ? nil : notes.joined(separator: " "))
    }

    private static func nameList(_ names: [String]) -> String {
        names.count <= 2 ? names.joined(separator: ", ") : "\(names[0]), \(names[1]) and \(names.count - 2) more"
    }

    func removeAttachment(_ id: UUID, from key: String) {
        if let video = draftAttachments[key]?.first(where: { $0.id == id })?.video {
            discardUpload(id, original: video.file)
            VideoImport.remove(video)
        }
        draftAttachments[key]?.removeAll { $0.id == id }
    }

    // MARK: Saved drafts

    /// Text goes to disk this long after the last change, but never later than `draftMaxWait` after the
    /// first change not yet written.
    private static let draftDelay: TimeInterval = 1
    private static let draftMaxWait: TimeInterval = 2

    /// Brings back the drafts saved for the current server, so the composers find them at once.
    private func loadDrafts() {
        #if DEBUG
        if Self.debugDraftsOff { return }
        #endif
        draftSaveTask?.cancel()
        draftSaveTask = nil
        draftFirstChange = nil
        draftsDirty = false
        loadingDrafts = true
        defer { loadingDrafts = false }
        let loaded = DraftCache.load(server: serverURLString)
        draftsUnreadable = !loaded.readable
        drafts = loaded.drafts.mapValues(\.text)
        draftUpdated = loaded.drafts.mapValues(\.updatedAt)
        if loaded.dropped { scheduleDraftSave(after: Self.draftDelay) }
        DraftCache.sweep(keeping: serverURLString)
    }

    /// A drafts file that couldn't be read at launch is read again when the window comes forward. Its drafts
    /// fill the composers nothing has been typed in since, and only then may the file be written.
    private func retryUnreadableDrafts() {
        guard draftsUnreadable else { return }
        let loaded = DraftCache.load(server: serverURLString)
        guard loaded.readable else { return }
        draftsUnreadable = false
        loadingDrafts = true
        for (key, saved) in loaded.drafts where (drafts[key] ?? "").isEmpty {
            drafts[key] = saved.text
            draftUpdated[key] = saved.updatedAt
        }
        loadingDrafts = false
        draftRevision += 1
        if draftsDirty || loaded.dropped { scheduleDraftSave(after: Self.draftDelay) }
    }

    private func draftsChanged(from old: [String: String]) {
        guard !loadingDrafts else { return }
        let changed = Set(old.keys).union(drafts.keys).filter { old[$0] != drafts[$0] }
        guard !changed.isEmpty else { return }
        for key in changed { draftUpdated[key] = Date() }
        // A cleared draft (usually a sent message) is written at once, so a crash can't bring the text back.
        scheduleDraftSave(after: changed.contains { drafts[$0] == nil } ? 0 : Self.draftDelay)
    }

    /// One write is pending at a time. Each change pushes it back by `delay`, but never past
    /// `draftMaxWait` after the first change, so a long burst of typing is still saved every couple of seconds.
    private func scheduleDraftSave(after delay: TimeInterval) {
        #if DEBUG
        if Self.debugDraftsOff { return }
        #endif
        let now = Date()
        draftsDirty = true
        let first = draftFirstChange ?? now
        draftFirstChange = first
        let due = min(now.addingTimeInterval(delay), max(first.addingTimeInterval(Self.draftMaxWait), now))
        draftSaveTask?.cancel()
        draftSaveTask = Task {
            try? await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            draftSaveTask = nil
            writeDrafts(wait: false)
        }
    }

    func restoreDraft(_ text: String, for key: String, server: String) {
        guard ThreadCache.key(server) == ThreadCache.key(serverURLString) else {
            var loaded = DraftCache.load(server: server)
            guard loaded.readable else { return }
            let current = loaded.drafts[key]?.text ?? ""
            loaded.drafts[key] = SavedDraft(text: current.isEmpty ? text : text + "\n\n" + current, updatedAt: Date())
            // Written before returning, so a second failure straight after reads this one's text.
            DraftCache.save(DraftSnapshot(server: ThreadCache.key(server), drafts: loaded.drafts), wait: true)
            return
        }
        let current = drafts[key] ?? ""
        drafts[key] = current.isEmpty ? text : text + "\n\n" + current
        draftRevision += 1
        scheduleDraftSave(after: 0)
    }

    /// For the app going to the background or quitting: written before returning, along with any write
    /// already queued.
    func saveDraftsNow() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        if draftsDirty { writeDrafts(wait: true) } else { DraftCache.flush() }
    }

    private func writeDrafts(wait: Bool) {
        guard draftsDirty, !draftsUnreadable else { return }
        draftsDirty = false
        draftFirstChange = nil
        // Entries left over from a removed draft don't need keeping.
        draftUpdated = draftUpdated.filter { drafts[$0.key] != nil }
        var saved: [String: SavedDraft] = [:]
        for (key, text) in drafts where !text.isEmpty {
            saved[key] = SavedDraft(text: text, updatedAt: draftUpdated[key] ?? Date())
        }
        DraftCache.save(DraftSnapshot(server: ThreadCache.key(serverURLString), drafts: saved), wait: wait)
    }

    // MARK: Claude logins

    /// Fetches the dead and expiring logins. An older server answers 404: no banner, and no error either.
    func loadLogins() async {
        let api = self.api
        let generation = apiGeneration
        let version = loginsVersion
        do {
            let logins = try await api.logins()
            guard generation == apiGeneration, version == loginsVersion else { return }
            setLogins(logins)
        } catch {
            guard generation == apiGeneration, version == loginsVersion else { return }
            if (error as? APIError)?.status == 404 { setLogins([]) }
        }
    }

    /// Replaces the list (the server always sends all of it), dead logins first, and forgets what this device held
    /// for accounts that are gone, which are fixed.
    private func setLogins(_ logins: [ClaudeLogin]) {
        let sorted = logins.enumerated().sorted { a, b in
            let deadA = a.element.kind == .dead, deadB = b.element.kind == .dead
            return deadA != deadB ? deadA : a.offset < b.offset
        }.map(\.element)
        if sorted != claudeLogins { claudeLogins = sorted }
        let accounts = Set(sorted.map(\.account))
        // Only real changes are written back: each write redraws the banners.
        // A flow that ended elsewhere (cancelled, timed out) takes its half-typed code with it.
        let codes = loginCodes.filter { key, _ in
            accounts.contains(key) && (loginRequests[key] != nil || sorted.first { $0.account == key }?.flow?.state == .waitingCode)
        }
        if codes != loginCodes { loginCodes = codes }
        let errors = loginErrors.filter { accounts.contains($0.key) }
        if errors != loginErrors { loginErrors = errors }
        // The code field takes the keyboard only while this device's sign-in is starting or waiting for its code: once
        // the flow moves on, fails or goes, a later code field (another device's) leaves the keyboard alone.
        let startedHere = loginsStartedHere.filter { key in
            if loginRequests[key] == .starting { return true }
            let state = sorted.first { $0.account == key }?.flow?.state
            return state == .starting || state == .waitingCode
        }
        if startedHere != loginsStartedHere { loginsStartedHere = startedHere }
    }

    /// A new request for an account; it replaces whatever request the account had out.
    private func newLoginToken(_ account: String) -> Int {
        lastLoginToken += 1
        loginTokens[account] = lastLoginToken
        return lastLoginToken
    }

    /// Whether an answer still counts: same server, and its request is still the account's latest.
    private func isLatestLogin(_ account: String, token: Int, generation: Int) -> Bool {
        generation == apiGeneration && loginTokens[account] == token
    }

    /// The account's request is answered: nothing is out for it any more.
    private func endLoginRequest(_ account: String) {
        loginRequests[account] = nil
        loginTokens[account] = nil
    }

    /// One account's state from an answer to this device's request. `{ fixed: true }` takes it off the list.
    private func applyLogin(_ login: ClaudeLogin, account: String) {
        loginsVersion += 1
        var logins = claudeLogins
        if login.fixed {
            logins.removeAll { $0.account == account }
        } else if login.account == account {
            if let index = logins.firstIndex(where: { $0.account == account }) { logins[index] = login } else { logins.append(login) }
        }
        setLogins(logins)
    }

    /// Re-sign-in: the server starts the CLI's sign-in and answers with its page, which opens in the browser. The
    /// banner then asks for the code the page shows.
    func startLogin(_ account: String) {
        guard loginRequests[account] == nil || loginRequests[account] == .cancelling else { return }
        let api = self.api
        let generation = apiGeneration
        let token = newLoginToken(account)
        loginRequests[account] = .starting
        loginErrors[account] = nil
        loginCodes[account] = nil
        loginsStartedHere.insert(account)
        let cancelling = loginCancels[account]
        Task {
            // A cancel still on its way would stop this new sign-in if it reached the server second.
            await cancelling?.value
            // Cancelled again while that cancel was out: no sign-in to start.
            guard isLatestLogin(account, token: token, generation: generation) else { return }
            do {
                let login = try await api.startLogin(account)
                // Cancelled meanwhile (and maybe started again), or another server now: the answer is no longer wanted.
                guard isLatestLogin(account, token: token, generation: generation) else { return }
                endLoginRequest(account)
                applyLogin(login, account: account)
                if login.flow?.state == .waitingCode, let url = login.flow?.url { openSignInPage(url, account: account) }
            } catch {
                guard isLatestLogin(account, token: token, generation: generation) else { return }
                endLoginRequest(account)
                loginsStartedHere.remove(account)
                // 409: the login works again, or doesn't need one. The list says which.
                if (error as? APIError)?.status == 409 {
                    await loadLogins()
                } else {
                    loginErrors[account] = "Couldn't start the sign-in. \(Self.describe(error))"
                }
            }
        }
    }

    /// Done: hands the server the code from the sign-in page. It answers once the account has been tried.
    func submitLoginCode(_ account: String) {
        let code = (loginCodes[account] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, loginRequests[account] == nil else { return }
        let api = self.api
        let generation = apiGeneration
        let token = newLoginToken(account)
        loginRequests[account] = .verifying
        loginErrors[account] = nil
        Task {
            do {
                let login = try await api.sendLoginCode(account, code: code)
                guard isLatestLogin(account, token: token, generation: generation) else { return }
                endLoginRequest(account)
                // Fixed: the banner goes. Failed: its error shows with Re-sign-in, and a new try needs a new code.
                loginCodes[account] = nil
                applyLogin(login, account: account)
            } catch {
                guard isLatestLogin(account, token: token, generation: generation) else { return }
                endLoginRequest(account)
                if (error as? APIError)?.status == 409 {
                    // No sign-in was waiting for a code any more (it timed out or was cancelled elsewhere).
                    loginCodes[account] = nil
                    loginErrors[account] = "That sign-in had already ended. Start again."
                    await loadLogins()
                } else {
                    loginErrors[account] = "Couldn't check the code. \(Self.describe(error))"
                }
            }
        }
    }

    /// Cancel: the server stops the sign-in. The banner goes back to Re-sign-in at once.
    func cancelLogin(_ account: String) {
        let api = self.api
        let generation = apiGeneration
        // The cancel is the latest request now: a start still out for this account no longer counts.
        let token = newLoginToken(account)
        loginRequests[account] = .cancelling
        loginErrors[account] = nil
        loginCodes[account] = nil
        loginsStartedHere.remove(account)
        loginsVersion += 1
        if let index = claudeLogins.firstIndex(where: { $0.account == account }) { claudeLogins[index].flow = nil }
        let task = Task {
            try? await api.cancelLogin(account)
            guard isLatestLogin(account, token: token, generation: generation) else { return }
            endLoginRequest(account)
        }
        loginCancels[account] = task
        Task {
            await task.value
            if loginCancels[account] == task { loginCancels[account] = nil }
        }
    }

    /// Opens an account's sign-in page in the default browser.
    func openSignInPage(_ url: URL, account: String) {
        #if DEBUG
        // Test copies point at a mock server, whose page is an example: they note it instead of opening a browser.
        if DebugLog.enabled || UserDefaults.standard.bool(forKey: "PinguDebugHooks") {
            debugOpenedLoginPages.append(url.absoluteString)
            DebugLog.note("loginOpenURL", ["account": account, "url": url.absoluteString])
            return
        }
        #endif
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    /// Copy on a token seat's banner: its renew command goes on the clipboard.
    func copyRenewCommand(_ command: String, account: String) {
        #if DEBUG
        if DebugLog.enabled || UserDefaults.standard.bool(forKey: "PinguDebugHooks") {
            debugCopiedCommands.append(command)
            DebugLog.note("loginCopy", ["account": account, "command": command])
            #if os(macOS)
            return
            #endif
        }
        #endif
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        #else
        UIPasteboard.general.string = command
        #endif
    }

    // MARK: Toasts

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { toast = nil }
        }
    }
}
