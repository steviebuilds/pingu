#if DEBUG
import ImageIO
import SwiftUI
import UIKit

/// Test-only, Debug builds only: launched with `-PinguDebugSnapshots YES`, saves a few screenshots of
/// Pingu's own window to Documents (copy them off with devicectl), then returns to the Chief of Staff's list.
@MainActor
enum DebugSnapshots {
    static func runIfEnabled(store: AppStore) {
        // `-PinguDebugSheetSnapshot <name>.png` saves one shot of the window (sheet included) once it has settled; works with the Mac's screen locked.
        // `-PinguDebugNewChief YES` runs the home's compose button action after 4 s; `-PinguDebugScrollBottom YES`
        // scrolls the home list to its end just before that one shot. The shot also writes <name>.txt, saying
        // whether a text field has focus (the keyboard lives in its own window and isn't in the picture).
        let defaults = UserDefaults.standard
        if DebugLog.enabled, let url = DebugLog.url { try? FileManager.default.removeItem(at: url) }
        if let script = defaults.string(forKey: "PinguDebugScript") { runScript(script, store: store) }
        if defaults.bool(forKey: "PinguDebugNewChief") {
            Task {
                try? await Task.sleep(for: .seconds(4))
                store.startNewThread(bot: PinguDefaults.chiefOfStaff)
            }
        }
        // Draft checks: `-PinguDebugComposerSend <seconds>` sends the composer on screen after that long, as the send button does.
        let sendAfter = defaults.double(forKey: "PinguDebugComposerSend")
        if sendAfter > 0 {
            Task {
                try? await Task.sleep(for: .seconds(sendAfter))
                NotificationCenter.default.post(name: .pinguDebugComposerSend, object: nil)
            }
        }
        if let name = defaults.string(forKey: "PinguDebugSheetSnapshot") {
            Task {
                try? await Task.sleep(for: .seconds(6))
                if defaults.bool(forKey: "PinguDebugScrollBottom") { scrollToBottom() }
                try? await Task.sleep(for: .seconds(1))
                snapshot(name)
                writeFocusReport(name)
            }
        }
        guard UserDefaults.standard.bool(forKey: "PinguDebugSnapshots") else { return }
        Task {
            try? await Task.sleep(for: .seconds(5))
            snapshot("ios-1-home.png")
            let thread = await store.createThread(
                bot: "brief",
                text: "Pingu iOS test: reply with a short heading, a 3-row markdown table of penguin species and heights, and one sentence. No tools.",
                model: "claude-haiku-5-5",
                effort: "low",
                attachments: []
            )
            try? await Task.sleep(for: .seconds(2.5))
            snapshot("ios-2-running.png")
            try? await Task.sleep(for: .seconds(14))
            snapshot("ios-3-chat.png")
            if let thread { store.deleteThread(thread.id) }
            try? await Task.sleep(for: .seconds(1))
            store.selection = nil
            store.selectSidebar(.home)
        }
    }

    // MARK: Scripted checks

    private static func runScript(_ script: String, store: AppStore) {
        let steps: [(at: Double?, action: String)] = script.split(separator: ";").compactMap { step in
            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            return (parts[0] == "launch" ? nil : Double(parts[0]) ?? 0, parts[1])
        }
        for step in steps where step.at == nil { run(step.action, store: store) }
        let timed = steps.compactMap { step in step.at.map { (at: $0, action: step.action) } }.sorted { $0.at < $1.at }
        Task {
            let start = Date()
            for step in timed {
                let wait = step.at - Date().timeIntervalSince(start)
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                await runAsync(step.action, store: store)
            }
        }
    }

    private static func runAsync(_ action: String, store: AppStore) async {
        if action == "last" {
            await store.loadRoutines()
            let routine = store.routines.first { $0.lastThreadId != nil }
            DebugLog.note("step", ["action": action, "routine": routine?.id ?? "none"])
            if let routine { store.openLastThread(of: routine) }
        } else if action == "pulse" {
            await samplePulse()
            return
        } else if action.hasPrefix("watchnote=") {
            await watchNote(String(action.dropFirst("watchnote=".count)))
            return
        } else if action == "camera" || action.hasPrefix("camera=") {
            await cameraCheck(addTo: String(action.dropFirst("camera=".count)), store: store)
        } else {
            run(action, store: store)
        }
        guard !action.hasPrefix("shot") && action != "log" else { return }
        // The outcome once SwiftUI has had a moment to push or present.
        try? await Task.sleep(for: .milliseconds(800))
        logState("after \(action)", store: store)
    }

    private static func watchNote(_ requestID: String) async {
        let note = WatchVoiceNote(requestID: requestID, threadID: "", data: Data(repeating: 7, count: VoiceChunks.size + 1_000),
                                  durationSec: 3, levels: [0.2, 0.7, 0.4], diag: nil, bot: PinguDefaults.chiefOfStaff)
        for (index, message) in VoiceChunks.messages(for: note).enumerated() {
            let reply = await WatchRelay.debugRequest(message)
            DebugLog.note("watchnote", ["requestID": requestID, "piece": index, "ok": reply[WatchLink.ok] as? Bool ?? false,
                                        "sent": reply[WatchLink.sent] as? Bool ?? false, "threadId": reply[WatchLink.threadID] as? String ?? "",
                                        "error": reply[WatchLink.error] as? String ?? ""])
            if reply[WatchLink.sent] as? Bool == true || reply[WatchLink.ok] as? Bool != true { break }
        }
    }

    private static func run(_ action: String, store: AppStore) {
        let parts = action.split(separator: "=", maxSplits: 1).map(String.init)
        let name = parts.first ?? ""
        let argument = parts.count > 1 ? parts[1] : ""
        var fields: [String: Any] = ["action": action]
        switch name {
        case "tap": Notifier.shared.onOpenThread?(argument)
        case "row": store.selection = .thread(argument)
        case "open": store.openThread(argument)
        case "compose": store.startNewThread()
        case "newchief": store.startNewThread(bot: PinguDefaults.chiefOfStaff)
        case "sidebar":
            let items: [String: SidebarItem] = ["routines": .routines, "inbox": .home, "questions": .questions, "archived": .archived, "artifacts": .artifacts]
            store.selectSidebar(items[argument] ?? .bot(argument))
        case "routine": store.routineSelection = argument
        case "artifact":
            store.selectSidebar(.artifacts)
            store.artifacts.selection = argument
        case "artifacttype": store.artifacts.openEditor?.debugInsert(argument)
        case "artifactkill": store.artifacts.openEditor?.debugKillContentProcess()
        case "artifactflush": store.artifacts.openEditor?.flush()
        case "artifactchat": store.artifacts.chatShown = argument != "off"
        case "sharelinks": ShareSheetState.shared.artifactID = argument.isEmpty || argument == "off" ? nil : argument
        case "sharestate":
            fields["sheet"] = ShareSheetState.shared.artifactID ?? ""
            fields["links"] = ShareLinksDebug.open?.debugState() ?? [:]
            fields["boards"] = BoardPages.open.mapValues { $0.debugState() }
        case "artifactconflict":
            if argument == "keep" { store.artifacts.openEditor?.keepMine() } else { store.artifacts.openEditor?.useTheirs() }
        case "artifactstate":
            fields["chatShown"] = store.artifacts.chatShown
            fields["list"] = store.artifacts.list.map { "\($0.id) v\($0.version) chat=\($0.chatThreadId ?? "-")" }
            if let editor = store.artifacts.openEditor { fields["editor"] = editor.debugState() }
        case "type":
            let field = composerField
            if field?.isFirstResponder == false { field?.becomeFirstResponder() }
            (field as? UIKeyInput)?.insertText(argument)
            fields["composer"] = composerState
        case "run":
            // `run=<thread id>`: opens a routine run from its routine's recent runs.
            if let routine = store.threads[argument]?.routine { store.openRun(argument, routine: routine) } else { fields["missing"] = argument }
        case "send":
            if case .thread(let id) = store.selection { Task { _ = await store.send(text: argument, attachments: [], to: id) } } else { fields["missing"] = "thread" }
        case "react":
            let parts = argument.split(separator: ",").map(String.init)
            if parts.count == 3 { store.toggleReaction(parts[2], messageID: parts[1], in: parts[0]) }
        case "picker": store.reactionPicker = argument.isEmpty ? nil : argument
        case "emojipick":
            // `emojipick=<emoji>`: a pick from the emoji keyboard, through the hidden field's insertText as the keyboard delivers it.
            fields["field"] = emojiFieldState()
            EmojiInputField.active?.insertText(argument)
        case "emojistate": fields["field"] = emojiFieldState()
        case "emojicancel":
            // The Cancel on the bar above the emoji keyboard.
            let cancel = (EmojiInputField.active?.inputAccessoryView as? UIToolbar)?.items?.last?.primaryAction
            fields["cancel"] = cancel != nil
            cancel?.performWithSender(nil, target: nil)
        case "openq":
            // `openq=<thread id>,<qid>`: taps that card's source line in Questions.
            let ids = argument.split(separator: ",").map(String.init)
            if ids.count == 2, let item = store.questionList.questions.first(where: { $0.threadId == ids[0] && $0.question.id == ids[1] }) {
                store.openQuestion(item)
            } else {
                fields["missing"] = argument
            }
        case "pill": NotificationCenter.default.post(name: .pinguDebugQuestionPill, object: nil)
        case "editmenu": fields["menu"] = presentEditMenu()
        case "top":
            for scroll in keyWindow.map({ views(in: $0).compactMap { $0 as? UIScrollView } }) ?? []
            where scroll.contentSize.height > scroll.bounds.height {
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
            }
        case "back": fields["popped"] = popNavigation()
        case "press": fields["pressed"] = press(argument)
        case "dismiss":
            fields["dismissed"] = topPresented.map { "\(type(of: $0))" } ?? "nothing"
            topPresented?.dismiss(animated: true)
        case "qldone": fields["done"] = pressQuickLookDone()
        case "preview":
            let images = ImagePreviewer.current?.threadImages ?? []
            let index = Int(argument) ?? 0
            fields["images"] = images.count
            if images.indices.contains(index) { ImagePreviewer.current?.open(images[index]) }
        case "pasteimage", "pastefile", "pastetext": fields.merge(fillPasteboard(name)) { $1 }
        case "paste": fields.merge(paste()) { $1 }
        case "mark":
            let field = composerField
            if field?.isFirstResponder == false { field?.becomeFirstResponder() }
            (field as? UITextInput)?.setMarkedText(argument, selectedRange: NSRange(location: (argument as NSString).length, length: 0))
            fields["composer"] = composerState
        case "composersend":
            NotificationCenter.default.post(name: .pinguDebugComposerSend, object: nil)
            fields["composer"] = composerState
        case "composer": fields["composer"] = composerState
        case "attachvideo": NotificationCenter.default.post(name: .pinguDebugAttachVideo, object: argument)
        case "videocompress":
            for (key, list) in store.draftAttachments {
                for attachment in list where attachment.isVideo { store.setCompress(argument != "off", attachment: attachment.id, in: key) }
            }
        case "videos":
            fields["drafts"] = store.draftAttachments.mapValues { list in
                list.map { "\($0.name) \($0.size) compress=\($0.video?.compress ?? false) dur=\($0.video?.durationSec ?? 0) poster=\($0.video?.poster?.count ?? 0)" }
            }
            fields["uploads"] = store.uploadProgress.mapValues { $0.fraction }
            let shownID: String? = if case .thread(let id) = store.selection { id } else { nil }
            fields["sent"] = (shownID.map { store.messageList($0).items } ?? []).flatMap { message in
                (message.meta?.attachments ?? []).filter { $0.video != nil }.map {
                    "\(message.id) \($0.name) size=\($0.size ?? 0) sha=\($0.sha256 ?? "") poster=\($0.video?.posterUrl ?? "")"
                }
            }
            fields["presented"] = keyWindow?.rootViewController.map { root in
                var top: UIViewController? = root
                while let next = top?.presentedViewController { top = next }
                return top.map { String(describing: type(of: $0)) } ?? "none"
            } ?? "none"
        case "shot": snapshot(argument)
        case "shotall": snapshot(argument, allWindows: true)
        case "scrollers":
            // Every view that scrolls sideways (wide tables): how much wider its content is than the view.
            fields["sideways"] = keyWindow.map { window in
                views(in: window).compactMap { $0 as? UIScrollView }
                    .filter { $0.contentSize.width > $0.bounds.width + 0.5 }
                    .map { "content \(Int($0.contentSize.width)) in \(Int($0.bounds.width)) wide" }
            } ?? []
            fields["windowWidth"] = keyWindow.map { Int($0.bounds.width) } ?? 0
        case "previewstate", "log": break
        default: fields["error"] = "unknown step"
        }
        fields.merge(state(store: store)) { old, _ in old }
        DebugLog.note("step", fields)
    }

    private static func logState(_ event: String, store: AppStore) {
        var fields = state(store: store)
        fields["after"] = event
        DebugLog.note("state", fields)
    }

    /// What is on screen: the selection, the navigation stacks (outermost first) and what is presented.
    private static func state(store: AppStore) -> [String: Any] {
        let navs = navigationControllers
        var fields: [String: Any] = [
            "selection": store.selection.map { "\($0)" } ?? "nil",
            "sidebar": store.sidebarSelection.map { "\($0)" } ?? "nil",
            "detailRequest": store.detailRequest,
            "showingSettings": store.showingSettings,
            "stacks": navs.map { nav in nav.viewControllers.map { String("\(type(of: $0))".prefix(50)) }.joined(separator: " > ") },
            "titles": navs.map { $0.topViewController?.navigationItem.title ?? "" },
            "presented": topPresented.map { "\(type(of: $0))" } ?? "nil",
            "routine": store.routineSelection ?? "nil",
            "routinesUnread": store.routinesHaveUnread,
            "cosList": store.threadsNeedingYouFirst(for: PinguDefaults.chiefOfStaff).map { "\($0.id) \($0.title)" },
        ]
        if let previewer = ImagePreviewer.current {
            fields["previewURL"] = previewer.previewURL?.lastPathComponent ?? "nil"
            fields["previewItems"] = previewer.items.count
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PinguPreview")
        fields["previewFolders"] = (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? 0
        return fields
    }

    private static var navigationControllers: [UINavigationController] {
        guard let root = keyWindow?.rootViewController else { return [] }
        var found: [UINavigationController] = []
        var queue: [UIViewController] = [root]
        while !queue.isEmpty {
            let controller = queue.removeFirst()
            if let nav = controller as? UINavigationController { found.append(nav) }
            queue += controller.children
            if let presented = controller.presentedViewController, presented.presentingViewController === controller { queue.append(presented) }
        }
        return found
    }

    private static var topPresented: UIViewController? {
        var top = keyWindow?.rootViewController?.presentedViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }

    /// Pops the outermost stack that can go back, as its back button does.
    private static func popNavigation() -> String {
        guard let nav = navigationControllers.first(where: { $0.viewControllers.count > 1 }) else { return "nothing to pop" }
        let from = nav.viewControllers.count
        nav.popViewController(animated: true)
        return "\(type(of: nav)) \(from) -> \(from - 1)"
    }

    /// Activates the bar button item or view with this accessibility label, as a tap does. SwiftUI's buttons are
    /// accessibility elements, not views, and SwiftUI only builds those once accessibility is on: the check
    /// turns it on in the simulator first (see the pingu-app-verify skill). Not found lists what was there.
    private static func press(_ label: String) -> String {
        var barDump: [String] = []
        for nav in navigationControllers {
            for controller in nav.viewControllers {
                for button in barItems(of: controller.navigationItem) {
                    if button.accessibilityLabel == label || button.title == label {
                        if let action = button.primaryAction {
                            action.performWithSender(nil, target: nil)
                            return "bar item primaryAction in \(type(of: controller))"
                        }
                        if let selector = button.action {
                            UIApplication.shared.sendAction(selector, to: button.target, from: button, for: nil)
                            return "bar item action in \(type(of: controller))"
                        }
                    }
                    if let custom = button.customView,
                       let element = accessibilityElements(in: custom).first(where: { $0.accessibilityLabel == label }),
                       element.accessibilityActivate() {
                        return "bar item view's element \(type(of: element)) in \(type(of: controller))"
                    }
                    barDump.append("\(button.title ?? button.accessibilityLabel ?? "-")/\(button.customView.map { "\(type(of: $0))" } ?? "no view")")
                }
            }
        }
        guard let window = keyWindow else { return "no window" }
        let matches = views(in: window).filter { $0.accessibilityLabel == label && !$0.isHidden }
        if let control = matches.compactMap({ $0 as? UIControl }).first {
            control.sendActions(for: .touchUpInside)
            return "control \(type(of: control))"
        }
        if let view = matches.first, view.accessibilityActivate() { return "accessibilityActivate \(type(of: view))" }
        let elements = accessibilityElements(in: window)
        if let element = elements.first(where: { $0.accessibilityLabel == label }), element.accessibilityActivate() {
            return "accessibility element \(type(of: element))"
        }
        let labels = elements.compactMap(\.accessibilityLabel).filter { !$0.isEmpty }
        return "not found (\(matches.count) views, \(elements.count) accessibility nodes; labels \(labels.prefix(30)); bar items \(barDump))"
    }

    private static func barItems(of item: UINavigationItem) -> [UIBarButtonItem] {
        let grouped = (item.leadingItemGroups + item.trailingItemGroups).flatMap(\.barButtonItems)
        let all = (item.leftBarButtonItems ?? []) + (item.rightBarButtonItems ?? []) + grouped
        var seen = Set<ObjectIdentifier>()
        return all.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// Views and the accessibility elements under them, through both kinds of children: an
    /// `accessibilityElements` array, or a count and an index (what SwiftUI's hosting views answer).
    private static func accessibilityElements(in view: UIView) -> [NSObject] {
        var found: [NSObject] = []
        var queue: [NSObject] = [view]
        var seen = Set<ObjectIdentifier>()
        while !queue.isEmpty, found.count < 5000 {
            let next = queue.removeFirst()
            guard seen.insert(ObjectIdentifier(next)).inserted else { continue }
            found.append(next)
            if let view = next as? UIView { queue += view.subviews }
            if let children = next.accessibilityElements as? [NSObject] {
                queue += children
            } else {
                let count = next.accessibilityElementCount()
                if count > 0, count != NSNotFound {
                    queue += (0..<min(count, 500)).compactMap { next.accessibilityElement(at: $0) as? NSObject }
                }
            }
        }
        return found
    }

    private static func pressQuickLookDone() -> String {
        guard let top = topPresented else { return "nothing presented" }
        var queue: [UIViewController] = [top]
        while !queue.isEmpty {
            let controller = queue.removeFirst()
            queue += controller.children
            let item = controller.navigationItem
            let items = (item.leftBarButtonItems ?? []) + (item.rightBarButtonItems ?? [])
            for button in items where button.style == .done || button.title == "Done" || button.accessibilityLabel == "Done" {
                if let selector = button.action {
                    UIApplication.shared.sendAction(selector, to: button.target, from: button, for: nil)
                    return "Done bar item in \(type(of: controller))"
                }
                if let action = button.primaryAction {
                    action.performWithSender(nil, target: nil)
                    return "Done primaryAction in \(type(of: controller))"
                }
            }
        }
        let pressed = press("Done")
        if !pressed.hasPrefix("not found") { return "Done by label: \(pressed)" }
        top.dismiss(animated: true)
        return "no Done button found; dismissed \(type(of: top))"
    }

    /// The focused text view's edit menu (what a long press shows), so a shot can show whether Paste is offered.
    private static func presentEditMenu() -> String {
        guard let window = keyWindow, let view = views(in: window).first(where: \.isFirstResponder) else { return "no first responder" }
        guard let menu = view.interactions.compactMap({ $0 as? UIEditMenuInteraction }).first else {
            return "no edit menu interaction on \(type(of: view)) (\(view.interactions.map { "\(type(of: $0))" }))"
        }
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: 24, y: view.bounds.midY)))
        return "presented on \(type(of: view))"
    }

    /// Puts test content on the pasteboard and focuses the composer, as copying elsewhere and tapping it does.
    private static func fillPasteboard(_ kind: String) -> [String: Any] {
        switch kind {
        case "pasteimage":
            let image = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 160)).image { context in
                UIColor.systemTeal.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 240, height: 160))
                UIColor.systemOrange.setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 70, y: 30, width: 100, height: 100))
            }
            UIPasteboard.general.image = image
        case "pastefile":
            let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 200, height: 200)).pdfData { context in
                context.beginPage()
                ("Pasted PDF" as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: nil)
            }
            UIPasteboard.general.setData(pdf, forPasteboardType: "com.adobe.pdf")
        default:
            UIPasteboard.general.string = "pasted text"
        }
        var fields: [String: Any] = ["pasteboardTypes": UIPasteboard.general.types]
        guard let window = keyWindow else { return fields }
        if !views(in: window).contains(where: \.isFirstResponder),
           let field = views(in: window).first(where: { ($0 as? UITextView)?.isEditable == true || $0 is UITextField }) {
            field.becomeFirstResponder()
        }
        return fields
    }

    /// Sends Paste down the responder chain from the focused view, as the edit menu's Paste does.
    private static func paste() -> [String: Any] {
        var fields: [String: Any] = ["pasteboardTypes": UIPasteboard.general.types]
        let responder = keyWindow.flatMap { views(in: $0).first(where: \.isFirstResponder) }
        fields["firstResponder"] = responder.map { "\(type(of: $0))" } ?? "nil"
        fields["editsAttributes"] = (responder as? UITextView)?.allowsEditingTextAttributes ?? false
        let selector = #selector(UIResponderStandardEditActions.paste(_:))
        var target: UIResponder? = responder
        while let current = target, !current.canPerformAction(selector, withSender: nil) { target = current.next }
        fields["pasteTarget"] = target.map { "\(type(of: $0))" } ?? "nil"
        fields["handled"] = UIApplication.shared.sendAction(selector, to: nil, from: nil, for: nil)
        return fields
    }

    /// The hidden emoji field: whether it has the keyboard, for which message, and in which input mode.
    private static func emojiFieldState() -> [String: Any] {
        guard let field = EmojiInputField.active else { return ["exists": false] }
        return [
            "exists": true, "firstResponder": field.isFirstResponder, "message": field.messageID ?? "none",
            "mode": field.textInputMode?.primaryLanguage ?? "none",
            "activeModes": UITextInputMode.activeInputModes.compactMap(\.primaryLanguage),
        ]
    }

    private static var composerField: UIView? {
        keyWindow.flatMap { window in views(in: window).first { ($0 as? UITextView)?.pasteDelegate is ComposerPasteDelegate } }
    }

    private static var composerState: [String: Any] {
        let field = composerField
        let text = (field as? UITextView)?.text ?? "<no composer>"
        return ["text": text, "marked": (field as? UITextInput)?.markedTextRange != nil, "focused": field?.isFirstResponder ?? false]
    }

    private static var keyWindow: UIWindow? {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return nil }
        return scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first
    }

    /// The camera stores a portrait photo as landscape pixels flagged `.right` (turn a quarter clockwise to show). The test
    /// photo is 300×200 pixels, red down its left edge and blue down its right, flagged `.right`: shown upright it is 200×300,
    /// red along the top and blue along the bottom. Logs the attachment's size, orientation tag and those two colours.
    private static func cameraCheck(addTo key: String, store: AppStore) async {
        var fields: [String: Any] = ["action": "camera", "available": CameraPicker.isAvailable]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sensor = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 200))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 240, y: 0, width: 60, height: 200))
        }
        guard let cgImage = sensor.cgImage else { return }
        let photo = UIImage(cgImage: cgImage, scale: 1, orientation: .right)
        fields["input"] = "\(cgImage.width)x\(cgImage.height) pixels, shown \(Int(photo.size.width))x\(Int(photo.size.height))"
        if let attachment = await CameraPicker.attachment(from: photo) {
            fields["name"] = attachment.name
            fields["mime"] = attachment.mime
            if let source = CGImageSourceCreateWithData(attachment.data as CFData, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                fields["pixels"] = "\(image.width)x\(image.height)"
                fields["orientationTag"] = props[kCGImagePropertyOrientation] ?? "none"
                fields["top"] = colourName(image, x: image.width / 2, y: 5)
                fields["bottom"] = colourName(image, x: image.width / 2, y: image.height - 5)
            }
            if !key.isEmpty { store.addAttachments([attachment], to: key) }
        } else {
            fields["error"] = "no attachment"
        }
        DebugLog.note("step", fields)
    }

    /// Red, blue, white or other, for the pixel at x, y (from the top).
    private static func colourName(_ image: CGImage, x: Int, y: Int) -> String {
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // Core Graphics counts up from the bottom.
            context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
            return true
        }
        guard drawn else { return "?" }
        let (r, g, b) = (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
        if r > 200 && g < 60 && b < 60 { return "red" }
        if b > 200 && r < 60 && g < 60 { return "blue" }
        if r > 200 && g > 200 && b > 200 { return "white" }
        return "rgb(\(r),\(g),\(b))"
    }

    /// The `pulse` step, as the Mac's `pulsesample`: every pulsing dot's opacity every 0.1 s for 3 s from its
    /// presentation layer, and how often the running badge's body and the dot's representable ran meanwhile.
    private static func samplePulse() async {
        guard let window = keyWindow else { return }
        func pulsing(_ layer: CALayer) -> [CALayer] {
            (layer.animation(forKey: "pulse") == nil ? [] : [layer]) + (layer.sublayers ?? []).flatMap(pulsing)
        }
        let dots = pulsing(window.layer)
        var samples = dots.map { _ in [Double]() }
        let before = (bodies: RunningPulse.bodies, updates: RunningPulse.updates)
        for _ in 0..<30 {
            for (index, dot) in dots.enumerated() {
                samples[index].append((Double((dot.presentation() ?? dot).opacity) * 100).rounded() / 100)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        DebugLog.note("pulse", [
            "dots": dots.enumerated().map { index, dot in [
                "kind": dot.animation(forKey: "pulse") is CAKeyframeAnimation ? "thinking" : "running",
                "frame": NSCoder.string(for: window.layer.convert(dot.bounds, from: dot)),
                "min": samples[index].min() ?? 0, "max": samples[index].max() ?? 0,
                "opacity": samples[index],
            ] as [String: Any] },
            "badgeBodies": ["before": before.bodies, "after": RunningPulse.bodies],
            "dotUpdates": ["before": before.updates, "after": RunningPulse.updates],
        ])
    }

    private static func views(in view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap { views(in: $0) }
    }

    private static func scrollToBottom() {
        guard let window = keyWindow,
              let list = views(in: window).compactMap({ $0 as? UIScrollView }).first(where: { $0.contentSize.height > 0 }) else { return }
        let bottom = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
        list.setContentOffset(CGPoint(x: 0, y: max(-list.adjustedContentInset.top, bottom)), animated: false)
    }

    private static func writeFocusReport(_ name: String) {
        guard let window = keyWindow,
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let focused = views(in: window).contains { ($0 is UITextView || $0 is UITextField) && $0.isFirstResponder }
        try? "text field focused: \(focused)\n".write(to: docs.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }

    private static func snapshot(_ name: String, allWindows: Bool = false) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let windows = allWindows ? scene.windows.filter { !$0.isHidden }.sorted { $0.windowLevel < $1.windowLevel } : [window]
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in
            for window in windows { window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        }
        try? image.pngData()?.write(to: docs.appendingPathComponent(name))
    }
}
#endif
