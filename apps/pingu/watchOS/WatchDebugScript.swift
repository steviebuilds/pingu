#if DEBUG
import SwiftUI
import WatchKit

enum WatchDebugScript {
    @MainActor
    static func runIfEnabled(store: WatchStore) {
        guard let script = UserDefaults.standard.string(forKey: "PinguWatchScript"), !script.isEmpty else { return }
        let steps = script.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        Task { @MainActor in
            log("start")
            for step in steps {
                let parts = step.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
                let current = store.path.last ?? ""
                switch parts.first {
                case "wait":
                    let seconds = Double(parts.count > 1 ? parts[1] : "1") ?? 1
                    await withCheckedContinuation { done in DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.resume() } }
                case "refresh":
                    await store.refresh()
                case "page":
                    if parts.count > 1, let page = WatchPage(rawValue: parts[1] == "inbox" ? "cos" : parts[1]) {
                        withAnimation { store.page = page }
                    } else {
                        log("page: no such page")
                    }
                case "qanswer":
                    // qanswer:<threadId>:<qid>:<index>, from the Questions page's own list.
                    if parts.count > 3, let index = Int(parts[3]),
                       let item = store.questionItems.first(where: { $0.threadID == parts[1] && $0.question.id == parts[2] }),
                       let option = item.question.option(at: index) {
                        store.answer(thread: item.threadID, question: item.question, option: option)
                    } else {
                        log("qanswer: no such card or option on the Questions page")
                    }
                case "qsnooze":
                    // qsnooze:<threadId>:<qid>, the card's Not now on the Questions page.
                    if parts.count > 2, let item = store.questionItems.first(where: { $0.threadID == parts[1] && $0.question.id == parts[2] }) {
                        store.snooze(thread: item.threadID, question: item.question)
                    } else {
                        log("qsnooze: no such card on the Questions page")
                    }
                case "qclose":
                    if parts.count > 2, let item = store.questionItems.first(where: { $0.threadID == parts[1] && $0.question.id == parts[2] }) {
                        store.close(thread: item.threadID, question: item.question)
                    } else {
                        log("qclose: no such card on the Questions page")
                    }
                case "notify":
                    // notify:<threadId>[:<qid>], with an empty qid for a push without a card.
                    if parts.count > 1 {
                        store.open(fromNotification: parts[1], questionID: parts.count > 2 && !parts[2].isEmpty ? parts[2] : nil)
                        log("notify: page \(store.page.rawValue), thread \(store.path.last ?? "none")")
                    }
                case "open":
                    if parts.count > 1 { store.path = [parts[1]] }
                case "back":
                    store.path = []
                    store.scrollTarget = nil
                case "scroll":
                    // scroll:<qid> brings that question card into view.
                    store.scrollTarget = nil
                    if parts.count > 1 { store.scrollTarget = parts[1] }
                case "answer":
                    // answer:<qid>:<index>
                    if parts.count > 2, let index = Int(parts[2]),
                       let question = store.questions(in: current).first(where: { $0.id == parts[1] }),
                       let option = question.option(at: index) {
                        store.answer(thread: current, question: question, option: option)
                    } else {
                        log("answer: no such question or option in \(current)")
                    }
                case "reply":
                    if parts.count > 1 { store.reply(thread: current, text: parts.dropFirst().joined(separator: ":")) }
                case "record":
                    await store.voice.start()
                case "send":
                    if let note = store.voice.finish() {
                        store.sendVoice(thread: current, file: note.file, duration: note.duration, levels: note.levels, diag: note.diag)
                    } else {
                        log("send: nothing recorded")
                    }
                case "chat":
                    switch parts.count > 1 ? parts[1] : "" {
                    case "record": store.recordNewChat()
                    case "stop": store.sendNewChat()
                    case "cancel": store.cancelNewChat()
                    case "reset": store.resetNewChat()
                    case let name: if let flow = newChatFlow(name) { store.setNewChat(flow) } else { log("chat: no such step") }
                    }
                case "chatshots":
                    renderNewChat(to: parts.count > 1 ? URL(fileURLWithPath: parts[1]) : nil)
                case "mark":
                    break
                default:
                    log("unknown step \(step)")
                }
                log(step)
            }
            log("end")
        }
    }

    static func newChatFlow(_ name: String) -> NewChatFlow? {
        var flow = NewChatFlow()
        _ = flow.record()
        flow.send(requestID: "debug")
        let status: VoiceDelivery.Status
        switch name {
        case "sending": status = .sending
        case "sent": status = .sent(threadID: "thr_debug")
        case "sentnoid": status = .sent(threadID: nil)
        case "queued": status = .waitingForPhone
        case "retrying": status = .retrying("the server didn't take it")
        case "failed": status = .failed("iPhone didn't take it for a week")
        default: return nil
        }
        flow.update(status, requestID: "debug")
        return flow
    }

    static let newChatScreens: [(String, NewChatScreen)] = [
        ("idle", .idle(micJustAllowed: false)),
        ("starting", .starting),
        ("recording", .recording(elapsed: 7.4, levels: (0..<NewChatWaveform.bars).map { 0.25 + 0.6 * abs(sin(Double($0) * 0.7)) }, micLooksDead: false)),
        ("recording-quiet", .recording(elapsed: 3.1, levels: Array(repeating: 0.02, count: 12), micLooksDead: true)),
        ("recorded", .recorded(duration: 42)),
        ("mic-failed", .micFailed("The microphone is off for Pingu. Turn it on in Settings.", canRetry: true)),
        ("sending", .sending),
        ("sent", .sent(threadID: "thr_debug")),
        ("queued", .queued("Waiting for iPhone, will send")),
        ("failed", .failed("the server didn't take it", willRetry: true)),
        ("failed-final", .failed("iPhone didn't take it for a week", willRetry: false)),
    ]

    @MainActor
    static func renderNewChat(to folder: URL?) {
        let bounds = WKInterfaceDevice.current().screenBounds.size
        let dir = folder ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("chatshots")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let size = "\(Int(bounds.width))x\(Int(bounds.height))"
        for (name, screen) in newChatScreens {
            let view = NewChatShot(screen: screen, size: bounds)
            let renderer = ImageRenderer(content: view)
            renderer.scale = WKInterfaceDevice.current().screenScale
            guard let image = renderer.uiImage, let png = image.pngData() else {
                log("chatshots: \(name) didn't render")
                continue
            }
            try? png.write(to: dir.appendingPathComponent("newchat-\(size)-\(name).png"))
        }
        log("chatshots: \(newChatScreens.count) at \(size) in \(dir.path)")
    }

    static func log(_ line: String) {
        let url = URL(fileURLWithPath: "/tmp/pingu-watch-script.log")
        let entry = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(entry.utf8))
            try? handle.close()
        } else {
            try? Data(entry.utf8).write(to: url)
        }
    }
}
struct NewChatShot: View {
    let screen: NewChatScreen
    let size: CGSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                PageTitle("New chat").font(.headline)
                Spacer()
                Text("10:09").font(.headline)
            }
            .padding(.horizontal, size.width * 0.1)
            .frame(height: size.height * 0.16, alignment: .bottom)
            NewChatContent(screen: screen, who: "🐧 Chief of Staff", phoneReachable: true)
        }
        .frame(width: size.width, height: size.height)
        .background(.black)
        .environment(\.colorScheme, .dark)
    }
}
#endif
