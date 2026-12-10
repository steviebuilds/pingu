#if DEBUG
import AppKit
import AVFoundation
import ImageIO
import Quartz
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
import WebKit

/// The question card a hook names: from the thread's messages when they are loaded, else from Questions' list.
@MainActor
private func debugQuestion(_ store: AppStore, thread: String, qid: String) -> Question? {
    let fromMessages = store.messages[thread]?.reversed().lazy
        .compactMap { $0.meta?.questions?.first(where: { $0.id == qid }) }.first
    return fromMessages ?? store.questionList.questions.first(where: { $0.threadId == thread && $0.question.id == qid })?.question
}

/// Remote-control hooks for testing over SSH. Off unless the app is launched with
/// `--args -PinguDebugHooks YES`. Debug builds only (compiled out of Release). Post with Tools/debug-note.swift.
@MainActor
enum DebugHooks {
    private static var observers: [NSObjectProtocol] = []
    /// Set by RootView so the `settings` hook can open the Settings window.
    static var openSettings: (() -> Void)?

    static func installIfEnabled(store: AppStore) {
        guard UserDefaults.standard.bool(forKey: "PinguDebugHooks"), observers.isEmpty else { return }
        let center = DistributedNotificationCenter.default()
        // `-PinguDebugHookTag x` makes this copy answer only `PINGU_HOOK_TAG=x` posts, so two test copies can run side by side.
        let tag = UserDefaults.standard.string(forKey: "PinguDebugHookTag").flatMap { $0.isEmpty ? nil : $0 + "." } ?? ""
        func on(_ name: String, _ handler: @escaping @MainActor (String) -> Void) {
            let observer = center.addObserver(forName: Notification.Name("\(PinguDefaults.bundleID).debug.\(tag)\(name)"), object: nil, queue: .main) { note in
                let argument = note.object as? String ?? ""
                MainActor.assumeIsolated { handler(argument) }
            }
            observers.append(observer)
        }
        on("snapshot") { path in snapshot(to: path) }
        on("select") { target in
            switch target {
            // The Mac has no Inbox; older scripts that ask for it get the Chief of Staff's list.
            case "inbox", "home": store.selectSidebar(.home)
            case "questions": store.selectSidebar(.questions)
            case "routines": store.selectSidebar(.routines)
            case "archived": store.selectSidebar(.archived)
            case "artifacts": store.selectSidebar(.artifacts)
            case let id where id.hasPrefix("artifact:"): store.selectSidebar(.artifacts); store.artifacts.selection = String(id.dropFirst(9))
            case let id where id.hasPrefix("routine:"): store.selectSidebar(.routines); store.routineSelection = String(id.dropFirst(8))
            // `run:<thread id>`: opens a routine run from its routine's recent runs, as clicking its row does.
            case let id where id.hasPrefix("run:"):
                let threadID = String(id.dropFirst(4))
                if let routine = store.threads[threadID]?.routine { store.openRun(threadID, routine: routine) }
            case "leads": store.setLeadsExpanded(!store.leadsExpanded)
            case let id where id.hasPrefix("thr_"): store.openThread(id)
            case let id where id.hasPrefix("new:"): store.startNewThread(bot: String(id.dropFirst(4)))
            default: store.selectSidebar(.bot(target))
            }
        }
        on("artifacttype") { text in store.artifacts.openEditor?.debugInsert(text) }
        on("artifactflush") { _ in store.artifacts.openEditor?.flush() }
        on("artifactkill") { _ in store.artifacts.openEditor?.debugKillContentProcess() }
        on("artifactchat") { state in store.artifacts.chatShown = state != "off" }
        on("sharelinks") { id in ShareSheetState.shared.artifactID = id.isEmpty || id == "off" ? nil : id }
        on("sharestate") { path in
            let state: [String: Any] = ["sheet": ShareSheetState.shared.artifactID ?? "", "links": ShareLinksDebug.open?.debugState() ?? [:], "boards": BoardPages.open.mapValues { $0.debugState() }]
            if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: URL(fileURLWithPath: path)) }
        }
        on("artifactconflict") { choice in
            if choice == "keep" { store.artifacts.openEditor?.keepMine() } else { store.artifacts.openEditor?.useTheirs() }
        }
        on("artifactstate") { path in
            var state: [String: Any] = [
                "sidebar": String(describing: store.sidebarSelection),
                "selection": store.artifacts.selection as Any,
                "chatShown": store.artifacts.chatShown,
                "list": store.artifacts.list.map { "\($0.id) v\($0.version) chat=\($0.chatThreadId ?? "-")" },
            ]
            if let editor = store.artifacts.openEditor { state["editor"] = editor.debugState() }
            if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("artifactshot") { path in
            // external: a layer render leaves WKWebView content out, so each web view's own snapshot is drawn over it.
            guard let window = mainWindow else { return }
            let frameView = window.contentView?.superview ?? window.contentView
            frameView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            writeAccessibilityTexts(of: window, to: path + ".ax.txt")
            let webViews = allViews(in: frameView).compactMap { $0 as? WKWebView }
            Task { @MainActor in
                var overlays: [(CGImage, CGRect)] = []
                for webView in webViews where !webView.isHiddenOrHasHiddenAncestor && webView.alphaValue > 0 {
                    let configuration = WKSnapshotConfiguration()
                    configuration.afterScreenUpdates = true
                    guard let image = try? await webView.takeSnapshot(configuration: configuration),
                          let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
                    overlays.append((picture, webView.convert(webView.bounds, to: nil)))
                }
                if let column = SidebarWidth.hostSplitView?.arrangedSubviews.first {
                    renderSidebar(column, of: window, to: path, overlays: overlays)
                } else {
                    renderLayers(of: window, to: path)
                }
            }
        }
        on("answerq") { argument in
            // `<thread id> <qid> <option index>`: presses that option on the card, exactly as a click does.
            let parts = argument.split(separator: " ").map(String.init)
            guard parts.count == 3, let index = Int(parts[2]) else { return }
            guard let question = debugQuestion(store, thread: parts[0], qid: parts[1]),
                  let option = question.options.first(where: { $0.index == index }) else { return }
            store.answerQuestion(question.id, option: option, in: parts[0])
        }
        on("openq") { argument in
            // `<thread id> <qid>`: taps that card's source line in Questions.
            let parts = argument.split(separator: " ").map(String.init)
            guard parts.count == 2, let item = store.questionList.questions.first(where: { $0.threadId == parts[0] && $0.question.id == parts[1] }) else { return }
            store.openQuestion(item)
        }
        on("closeq") { argument in
            let parts = argument.split(separator: " ").map(String.init)
            guard parts.count == 2, debugQuestion(store, thread: parts[0], qid: parts[1]) != nil else { return }
            store.closeQuestion(parts[1], in: parts[0])
        }
        on("qpill") { _ in NotificationCenter.default.post(name: .pinguDebugQuestionPill, object: nil) }
        on("qsnoozed") { state in
            // `on`, `off` or `toggle`: the Questions page's "Not now" section.
            let shown: Bool? = state == "on" ? true : state == "off" ? false : nil
            NotificationCenter.default.post(name: .pinguDebugSnoozedSection, object: shown)
        }
        on("ask") { json in
            struct Ask: Decodable { var bot: String; var text: String; var model: String?; var effort: String? }
            guard let ask = try? JSONDecoder().decode(Ask.self, from: Data(json.utf8)) else { return }
            Task { await store.createThread(bot: ask.bot, text: ask.text, model: ask.model, effort: ask.effort, attachments: []) }
        }
        on("archive") { argument in
            // `<thread id> on|off` (or `current on|off`): archives or unarchives as the thread's menu does.
            let parts = argument.split(separator: " ").map(String.init)
            guard parts.count == 2, let id = parts[0] == "current" ? store.selectedThreadID : parts[0] else { return }
            store.setArchived(id, parts[1] == "on")
        }
        on("delete") { id in
            let target = id == "current" ? store.selectedThreadID : id
            if let target { store.deleteThread(target) }
        }
        on("resize") { size in
            let parts = size.split(separator: "x").compactMap { Double($0) }
            guard parts.count == 2, let window = mainWindow else { return }
            var frame = window.frame
            frame.size = NSSize(width: parts[0], height: parts[1])
            window.setFrame(frame, display: true)
        }
        on("menubar") { path in
            // Open the menu bar panel by clicking our own status item, then capture it. `keep` leaves it open instead,
            // for `fieldfocus panel …` and `key 'panel:…'`.
            guard let statusWindow = NSApp.windows.first(where: { String(describing: type(of: $0)).contains("StatusBar") }),
                  let button = findButton(in: statusWindow.contentView) else { return }
            let before = Set(NSApp.windows.map(\.windowNumber))
            button.performClick(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let candidates = NSApp.windows.filter { $0.isVisible && $0.windowNumber > 0 && $0 !== statusWindow && $0 !== mainWindow }
                let panel = candidates.first { !before.contains($0.windowNumber) } ?? candidates.first
                if path == "keep" {
                    openedMenuBarPanel = panel
                    return
                }
                if let panel, let image = captureWindow(panel),
                   let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: path))
                }
                panel?.orderOut(nil)
            }
        }
        on("state") { path in
            let settings = UNUserNotificationCenter.current()
            Task { @MainActor in
                let notificationStatus = await settings.notificationSettings().authorizationStatus.rawValue
                writeState(path: path, extra: ["notificationAuth": notificationStatus])
            }
        }
        func writeState(path: String, extra: [String: Any]) {
            var state: [String: Any] = [
                "sidebar": String(describing: store.sidebarSelection),
                "selection": String(describing: store.selection),
                "focused": store.isWindowFocused,
                "connection": String(describing: store.connection),
                "connectionProblem": store.connectionProblem ?? "none",
                "serverUpdating": store.serverUpdating,
                "threads": store.threads.count,
                "firstThreadIDs": Array(store.threads.keys.sorted().prefix(6)),
                "inbox": store.inboxCount,
                "keyWindow": NSApp.keyWindow?.title ?? "none",
                "firstResponder": String(describing: NSApp.keyWindow?.firstResponder.map { type(of: $0) }),
                "dockBadge": NSApp.dockTile.badgeLabel ?? "",
                "push": store.pushStatus.description,
                "apsEnvironment": PushSupport.apsEnvironment() ?? "none",
                "windows": NSApp.windows.map { "\(type(of: $0)) visible=\($0.isVisible)" },
                "windowTitles": NSApp.windows.filter { $0.isVisible && $0.frame.width > 500 }.map(\.title),
                "windowMenu": NSApp.windowsMenu?.items.map(\.title) ?? [],
                // The message lists the app holds, for listed threads and the mock's unlisted thr_hidden.
                "lists": Set(store.threads.keys).union(["thr_hidden"]).reduce(into: [String: [String]]()) { lists, id in
                    lists[id] = store.messages[id]?.map { "\($0.id): \($0.text.prefix(48))" }
                },
            ]
            state.merge(extra) { $1 }
            if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("rail") { _ in SidebarWidth.toggle() }
        on("sidebarwidth") { width in
            // Sets the sidebar width in points, for screenshots.
            guard let points = Double(width) else { return }
            SidebarWidth.setWidth(CGFloat(points))
        }
        on("contentcolumn") { path in
            // The split view's columns as laid out, and whether the Questions page has the list column filling the
            // window: `contentcolumn <file.json>`.
            let split = SidebarWidth.hostSplitView
            let items = (split?.delegate as? NSSplitViewController)?.splitViewItems ?? []
            let info: [String: Any] = [
                "contentColumn": ContentColumn.debugInfo,
                "listWidth": SidebarWidth.listWidth ?? -1,
                "sidebar": String(describing: store.sidebarSelection),
                "selection": String(describing: store.selection),
                "items": items.map { ["collapsed": $0.isCollapsed, "canCollapse": $0.canCollapse, "min": $0.minimumThickness, "max": $0.maximumThickness, "holding": Double($0.holdingPriority.rawValue)] as [String: Any] },
                "frames": split?.arrangedSubviews.map { "\(NSStringFromRect($0.frame)) hidden=\($0.isHidden)" } ?? [],
                "dividerThickness": split?.dividerThickness ?? 0,
                "sidebarWidth": SidebarWidth.current,
                "savedWidth": UserDefaults.standard.double(forKey: "sidebarWidth"),
                "isNarrow": SidebarMetrics.shared.isNarrow,
                "collapse": SidebarMetrics.shared.collapse,
                "windowFrame": mainWindow.map { NSStringFromRect($0.frame) } ?? "none",
                "windowMinSize": mainWindow.map { NSStringFromSize($0.minSize) } ?? "none",
                "contentMinSize": mainWindow.map { NSStringFromSize($0.contentMinSize) } ?? "none",
            ]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("sidebarsweep") { seconds in
            // Eases the sidebar from its narrowest to its widest and back, for recordings.
            let each = (Double(seconds) ?? 6) / 2
            SidebarWidth.animate(to: SidebarWidth.maxWidth, duration: each) {
                SidebarWidth.animate(to: 0, duration: each)
            }
        }
        on("sidebarframes") { directory in
            // Snapshots the window at every 8pt from the narrowest to the widest and back, for a drag animation.
            let lower = Int(SidebarMetrics.shared.minWidth), upper = Int(SidebarWidth.maxWidth)
            let widths = Array(stride(from: lower, through: upper, by: 8)) + Array(stride(from: upper, through: lower, by: -8)).dropFirst()
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            @MainActor func step(_ index: Int) {
                guard index < widths.count else { return }
                SidebarWidth.setWidth(CGFloat(widths[index]))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    MainActor.assumeIsolated {
                        snapshot(to: "\(directory)/frame-\(String(format: "%03d", index)).png")
                        step(index + 1)
                    }
                }
            }
            step(0)
        }
        on("chevronframes") { directory in
            // Steps the toggle animation by hand (15 steps = 0.25s at 60fps), collapse then expand, driving the divider and
            // the chevron's progress exactly as `SidebarWidth.animate` does, and snapshots each step as
            // <directory>/c-NN.png (collapse 01...15) and e-NN.png (expand 01...15), plus start.png. Screen recording
            // needs a permission the test Mac lacks, so this stands in for it.
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            NSApp.activate()
            mainWindow?.makeKeyAndOrderFront(nil)
            let metrics = SidebarMetrics.shared
            let wide = SidebarWidth.current, narrow = metrics.minWidth
            let steps = 15
            func eased(_ index: Int) -> CGFloat { 1 - pow(1 - CGFloat(index) / CGFloat(steps), 3) }
            // (name, from, to, step index, collapse at the start of that leg)
            var plan: [(String, CGFloat, CGFloat, Int)] = [("start", wide, wide, 0)]
            plan += (1...steps).map { ("c-\(String(format: "%02d", $0))", wide, narrow, $0) }
            plan += (1...steps).map { ("e-\(String(format: "%02d", $0))", narrow, wide, $0) }
            var collapseFrom: CGFloat = metrics.collapse
            @MainActor func step(_ index: Int) {
                guard index < plan.count else {
                    SidebarWidth.debugHeading = nil
                    metrics.endDrive()
                    return
                }
                let (name, from, to, n) = plan[index]
                if n == 1 {
                    // A new leg: heading for `to`, from wherever the chevron is.
                    collapseFrom = metrics.collapse
                    SidebarWidth.debugHeading = to
                    metrics.beginDrive()
                    metrics.setWidth(to)
                }
                SidebarWidth.setWidth(from + (to - from) * eased(n))
                if n > 0 { metrics.drive(from: collapseFrom, progress: eased(n)) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    MainActor.assumeIsolated {
                        snapshot(to: "\(directory)/\(name).png")
                        step(index + 1)
                    }
                }
            }
            step(0)
        }
        on("chevronlog") { path in
            // A real toggle, collapse then expand, logging every display tick: the divider, the stored collapse and where the
            // title slot's view really is, so a late toolbar update shows up as a slot that trails the width.
            guard let split = SidebarWidth.hostSplitView else { return }
            let began = CACurrentMediaTime()
            var rows = ["t_ms,sidebar_w,metrics_w,collapse,slot_minX,slot_w,slot_minY,slot_h"]
            let logger = TickLogger()
            logger.handler = { link in
                let t = (CACurrentMediaTime() - began) * 1000
                let width = split.arrangedSubviews.first?.frame.width ?? -1
                var frame = NSRect.null
                if let slot = ChevronProbe.slot, slot.window != nil { frame = slot.convert(slot.bounds, to: nil) }
                rows.append(String(format: "%.1f,%.2f,%.2f,%.4f,%.2f,%.2f,%.2f,%.2f", t, width, SidebarMetrics.shared.width,
                                   SidebarMetrics.shared.collapse, frame.minX, frame.width, frame.minY, frame.height))
                if t > 1500 {
                    link.invalidate()
                    try? rows.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
                }
            }
            let link = split.displayLink(target: logger, selector: #selector(TickLogger.tick(_:)))
            link.add(to: .main, forMode: .common)
            SidebarWidth.toggle()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { MainActor.assumeIsolated { SidebarWidth.toggle() } }
        }
        on("fullscreen") { _ in mainWindow?.toggleFullScreen(nil) }
        on("mouse") { script in
            // Posts real mouse events to the app's queue, so AppKit hit-tests and tracks them as it would a click.
            // Window points from the top-left: `click:x,y`, `dclick:x,y`, `drag:x1,y1,x2,y2`. `settings:` first clicks in Settings.
            var target = mainWindow
            var script = script
            if script.hasPrefix("settings:") { script = String(script.dropFirst(9)); target = settingsWindow }
            let parts = script.split(separator: ":", maxSplits: 1).map(String.init)
            guard let window = target, parts.count == 2 else { return }
            let v = parts[1].split(separator: ",").compactMap { Double($0) }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            var number = 1
            @MainActor func post(_ type: NSEvent.EventType, _ x: Double, _ y: Double, clicks: Int = 1) {
                number += 1
                let point = NSPoint(x: x, y: window.frame.height - y)
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: clicks, pressure: 1) else { return }
                NSApp.postEvent(event, atStart: false)
            }
            switch parts[0] {
            case "click", "dclick":
                for clicks in 1...(parts[0] == "dclick" ? 2 : 1) {
                    post(.leftMouseDown, v[0], v[1], clicks: clicks)
                    post(.leftMouseUp, v[0], v[1], clicks: clicks)
                }
            case "dclickslow":
                // A double-click whose second click comes `v[2]` seconds after the first, once the first has had its effect.
                post(.leftMouseDown, v[0], v[1], clicks: 1)
                post(.leftMouseUp, v[0], v[1], clicks: 1)
                DispatchQueue.main.asyncAfter(deadline: .now() + v[2]) {
                    MainActor.assumeIsolated {
                        post(.leftMouseDown, v[0], v[1], clicks: 2)
                        post(.leftMouseUp, v[0], v[1], clicks: 2)
                    }
                }
            case "drag":
                post(.leftMouseDown, v[0], v[1])
                for step in 1...20 {
                    let t = Double(step) / 20
                    post(.leftMouseDragged, v[0] + (v[2] - v[0]) * t, v[1] + (v[3] - v[1]) * t)
                }
                post(.leftMouseUp, v[2], v[3])
            default: break
            }
        }
        on("realmouse") { script in
            // The same script as `mouse`, but as real system events at the window's place on screen (the app needs Accessibility),
            // so the window server's own title-bar handling (zoom on a double-click, window drag) takes part too. It moves the cursor.
            let parts = script.split(separator: ":", maxSplits: 1).map(String.init)
            guard let window = mainWindow, parts.count == 2 else { return }
            let v = parts[1].split(separator: ",").compactMap { Double($0) }
            let frame = window.frame
            let originX = frame.minX, originY = (NSScreen.screens.first?.frame.height ?? 0) - frame.maxY
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            func send(_ type: CGEventType, _ x: Double, _ y: Double, clicks: Int64) {
                guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: originX + x, y: originY + y), mouseButton: .left) else { return }
                event.setIntegerValueField(.mouseEventClickState, value: clicks)
                event.post(tap: .cghidEventTap)
            }
            DispatchQueue.global().async {
                send(.mouseMoved, v[0], v[1], clicks: 0)
                usleep(150_000)
                switch parts[0] {
                case "click", "dclick":
                    for clicks in 1...(parts[0] == "dclick" ? 2 : 1) {
                        send(.leftMouseDown, v[0], v[1], clicks: Int64(clicks))
                        usleep(40_000)
                        send(.leftMouseUp, v[0], v[1], clicks: Int64(clicks))
                        usleep(80_000)
                    }
                case "drag":
                    send(.leftMouseDown, v[0], v[1], clicks: 1)
                    for step in 1...30 {
                        let t = Double(step) / 30
                        usleep(16_000)
                        send(.leftMouseDragged, v[0] + (v[2] - v[0]) * t, v[1] + (v[3] - v[1]) * t, clicks: 1)
                    }
                    send(.leftMouseUp, v[2], v[3], clicks: 1)
                default: break
                }
            }
        }
        on("record") { argument in
            // A real-time recording of the window while real clicks (the `mouse` hook) toggle the sidebar: every display
            // tick the window is captured and kept with its true time, then written as frame-NNNN.png and
            // frames.ffconcat (each frame lasts until the next tick) in <directory>. `<directory>@<seconds>` sets the length.
            // Screen recording needs a permission the test Mac lacks, so the app photographs its own window instead.
            let pieces = argument.split(separator: "@").map(String.init)
            let directory = pieces[0], seconds = pieces.count > 1 ? Double(pieces[1]) ?? 3.4 : 3.4
            guard let window = mainWindow, let split = SidebarWidth.hostSplitView else { return }
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            var frames: [(time: Double, image: CGImage)] = []
            let began = CACurrentMediaTime()
            let logger = TickLogger()
            logger.handler = { link in
                let t = CACurrentMediaTime() - began
                if let image = captureWindow(window, retina: false) { frames.append((t, image)) }
                guard t > seconds else { return }
                link.invalidate()
                let kept = frames
                DispatchQueue.global(qos: .userInitiated).async {
                    var list = "ffconcat version 1.0\n", times = "frame,t_ms\n"
                    for (index, frame) in kept.enumerated() {
                        let name = String(format: "frame-%04d.png", index)
                        if let png = NSBitmapImageRep(cgImage: frame.image).representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: "\(directory)/\(name)"))
                        }
                        let next = index + 1 < kept.count ? kept[index + 1].time : frame.time + 1.0 / 60
                        list += "file '\(name)'\nduration \(String(format: "%.4f", next - frame.time))\n"
                        times += "\(index),\(String(format: "%.1f", frame.time * 1000))\n"
                    }
                    try? list.write(toFile: "\(directory)/frames.ffconcat", atomically: true, encoding: .utf8)
                    try? times.write(toFile: "\(directory)/frames.csv", atomically: true, encoding: .utf8)
                    try? "done \(kept.count)".write(toFile: "\(directory)/done.txt", atomically: true, encoding: .utf8)
                }
            }
            let link = split.displayLink(target: logger, selector: #selector(TickLogger.tick(_:)))
            link.add(to: .main, forMode: .common)
        }
        on("activate") { _ in
            // Brings the test window to the front (so recordings show the active look), as far as the system allows.
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            mainWindow?.makeKeyAndOrderFront(nil)
        }
        on("warp") { point in
            // Moves the cursor to a screen point (top-left origin), for revealing the full-screen menu bar. No permission needed.
            let v = point.split(separator: ",").compactMap { Double($0) }
            guard v.count == 2 else { return }
            CGWarpMouseCursorPosition(CGPoint(x: v[0], y: v[1]))
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        on("axtree") { path in
            // Walks the window's accessibility tree and lists every element whose label mentions the sidebar, with its role,
            // enabled state and place in the tree. A `press:` prefix on the path also presses the first one found.
            guard let window = mainWindow else { return }
            let press = path.hasPrefix("press:")
            let file = press ? String(path.dropFirst(6)) : path
            var lines: [String] = []
            var pressed = "no"
            var visited = 0
            func walk(_ element: Any, _ trail: [String], _ depth: Int) {
                guard depth < 14, visited < 4000, let object = element as? NSAccessibilityProtocol else { return }
                visited += 1
                let role = object.accessibilityRole()?.rawValue ?? "-"
                let label = object.accessibilityLabel() ?? ""
                let here = trail + [role]
                if label.contains("Sidebar") {
                    lines.append("\(role) label=\"\(label)\" enabled=\(object.isAccessibilityEnabled()) class=\(type(of: element)) trail=\(here.joined(separator: ">"))")
                    if press, pressed == "no" { pressed = object.accessibilityPerformPress() ? "yes" : "refused" }
                }
                for child in object.accessibilityChildren() ?? [] { walk(child, here, depth + 1) }
            }
            walk(window, [], 0)
            lines.append("visited=\(visited) pressed=\(pressed)")
            try? lines.joined(separator: "\n").write(toFile: file, atomically: true, encoding: .utf8)
        }
        on("closemain") { _ in mainWindow?.close() }
        on("openmain") { _ in store.showMainWindow?() }
        on("sidebarinfo") { path in
            let metrics = SidebarMetrics.shared
            // Screen rectangle with a top-left origin, as `screencapture -R` wants it.
            let frame = mainWindow?.frame ?? .zero
            let top = (NSScreen.screens.first?.frame.height ?? 0) - frame.maxY
            let info: [String: Any] = [
                "windowRect": "\(Int(frame.minX)),\(Int(top)),\(Int(frame.width)),\(Int(frame.height))",
                "width": SidebarWidth.current, "divider": SidebarWidth.dividerThickness, "collapse": metrics.collapse, "contentLayoutTop": mainWindow.map { $0.frame.height - $0.contentLayoutRect.height } ?? -1, "fullScreen": mainWindow?.styleMask.contains(.fullScreen) ?? false, "minWidth": metrics.minWidth, "isNarrow": metrics.isNarrow,
                "titlebarHeight": metrics.titlebarHeight, "lineY": metrics.lineY,
                "closeButtonCentreY": mainWindow.flatMap { w in w.standardWindowButton(.closeButton).map { w.frame.height - $0.convert($0.bounds, to: nil).midY } } ?? -1,
                "titlebarChevron": TitlebarChevron.shared.debugDescription,
                "itemMin": SidebarWidth.debugItem?.minimumThickness ?? -1, "itemMax": SidebarWidth.debugItem?.maximumThickness ?? -1,
                "itemCanCollapse": SidebarWidth.debugItem?.canCollapse ?? false,
                "minPossible": SidebarWidth.hostSplitView?.minPossiblePositionOfDivider(at: 0) ?? -1,
                "delegate": String(describing: SidebarWidth.hostSplitView?.delegate.map { type(of: $0) }),
                "savedWidth": UserDefaults.standard.double(forKey: "sidebarWidth"),
                "savedWideWidth": UserDefaults.standard.double(forKey: "sidebarWideWidth"),
            ]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("scroll") { seconds in
            // Scrolls the chat up to the top and back down over the given seconds, like a user would.
            guard let window = mainWindow else { return }
            let scrollViews = allViews(in: window.contentView).compactMap { $0 as? NSScrollView }
                .filter { $0.frame.width > 300 && $0.convert($0.bounds, to: nil).minX > window.frame.width * 0.35 }
            guard let scroll = scrollViews.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
                  let document = scroll.documentView else { return }
            let duration = Double(seconds) ?? 6
            let start = Date()
            let maxY = max(0, document.frame.height - scroll.contentView.bounds.height)
            Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { timer in
                MainActor.assumeIsolated {
                    let t = Date().timeIntervalSince(start) / duration
                    if t >= 1 { timer.invalidate() }
                    let phase = min(t, 1)
                    // Down from the bottom to the top in the first half, back in the second.
                    let fraction = phase < 0.5 ? 1 - phase * 2 : (phase - 0.5) * 2
                    let currentMax = max(0, document.frame.height - scroll.contentView.bounds.height)
                    let y = document.isFlipped ? currentMax * fraction : currentMax * (1 - fraction)
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }
            _ = maxY
        }
        on("menus") { path in
            var out: [String: [String]] = [:]
            for item in NSApp.mainMenu?.items ?? [] {
                guard let menu = item.submenu, ["View", "Window"].contains(item.title) else { continue }
                menu.update()
                out[item.title] = menu.items.map { i in
                    let mods = i.keyEquivalentModifierMask
                    let key = (mods.contains(.control) ? "⌃" : "") + (mods.contains(.option) ? "⌥" : "") + (mods.contains(.shift) ? "⇧" : "") + (mods.contains(.command) ? "⌘" : "") + i.keyEquivalent
                    return "\(i.isSeparatorItem ? "---" : i.title) [\(key)] \(i.action.map { NSStringFromSelector($0) } ?? "-") enabled=\(i.isEnabled)"
                }
            }
            if let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("windowcheck") { path in
            guard let window = mainWindow else { return }
            var result: [String: Any] = [
                "closeHidden": window.standardWindowButton(.closeButton)?.isHidden ?? true,
                "minimizeHidden": window.standardWindowButton(.miniaturizeButton)?.isHidden ?? true,
                "zoomHidden": window.standardWindowButton(.zoomButton)?.isHidden ?? true,
                "miniaturizable": window.styleMask.contains(.miniaturizable),
                "fullScreenCapable": !window.collectionBehavior.contains(.fullScreenNone) && window.styleMask.contains(.resizable),
            ]
            let viewMenu = NSApp.mainMenu?.items.first { $0.title == "View" }?.submenu
            result["fullScreenMenuItem"] = viewMenu?.items.first { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }?.title ?? "missing"
            let windowMenu = NSApp.mainMenu?.items.first { $0.title == "Window" }?.submenu
            result["minimizeMenuItem"] = windowMenu?.items.first { $0.action == #selector(NSWindow.performMiniaturize(_:)) }.map { "\($0.title) \($0.keyEquivalentModifierMask.contains(.command) ? "⌘" : "")\($0.keyEquivalent)" } ?? "missing"
            window.performMiniaturize(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                result["minimizedViaMenuAction"] = window.isMiniaturized
                window.deminiaturize(nil)
                if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: path))
                }
            }
        }
        on("hover") { title in
            // Opens the rail hover label for a rail item by title, then captures it and its frame.
            guard let anchor = RailHoverLabel.anchors[title]?.view else { return }
            RailHoverLabel.shared.show(title: title, detail: "test", anchor: anchor, delay: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let panel = RailHoverLabel.shared.debugPanel, let window = anchor.window else { return }
                let anchorRect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
                let info: [String: Any] = [
                    "panelFrame": NSStringFromRect(panel.frame),
                    "anchorFrame": NSStringFromRect(anchorRect),
                    "panelVisible": panel.isVisible,
                    "isChild": panel.parent === window,
                ]
                if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: "/tmp/pingu-hover.json"))
                }
                if let image = captureWindow(panel), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "/tmp/pingu-hover.png"))
                }
                RailHoverLabel.shared.hide()
            }
        }
        on("snapshotall") { prefix in
            // Every visible window of Pingu's own (alerts and sheets included), as <prefix>-<n>.png.
            for (index, window) in NSApp.windows.filter({ $0.isVisible && $0.windowNumber > 0 && $0.frame.width > 200 }).enumerated() {
                if let image = captureWindow(window), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "\(prefix)-\(index).png"))
                }
            }
        }
        on("capturecheck") { path in
            let failures = CaptureSelfCheck.run()
            try? (failures.isEmpty ? "ok" : failures.joined(separator: "\n")).write(toFile: path, atomically: true, encoding: .utf8)
        }
        on("capture") { prefix in
            // With a prefix, an alert that blocks the app is photographed (own windows, as <prefix>-<n>.png)
            // and then dismissed, since nothing else gets through while it's up.
            if !prefix.isEmpty {
                let timer = Timer(timeInterval: 2.0, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        for (index, window) in NSApp.windows.filter({ $0.isVisible && $0.windowNumber > 0 && $0.frame.width > 200 }).enumerated() {
                            if let image = captureWindow(window), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                                try? png.write(to: URL(fileURLWithPath: "\(prefix)-\(index).png"))
                            }
                        }
                        NSApp.abortModal()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                RunLoop.main.add(timer, forMode: .modalPanel)
            }
            CaptureCoordinator.shared.capture()
        }
        on("capturefake") { _ in
            // The hand-off with a made-up picture, for a build that has no Screen Recording permission.
            let size = NSSize(width: 2400, height: 1500)
            let picture = NSImage(size: size, flipped: false) { rect in
                NSColor.systemTeal.setFill()
                rect.fill()
                NSAttributedString(string: "Fake capture", attributes: [.font: NSFont.systemFont(ofSize: 160), .foregroundColor: NSColor.white]).draw(at: NSPoint(x: 200, y: 600))
                return true
            }
            guard let image = picture.cgImage(forProposedRect: nil, context: nil, hints: nil), let jpeg = ImageCompressor.jpeg(from: image) else { return }
            var context = CaptureContext(appName: "Finder", windowTitle: "Downloads", url: "https://example.com/page")
            context.text = "First line\nSecond line"
            // A made-up "window" in the middle of the main screen, so the flight to the composer is easy to see.
            let screen = NSScreen.main ?? NSScreen.screens[0]
            let area = screen.frame.insetBy(dx: screen.frame.width * 0.2, dy: screen.frame.height * 0.2)
            let rect = CGRect(x: area.minX, y: (NSScreen.screens.first?.frame.height ?? area.maxY) - area.maxY, width: area.width, height: area.height)
            CaptureFeedback.shared.playSound()
            CaptureCoordinator.shared.deliver(context: context, jpeg: jpeg.data, store: store, feedback: (rect, image, 12))
        }
        on("capturelayers") { path in
            // The capture overlay as it is right now, mid-flight included, drawn from its layers (works with the screen locked).
            CaptureFeedback.shared.debugRenderOverlay(to: path)
        }
        on("imagepreview") { json in
            // Opens an image of the open thread's bot replies through the same path as a click.
            // JSON file: {"index": N} (default 0), or {"close": "close"|"orderOut"|"esc"} to close the Quick Look panel that way.
            struct Request: Decodable { var index: Int?; var close: String? }
            let request = FileManager.default.contents(atPath: json).flatMap { try? JSONDecoder().decode(Request.self, from: $0) }
            if request?.close == "nil" {
                // What closing the panel does to the binding, without going through AppKit.
                ImagePreviewer.current?.previewURL = nil
                return
            }
            if let how = request?.close {
                guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() else { return }
                switch how {
                case "orderOut": panel.orderOut(nil)
                case "esc":
                    if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                    isARepeat: false, keyCode: 53) { panel.sendEvent(event) }
                default: panel.close()
                }
                return
            }
            guard let previewer = ImagePreviewer.current else { return }
            let images = previewer.threadImages
            let index = request?.index ?? 0
            guard images.indices.contains(index) else { return }
            previewer.open(images[index])
        }
        on("previewinfo") { path in
            // Whether Quick Look is up and what it shows, plus a render of its panel (works with the screen locked).
            let panel: QLPreviewPanel? = QLPreviewPanel.sharedPreviewPanelExists() ? QLPreviewPanel.shared() : nil
            let current = (panel?.currentPreviewItem?.previewItemURL) ?? nil
            var info: [String: Any] = [
                "visible": panel?.isVisible ?? false,
                "currentURL": current?.path ?? NSNull(),
                "itemCount": panel.flatMap { $0.dataSource?.numberOfPreviewItems(in: $0) } ?? -1,
                "currentIndex": panel?.currentPreviewItemIndex ?? -1,
                "fileExists": current.map { FileManager.default.fileExists(atPath: $0.path) } ?? false,
                "previewURL": ImagePreviewer.current?.previewURL?.path ?? NSNull(),
                "items": ImagePreviewer.current?.items.map(\.path) ?? [],
                "selection": String(describing: store.selection),
            ]
            if let current, let data = try? Data(contentsOf: current), let source = CGImageSourceCreateWithData(data as CFData, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                info["pixelSize"] = "\(props[kCGImagePropertyPixelWidth] ?? 0)x\(props[kCGImagePropertyPixelHeight] ?? 0)"
                info["bytes"] = data.count
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("PinguPreview")
            info["previewFolders"] = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted().map { folder in
                "\(folder)/" + ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(folder).path)) ?? []).joined(separator: ",")
            }
            if let panel, let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path + ".png"))
                    info["panelPNG"] = path + ".png"
                }
            }
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("chatcheck") { path in
            // The open chat's scroll state, which rows exist and which of them are in view, plus the window drawn
            // from its layers (works with the screen locked). A blank pane shows as inView = 0.
            guard let window = mainWindow else { return }
            let scrollViews = allViews(in: window.contentView).compactMap { $0 as? NSScrollView }
                .filter { $0.frame.width > 300 && $0.convert($0.bounds, to: nil).minX > window.frame.width * 0.2 }
            let scroll = scrollViews.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
            let probe = ChatProbe.shared
            let viewport = scroll.map { CGRect(origin: .zero, size: $0.contentView.bounds.size) } ?? .zero
            let inView = probe.rows.filter { $0.value.intersects(viewport) }
            let info: [String: Any] = [
                "thread": probe.threadID,
                "selection": String(describing: store.selection),
                "messages": store.messageList(probe.threadID).items.count,
                "visibleMaxY": probe.visibleMaxY, "contentHeight": probe.contentHeight,
                "bottomInset": probe.bottomInset, "bottomGap": probe.bottomGap,
                "nsInsets": scroll.map { "top \($0.contentInsets.top) bottom \($0.contentInsets.bottom)" } ?? "none",
                "documentHeight": scroll?.documentView?.frame.height ?? -1,
                "clipBounds": scroll.map { NSStringFromRect($0.contentView.bounds) } ?? "none",
                "viewport": NSStringFromRect(viewport),
                "rowsLive": probe.rows.count,
                "bodyCount": probe.bodyCount,
                "inView": inView.count,
                "inViewRows": inView.map { "\($0.key) \(NSStringFromRect($0.value))" }.sorted(),
                "liveRows": probe.rows.map { "\($0.key) \(Int($0.value.minY))..\(Int($0.value.maxY))" }.sorted(),
                "events": Array(probe.events.suffix(300)),
            ]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path + ".json"))
            }
            renderLayers(of: window, to: path)
        }
        on("scrollby") { argument in
            // Moves the chat up (positive) or down by that many points at once, in 40 pt steps a frame
            // apart, like a mouse wheel without scroll phases.
            guard let window = mainWindow, let total = Double(argument) else { return }
            let scrollViews = allViews(in: window.contentView).compactMap { $0 as? NSScrollView }
                .filter { $0.frame.width > 300 && $0.convert($0.bounds, to: nil).minX > window.frame.width * 0.2 }
            guard let scroll = scrollViews.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else { return }
            scrollSteps(scroll, by: total)
        }
        on("flick") { argument in
            // `flick <points> [sendevent]`: a trackpad flick towards older messages (negative: the other way) that
            // SwiftUI sees as a real gesture: ~6 frames of finger motion (scroll phase began, changed, ended), then
            // ~40 frames of decaying momentum (momentum phase begin, continue, end), 16 ms apart. Delivered with
            // scrollWheel(with:) on the chat's scroll view, or with `sendevent` through the window (hit-tested).
            let parts = argument.split(separator: " ")
            guard let window = mainWindow, let first = parts.first, let total = Double(first) else { return }
            let scrollViews = allViews(in: window.contentView).compactMap { $0 as? NSScrollView }
                .filter { $0.frame.width > 300 && $0.convert($0.bounds, to: nil).minX > window.frame.width * 0.2 }
            guard let scroll = scrollViews.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else { return }
            let viaWindow = parts.count > 1 && parts[1] == "sendevent"
            // (delta, scroll phase, momentum phase): CGScrollPhase began 1, changed 2, ended 4; momentum begin 1, continue 2, end 3.
            var frames: [(Double, Int64, Int64)] = []
            let fingerFrames = 6, momentumFrames = 40
            let fingerEach = total * 0.4 / Double(fingerFrames)
            for index in 0..<fingerFrames { frames.append((fingerEach, index == 0 ? 1 : 2, 0)) }
            frames.append((0, 4, 0))
            let decay = 0.92
            let momentumStart = total * 0.6 * (1 - decay) / (1 - pow(decay, Double(momentumFrames)))
            for index in 0..<momentumFrames { frames.append((momentumStart * pow(decay, Double(index)), 0, index == 0 ? 1 : 2)) }
            frames.append((0, 0, 3))
            let center = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
            let screenPoint = window.convertPoint(toScreen: center)
            let mainHeight = NSScreen.screens.first?.frame.height ?? 0
            var carry = 0.0
            for (index, frame) in frames.enumerated() {
                carry += frame.0
                let whole = carry.rounded(.towardZero)
                carry -= whole
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(index)) {
                    guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                           wheel1: Int32(whole), wheel2: 0, wheel3: 0) else { return }
                    cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: frame.1)
                    cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: frame.2)
                    cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(whole))
                    cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: whole)
                    cg.location = CGPoint(x: screenPoint.x, y: mainHeight - screenPoint.y)
                    guard let event = NSEvent(cgEvent: cg) else { return }
                    if viaWindow { window.sendEvent(event) } else { scroll.scrollWheel(with: event) }
                    if index < 14 || index % 8 == 0 { ChatProbe.shared.log("flick frame \(index) delta=\(Int(whole)) ev=\(event.scrollingDeltaY) precise=\(event.hasPreciseScrollingDeltas) ph=\(event.phase.rawValue) mph=\(event.momentumPhase.rawValue) clipY=\(Int(scroll.contentView.bounds.minY))") }
                }
            }
        }
        // external: on a locked screen scrollWheel(with:) doesn't move the scroll view, though SwiftUI still tracks
        // scroll phases, so `drag <points> [frames]` moves the clip view itself between phase-began, -changed and -ended events.
        on("drag") { argument in
            let parts = argument.split(separator: " ")
            guard let window = mainWindow, let first = parts.first, let total = Double(first),
                  let scroll = chatScrollView(in: window) else { return }
            let frames = parts.count > 1 ? max(1, Int(parts[1]) ?? 10) : 10
            @MainActor func send(_ delta: Double, _ phase: Int64) {
                scrollEvent(scroll, window: window, delta: delta, phase: phase, line: false)
            }
            ChatProbe.shared.log("drag start total=\(Int(total)) frames=\(frames) clipY=\(Int(scroll.contentView.bounds.minY))")
            send(total > 0 ? 1 : -1, 1)
            let each = total / Double(frames)
            for index in 0..<frames {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(index + 1)) {
                    moveClip(scroll, by: each)
                    send(each, 2)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(frames + 1)) {
                send(0, 4)
                ChatProbe.shared.log("drag end clipY=\(Int(scroll.contentView.bounds.minY))")
            }
        }
        on("wheel") { argument in
            // `wheel <points>`: a mouse wheel towards older messages (negative: the other way): legacy line-unit events
            // with no scroll phase, one per ~40 pt 16 ms apart, each with a matching direct clip move (see `drag`).
            // Logs which phases SwiftUI reports for it.
            guard let window = mainWindow, let total = Double(argument), let scroll = chatScrollView(in: window) else { return }
            let events = max(1, Int(abs(total) / 40))
            ChatProbe.shared.log("wheel start total=\(Int(total)) events=\(events) clipY=\(Int(scroll.contentView.bounds.minY))")
            for index in 0..<events {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(index)) {
                    let each = total / Double(events)
                    moveClip(scroll, by: each)
                    scrollEvent(scroll, window: window, delta: each / 10, phase: 0, line: true)
                }
            }
        }
        on("growchat") { argument in
            guard let count = Int(argument), let id = store.selectedThreadID else { return }
            UserDefaults.standard.set(count, forKey: "PinguDebugTruncate")
            store.threads[id] = store.threads[id]
            ChatProbe.shared.log("growchat \(count)")
        }
        on("jumplatest") { _ in
            // The jump-to-latest button's action, which has no accessibility press.
            NotificationCenter.default.post(name: .pinguDebugJumpLatest, object: nil)
        }
        on("scrollin") { argument in
            // `scrollin sidebar|list|detail <points>`: as scrollby, for one column's scroll view. The list is the
            // List's scroll view, which starts at the window's left edge (it runs under the sidebar); the sidebar's is
            // the other one there; the detail's starts further right. The composer's small scroll views are skipped.
            let parts = argument.split(separator: " ")
            guard let window = mainWindow, parts.count == 2, let total = Double(parts[1]) else { return }
            let tall = allViews(in: window.contentView).compactMap { $0 as? NSScrollView }
                .filter { $0.frame.width > 60 && $0.frame.height > 200 }
            func left(_ view: NSScrollView) -> Bool { view.convert(view.bounds, to: nil).minX < 20 }
            let target: NSScrollView?
            switch parts[0] {
            case "list": target = tall.first { left($0) && String(describing: type(of: $0)).contains("List") }
            case "sidebar": target = tall.first { left($0) && !String(describing: type(of: $0)).contains("List") }
            default: target = tall.filter { !left($0) }.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
            }
            if let target { scrollSteps(target, by: total) }
        }
        on("scrollviews") { path in
            // Every scroll view's frame in window coordinates, to see which one `scrollin` would pick.
            guard let window = mainWindow else { return }
            let lines = allViews(in: window.contentView).compactMap { $0 as? NSScrollView }.map {
                "\(type(of: $0)) \(NSStringFromRect($0.convert($0.bounds, to: nil))) doc=\(Int($0.documentView?.frame.height ?? -1)) y=\(Int($0.contentView.bounds.minY)) flipped=\($0.documentView?.isFlipped ?? false)"
            }
            try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
        on("viewtree") { path in
            // The window's view tree (class, frame in window coordinates, alpha/hidden) from the frame view down, with
            // the separator styles, to find what draws a line under the toolbar.
            guard let window = mainWindow, let root = window.contentView?.superview else { return }
            var lines = ["titlebarSeparatorStyle=\(window.titlebarSeparatorStyle.rawValue) toolbarStyle=\(window.toolbarStyle.rawValue)"]
            if let controller = window.contentViewController as? NSSplitViewController {
                lines += controller.splitViewItems.map { "splitItem \(type(of: $0.viewController)) separator=\($0.titlebarSeparatorStyle.rawValue)" }
            }
            func walk(_ view: NSView, _ depth: Int) {
                guard depth < 14 else { return }
                let frame = view.convert(view.bounds, to: nil)
                if frame.minY > window.frame.height - 120 || frame.height <= 3 || depth < 4 {
                    lines.append("\(String(repeating: " ", count: depth))\(type(of: view)) \(NSStringFromRect(frame)) a=\(view.alphaValue) h=\(view.isHidden)")
                }
                view.subviews.forEach { walk($0, depth + 1) }
            }
            walk(root, 0)
            try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
        on("layers") { path in
            // The window drawn from its layers, with no chat state alongside (works with the screen locked).
            if let window = mainWindow { renderLayers(of: window, to: path) }
        }
        on("sidebarlayers") { path in
            // `layers` with the sidebar's rows drawn over its glass, which a layer render leaves white (screen locked).
            guard let window = mainWindow, let column = SidebarWidth.hostSplitView?.arrangedSubviews.first else { return }
            renderSidebar(column, of: window, to: path)
        }
        on("pulsesample") { path in
            // The opacity of every pulsing dot (the running badges and the Thinking dots) every 0.1 s for 3 s, read
            // from their presentation layers, so the fade and the beat can be checked without a screen (a locked Mac
            // draws no frames). JSON: each dot's kind, frame in the window and samples, with how often the badge's
            // SwiftUI body and the dot's representable ran meanwhile (flat: nothing re-renders per frame).
            guard let root = (mainWindow?.contentView?.superview ?? mainWindow?.contentView)?.layer else { return }
            func pulsing(_ layer: CALayer) -> [CALayer] {
                (layer.animation(forKey: "pulse") == nil ? [] : [layer]) + (layer.sublayers ?? []).flatMap(pulsing)
            }
            let dots = pulsing(root)
            // Filled in the timer's block, which may not change a captured variable.
            final class Samples { var opacity: [[Double]] = [] }
            let samples = Samples()
            samples.opacity = dots.map { _ in [] }
            let before = (bodies: RunningPulse.bodies, updates: RunningPulse.updates)
            let start = CACurrentMediaTime()
            Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { timer in
                MainActor.assumeIsolated {
                    for (index, dot) in dots.enumerated() {
                        samples.opacity[index].append((Double((dot.presentation() ?? dot).opacity) * 100).rounded() / 100)
                    }
                    guard CACurrentMediaTime() - start >= 3 else { return }
                    timer.invalidate()
                    let info: [String: Any] = [
                        "dots": dots.enumerated().map { index, dot in [
                            "kind": dot.animation(forKey: "pulse") is CAKeyframeAnimation ? "thinking" : "running",
                            "frame": NSStringFromRect(root.convert(dot.bounds, from: dot)),
                            "min": samples.opacity[index].min() ?? 0, "max": samples.opacity[index].max() ?? 0,
                            "opacity": samples.opacity[index],
                        ] as [String: Any] },
                        "interval": 0.1,
                        "badgeBodies": ["before": before.bodies, "after": RunningPulse.bodies],
                        "dotUpdates": ["before": before.updates, "after": RunningPulse.updates],
                    ]
                    if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                        try? data.write(to: URL(fileURLWithPath: path))
                    }
                }
            }
        }
        on("front") { path in
            let info: [String: Any] = [
                "frontmost": NSWorkspace.shared.frontmostApplication?.localizedName ?? "none",
                "pinguActive": NSApp.isActive,
                "selection": String(describing: store.selection),
                "drafts": store.drafts,
                "attachments": store.draftAttachments.mapValues { $0.map { "\($0.name) \($0.size)" } },
                "landing": store.landingIDs.count,
                "mainWindowFrame": mainWindow.map { NSStringFromRect($0.frame) } ?? "none",
                "screenRecording": CapturePermissions.screenRecording,
                "accessibility": CapturePermissions.accessibility,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        // Bot Settings sheet tests (the sheet is a child window, so the main-window hooks never see it).
        menuLogPath = "/tmp/pingu-menu-events.\(tag)json"
        observers.append(NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                menuEvents.append(["event": "menu opened", "items": menu.items.map(\.title), "at": Date().timeIntervalSince1970])
                writeMenuLog()
                // `menupick` asked for an item to be chosen once the menu is up: cancel tracking, then run its action.
                guard let title = pendingMenuPick else { return }
                pendingMenuPick = nil
                RunLoop.main.perform(inModes: [.common, .eventTracking, .default]) {
                    MainActor.assumeIsolated {
                        let index = menu.items.firstIndex { $0.title == title }
                        menu.cancelTracking()
                        guard let index else { menuEvents.append(["event": "menupick: no item titled \(title)"]); writeMenuLog(); return }
                        // A real selection runs the item's action after tracking ends, on a later turn.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            MainActor.assumeIsolated {
                                menu.performActionForItem(at: index)
                                menuEvents.append(["event": "menupick: chose \(title)"]); writeMenuLog()
                            }
                        }
                    }
                }
            }
        })
        on("menupick") { title in pendingMenuPick = title }
        on("sheetinfo") { path in
            let windows: [[String: Any]] = NSApp.windows.map { w in
                ["class": String(describing: type(of: w)), "visible": w.isVisible, "isSheet": w.isSheet, "title": w.title, "key": w.isKeyWindow,
                 "frame": NSStringFromRect(w.frame), "isOpenPanel": w is NSOpenPanel, "hasSheet": w.attachedSheet != nil]
            }
            let info: [String: Any] = [
                "windows": windows, "menuEvents": menuEvents,
                "keyFirstResponder": String(describing: NSApp.keyWindow?.firstResponder.map { type(of: $0) }),
                "sheetFirstResponder": String(describing: sheetWindow?.firstResponder.map { type(of: $0) }),
            ]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("sheetlayers") { path in
            guard let window = sheetWindow else { return }
            renderLayers(of: window, to: path)
        }
        on("sheetmouse") { script in
            // `click:x,y` in the sheet window (points from its top-left), posted as events like `mouse` does for the main window.
            let parts = script.split(separator: ":", maxSplits: 1).map(String.init)
            guard let window = sheetWindow, parts.count == 2, parts[0] == "click" else { return }
            let v = parts[1].split(separator: ",").compactMap { Double($0) }
            guard v.count == 2 else { return }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            let point = NSPoint(x: v[0], y: window.frame.height - v[1])
            for (number, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 900 + number, clickCount: 1, pressure: 1) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
        }
        on("editbot") { id in store.editBot(id) }
        on("react") { argument in
            let parts = argument.split(separator: " ").map(String.init)
            guard parts.count == 3 else { return }
            store.toggleReaction(parts[2], messageID: parts[1], in: parts[0])
        }
        // `reactpicker <message|none>` opens or closes the system emoji palette at that message's add button, as the button does.
        on("reactpicker") { id in
            if id.isEmpty || id == "none" { store.reactionPicker = nil } else { store.openReactionPicker(id) }
        }
        on("reactpick") { argument in
            // `reactpick "<message> <emoji>"`: a pick from the open palette, through the catcher text view's insertText(_:replacementRange:)
            // as the input method delivers it; the text view's should-change check turns it into the reaction.
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, store.reactionPicker == parts[0], let catcher = EmojiCatcherView.active, catcher.isOpen else {
                EmojiCatcherView.events.append("reactpick refused \(argument) picker=\(store.reactionPicker ?? "none")")
                return
            }
            catcher.insertText(parts[1], replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        on("emojiclick") { place in
            // `emojiclick chat|button`: a posted left click on the chat's empty top, or on the open palette's add button.
            guard let catcher = EmojiCatcherView.active, let window = catcher.window, let content = window.contentView else { return }
            let point = place == "button"
                ? catcher.convert(NSPoint(x: catcher.bounds.midX, y: catcher.bounds.midY), to: nil)
                : NSPoint(x: content.bounds.midX + 200, y: content.bounds.maxY - 160)
            EmojiCatcherView.events.append("emojiclick \(place) at \(Int(point.x)),\(Int(point.y)) key=\(window.isKeyWindow) active=\(NSApp.isActive)")
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
        }
        on("emojimenu") { action in
            // `emojimenu selectAll:`: a menu action sent down the responder chain, as the Edit menu does.
            let selector = NSSelectorFromString(action)
            var target = NSApp.target(forAction: selector, to: nil, from: nil)
            // external: AppKit gives an inactive app (a locked screen) no key window, so walk the catcher's window instead.
            var responder = EmojiCatcherView.active?.window?.firstResponder
            while target == nil, let candidate = responder {
                target = candidate.responds(to: selector) ? candidate as Any : candidate.supplementalTarget(forAction: selector, sender: nil)
                responder = candidate.nextResponder
            }
            let sent = NSApp.sendAction(selector, to: target, from: nil)
            EmojiCatcherView.events.append("emojimenu \(action) target=\(target.map { "\(type(of: $0))" } ?? "none") sent=\(sent)")
        }
        on("emojiresign") { _ in NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp) }
        on("emojistate") { path in
            // The palette session: the catcher's log, who has first responder, the button's rect on screen and every
            // on-screen window (the palette is another process's window, so layer renders can't show it).
            let catcher = EmojiCatcherView.active
            // The catcher leaves its button when the session ends: the main window is where the keyboard went.
            let window = catcher?.window ?? mainWindow
            let screenHeight = NSScreen.screens.first?.frame.height ?? 0
            var button: [String: Any] = [:]
            if let catcher, catcher.window != nil, let window {
                let rect = window.convertToScreen(catcher.convert(catcher.bounds, to: nil))
                // CGWindow bounds count from the top of the main screen; AppKit's from the bottom.
                button = ["x": rect.minX, "y": screenHeight - rect.maxY, "width": rect.width, "height": rect.height]
            }
            let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []).map { info in
                [
                    "owner": info[kCGWindowOwnerName as String] as? String ?? "",
                    "name": info[kCGWindowName as String] as? String ?? "",
                    "layer": info[kCGWindowLayer as String] as? Int ?? 0,
                    "bounds": info[kCGWindowBounds as String] ?? [:],
                ] as [String: Any]
            }
            let info: [String: Any] = [
                "picker": store.reactionPicker ?? "none",
                "open": catcher?.isOpen ?? false,
                "catcherIsFirstResponder": catcher != nil && window?.firstResponder === catcher,
                // The system's current text input context is the catcher's: where the palette's picks go.
                "contextIsCurrent": catcher?.contextIsCurrent ?? false,
                "currentContextClient": NSTextInputContext.current.map { "\(type(of: $0.client))" } ?? "none",
                "catcherText": catcher?.string ?? "",
                "keyWindow": window?.isKeyWindow ?? false,
                "firstResponder": window?.firstResponder.map { "\(type(of: $0))" } ?? "none",
                "buttonOnScreen": button,
                "events": EmojiCatcherView.events,
                "windows": windows,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        // `reacthover on|off`: shows the add-reaction buttons that wait for the pointer, as a hover does.
        on("reacthover") { mode in store.debugReactionHover = mode == "on" }
        on("popoverlayers") { path in
            // The open popover's window drawn from its layers, with the screen locked.
            guard let window = NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }) else { return }
            renderLayers(of: window, to: path)
        }
        on("serverurl") { url in store.setServerURL(url) }
        on("serverdefault") { path in
            let info: [String: Any] = [
                "bundleID": PinguDefaults.bundleID,
                "infoPlistDefault": Bundle.main.object(forInfoDictionaryKey: "PinguDefaultServerURL") as? String ?? "missing",
                "defaultServerURL": PinguDefaults.serverURL,
                "resolvedWithNothingSaved": AppStore.resolveServerURL(saved: nil),
                "current": store.serverURLString, "serverName": store.serverName, "needsServerURL": store.needsServerURL,
                "copyright": Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String ?? "missing",
            ]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("botstate") { json in
            // `{"bot": id, "path": file}`: the bot as the running app holds it (what the sidebar draws from), and whether its photo is cached.
            struct Query: Decodable { var bot: String; var path: String }
            guard let query = try? JSONDecoder().decode(Query.self, from: Data(json.utf8)) else { return }
            let bot = store.bot(query.bot)
            let version = bot?.avatarVersion
            let info: [String: Any] = [
                "bot": query.bot, "name": bot?.name ?? "none", "emoji": bot?.emoji ?? "none", "avatarVersion": version ?? "none",
                "photoCached": version.map { BotAvatarCache.shared.cached(botID: query.bot, version: $0) != nil } ?? false,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: query.path))
            }
        }
        on("closepanel") { _ in
            // Cancels an open file panel (the real click test opens one that nobody is there to answer).
            for case let panel as NSOpenPanel in NSApp.windows { panel.cancel(nil) }
        }
        on("pickphoto") { path in
            // Runs what the file panel's completion runs, with that file (Bot Settings must be open).
            NotificationCenter.default.post(name: .pinguDebugPickPhoto, object: path)
        }
        // Voice notes: drive the composer's recorder without a mouse. `-PinguDebugVoiceFile <path>` stands in for the microphone.
        on("voicejoin") { argument in
            // "[cancel:<seconds>] <out.json> <a.m4a> <b.m4a>…": joins the files and writes the length of each and of the result,
            // the pieces left out, the waveform kept (three bars per piece, valued by piece number) and the files the join
            // left in the recordings folder. `cancel:` cancels the join that many seconds in, as a resume during it does.
            var parts = argument.split(separator: " ").map(String.init)
            var cancelAfter: TimeInterval?
            if let first = parts.first, first.hasPrefix("cancel:") {
                cancelAfter = TimeInterval(first.dropFirst("cancel:".count))
                parts.removeFirst()
            }
            guard parts.count >= 3 else { return }
            let inputs = parts.dropFirst().map { URL(fileURLWithPath: $0) }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PinguVoice", isDirectory: true)
            let listFolder = { Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []) }
            Task { @MainActor in
                var info: [String: Any] = ["inputs": inputs.map { (try? AVAudioFile(forReading: $0)).map { Double($0.length) / $0.fileFormat.sampleRate } ?? -1 }]
                let before = listFolder()
                let (url, duration, skipped, error) = await VoiceRecorder.debugJoin(inputs, cancelAfter: cancelAfter)
                info["joined"] = error == nil ? url.path : "failed"
                info["error"] = error ?? "none"
                info["joinedDuration"] = duration
                info["bytes"] = error == nil ? (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 : 0
                info["skipped"] = skipped
                let bars = inputs.indices.flatMap { Array(repeating: Float($0), count: 3) }
                info["levelsKept"] = VoiceRecorder.keptLevels(bars, dropping: skipped, marks: inputs.indices.map { $0 * 3 }).map(Int.init)
                info["leftInFolder"] = listFolder().subtracting(before).subtracting(error == nil ? [url.lastPathComponent] : []).sorted()
                if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: parts[0]))
                }
            }
        }
        on("voiceframes") { path in
            // The window-space frame of every voice control that is on screen (reported by the views themselves), with the
            // window's own frame: proves what is laid out when a layer render leaves SF Symbols and glass out.
            let window = mainWindow
            let rows = VoiceDebugFrames.frames.mapValues { NSStringFromRect(NSRect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height)) }
            let info: [String: Any] = ["window": window.map { NSStringFromRect($0.frame) } ?? "none", "contentSize": window.map { NSStringFromSize($0.contentLayoutRect.size) } ?? "none", "controls": rows]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        // Question card answer field, in the open thread. `questiontype "<qid> <words>"` fills the field as typing does;
        // `questionpick "<qid> <option index>"` and `questionsend <qid>` run what the option and send buttons run;
        // `questionvoice <qid>` / `questionvoicestop <qid>` press the field's mic and stop; `questionstate "<qid> <file.json>"`
        // writes the field (text, voice note, recorder mode) and the card (state, answer).
        func card(_ qid: String) -> (threadID: String, question: Question)? {
            guard let threadID = store.selectedThreadID,
                  let question = store.messages[threadID]?.reversed().lazy.compactMap({ $0.meta?.questions?.last { $0.id == qid } }).first
            else { return nil }
            return (threadID, question)
        }
        on("questiontype") { argument in
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard let qid = parts.first, let found = card(qid) else { return }
            QuestionAnswering.draft(qid, in: found.threadID).text = parts.count > 1 ? parts[1] : ""
        }
        on("questionpick") { argument in
            let parts = argument.split(separator: " ").map(String.init)
            guard parts.count == 2, let index = Int(parts[1]), let found = card(parts[0]),
                  let option = found.question.orderedOptions.first(where: { $0.index == index }) else { return }
            QuestionAnswering.submit(found.question.id, option: option, in: found.threadID, store: store)
        }
        on("questionsend") { qid in
            guard let found = card(qid) else { return }
            QuestionAnswering.submit(qid, option: nil, in: found.threadID, store: store)
        }
        on("questionvoice") { qid in
            guard let found = card(qid) else { return }
            QuestionAnswering.record(QuestionAnswering.draft(qid, in: found.threadID), store: store)
        }
        on("questionvoicestop") { qid in
            guard let found = card(qid) else { return }
            QuestionAnswering.finishRecording(QuestionAnswering.draft(qid, in: found.threadID), store: store)
        }
        on("questionstate") { argument in
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, let found = card(parts[0]) else { return }
            let draft = QuestionAnswering.draft(parts[0], in: found.threadID)
            let info: [String: Any] = [
                "thread": found.threadID, "qid": parts[0], "text": draft.text, "hasContent": draft.hasContent,
                "voice": draft.voice.map { ["name": $0.name, "bytes": $0.data.count, "durationSec": $0.voice?.durationSec ?? 0] as [String: Any] } ?? NSNull(),
                "recorder": draft.recorder.map { String(describing: $0.mode) } ?? "none",
                "state": found.question.state.rawValue, "answer": found.question.answer ?? NSNull(),
                "toast": store.toast ?? NSNull(),
            ]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: parts[1]))
            }
        }
        on("fieldfocus") { argument in
            // `fieldfocus '<main|sheet|settings|panel> <placeholder>'`: gives the keyboard to the text field whose
            // placeholder starts with that text (a search field too), as a click in it does.
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, let window = debugWindow(parts[0]) else { return }
            let field = allViews(in: window.contentView).compactMap { $0 as? NSTextField }.first {
                ($0.placeholderString ?? $0.placeholderAttributedString?.string ?? "").hasPrefix(parts[1])
            }
            guard let field else { return }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(field)
        }
        on("fieldinfo") { path in
            // Each visible window's first responder (its text, selection and marked text) and its text fields, as JSON.
            let windows = NSApp.windows.filter { $0.isVisible && $0.contentView != nil }.map { window -> [String: Any] in
                let responder = window.firstResponder
                var info: [String: Any] = ["window": window.title, "class": String(describing: type(of: window)), "isSheet": window.isSheet,
                                           "firstResponder": responder.map { String(describing: type(of: $0)) } ?? "none"]
                if let editor = responder as? NSTextView {
                    info["text"] = editor.string
                    info["selection"] = NSStringFromRange(editor.selectedRange())
                    info["hasMarkedText"] = editor.hasMarkedText()
                    info["isFieldEditor"] = editor.isFieldEditor
                    info["editing"] = (editor.delegate as? NSTextField).map { String(describing: type(of: $0)) } ?? "none"
                }
                info["fields"] = allViews(in: window.contentView).compactMap { $0 as? NSTextField }.filter(\.isEditable).map {
                    ["class": String(describing: type(of: $0)), "placeholder": $0.placeholderString ?? $0.placeholderAttributedString?.string ?? "",
                     "text": $0.stringValue, "lines": $0.usesSingleLineMode ? "single" : "multi"]
                }
                return info
            }
            if let data = try? JSONSerialization.data(withJSONObject: windows, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("fieldmark") { argument in
            // `fieldmark '<main|sheet|settings|panel> <text>'`: puts the text in the focused field as marked text, as an
            // input method does while composing a word (Telex, kana before conversion).
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, let editor = debugWindow(parts[0])?.firstResponder as? NSTextView else { return }
            editor.setMarkedText(parts[1], selectedRange: NSRange(location: (parts[1] as NSString).length, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        on("keyequiv") { argument in
            // `keyequiv '<main|sheet|settings|panel> return'`: one key press as the key window gets it. AppKit offers a
            // key window's key equivalents (a default button's Return) the press before its field editor sees it; while
            // the screen is locked there's no key window, so `key` presses skip that step. Unclaimed, it's posted as `key`.
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, let window = debugWindow(parts[0]), let press = DebugKeyPress(parts[1]) else { return }
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.keyEvent(with: type, location: .zero, modifierFlags: press.flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: window.windowNumber, context: nil, characters: press.characters,
                                 charactersIgnoringModifiers: press.charactersIgnoringModifiers, isARepeat: false, keyCode: press.keyCode)
            }
            guard let down = event(.keyDown), !window.performKeyEquivalent(with: down) else { return }
            NSApp.postEvent(down, atStart: false)
            if let up = event(.keyUp) { NSApp.postEvent(up, atStart: false) }
        }
        on("renamethread") { id in
            // Opens the Rename alert for that thread, as the row's Rename… does.
            store.renamingThread = store.threads[id]
        }
        on("voicestart") { _ in VoiceComposerModel.current?.clickToRecord() }
        on("voicepause") { _ in VoiceComposerModel.current?.pause() }
        on("voiceresume") { _ in VoiceComposerModel.current?.resumeRecording() }
        on("voicesend") { _ in NotificationCenter.default.post(name: .pinguDebugVoiceSend, object: nil) }
        on("voicecancel") { _ in VoiceComposerModel.current?.cancel(animated: false) }
        on("voiceinfo") { path in
            // The recorder's state, for tests over SSH.
            var info: [String: Any] = ["permission": String(describing: MicPermission.current)]
            if let model = VoiceComposerModel.current {
                let recorder = model.recorder
                info["mode"] = String(describing: model.mode)
                info["recorder"] = String(describing: recorder.state)
                info["elapsed"] = recorder.elapsed
                info["levels"] = recorder.levels.count
                info["lastLevel"] = recorder.levels.last.map { Double($0) } ?? 0
                info["preparing"] = recorder.preparing
                info["reviewFile"] = recorder.reviewFile?.path ?? "none"
                info["reviewBytes"] = recorder.reviewFile.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
                info["denied"] = model.deniedShown
            } else {
                info["mode"] = "no composer"
            }
            let player = VoicePlayer.shared
            info["playerCurrent"] = player.currentID ?? "none"
            info["playerPlaying"] = player.isPlaying
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("focusname") { _ in NotificationCenter.default.post(name: .pinguDebugFocusName, object: nil) }
        on("botsheet") { command in NotificationCenter.default.post(name: .pinguDebugBotSheet, object: command) }
        on("dropsim") { json in
            // Replays a drop on the composer's text view without a real drag (the screen can be locked): builds a
            // pasteboard the way Finder or screencaptureui would, drives the dragging calls in AppKit's order and
            // writes what each returned, the text, the registered drag types and the draft's attachments.
            guard let data = FileManager.default.contents(atPath: json),
                  let sim = try? JSONDecoder().decode(DropSim.self, from: data) else { return }
            runDropSim(sim, store: store)
        }
        on("composertype") { json in
            // Types into the composer on screen through its text view, so the text takes the normal road to the draft.
            // `{"text":"hi"}`, plus `"replace":true` to overwrite what is there and `"repeat":n,"interval":s` for a burst of n pieces.
            struct Typing: Decodable { var text: String; var replace: Bool?; var `repeat`: Int?; var interval: Double? }
            guard let typing = try? JSONDecoder().decode(Typing.self, from: Data(json.utf8)),
                  let window = mainWindow, let textView = findComposer(in: window.contentView) else { return }
            window.makeFirstResponder(textView)
            if typing.replace == true { textView.selectAll(nil) } else { textView.moveToEndOfDocument(nil) }
            let total = max(1, typing.repeat ?? 1)
            @MainActor func type(_ index: Int) {
                guard index < total else { return }
                textView.insertText(total > 1 ? "\(typing.text)\(index) " : typing.text, replacementRange: textView.selectedRange())
                if index + 1 < total {
                    DispatchQueue.main.asyncAfter(deadline: .now() + (typing.interval ?? 0.05)) { MainActor.assumeIsolated { type(index + 1) } }
                }
            }
            type(0)
        }
        on("composersend") { _ in
            // The composer on screen sends its text, as the send button does.
            NotificationCenter.default.post(name: .pinguDebugComposerSend, object: nil)
        }
        on("composerprobe") { json in
            struct Step: Decodable { var at: Double; var op: String; var text: String? }
            struct Probe: Decodable { var path: String; var seconds: Double; var steps: [Step] }
            guard let probe = try? JSONDecoder().decode(Probe.self, from: Data(json.utf8)),
                  let window = mainWindow, let textView = findComposer(in: window.contentView) else { return }
            let coordinator = textView.delegate as? ComposerTextView.Coordinator
            window.makeFirstResponder(textView)
            textView.moveToEndOfDocument(nil)
            let start = Date()
            var samples: [[String: Any]] = []
            var last = ""
            @MainActor func sample(_ event: String) {
                let binding = coordinator?.parent.text ?? "<no coordinator>"
                let marked = textView.hasMarkedText()
                let syncs = coordinator?.debugSyncs ?? -1
                let views = NSApp.windows.flatMap { allComposers(in: $0.contentView?.superview ?? $0.contentView) }
                let texts = views.map { $0 === textView ? "*" + $0.string : $0.string }
                let markedText = marked ? (textView.attributedSubstring(forProposedRange: textView.markedRange(), actualRange: nil)?.string ?? "?") : ""
                let key = "\(textView.string)|\(binding)|\(marked)|\(syncs)|\(texts)|\(markedText)"
                guard !event.isEmpty || key != last else { return }
                last = key
                samples.append(["ms": (Date().timeIntervalSince(start) * 10000).rounded() / 10, "event": event, "shown": textView.string,
                                "binding": binding, "marked": marked, "markedRange": NSStringFromRange(textView.markedRange()),
                                "markedText": markedText, "lastSynced": coordinator?.lastSynced ?? "", "views": texts,
                                "frame": NSStringFromRect(textView.frame), "clip": NSStringFromRect(textView.enclosingScrollView?.contentView.bounds ?? .zero),
                                "syncs": syncs, "toast": store.toast ?? ""])
            }
            sample("start")
            composerProbeMark = { sample($0) }
            for step in probe.steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + step.at) {
                    MainActor.assumeIsolated {
                        let text = step.text ?? ""
                        let none = NSRange(location: NSNotFound, length: 0)
                        switch step.op {
                        case "mark": textView.setMarkedText(text, selectedRange: NSRange(location: (text as NSString).length, length: 0), replacementRange: none)
                        case "commit": textView.insertText(text, replacementRange: none)
                        case "return": textView.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                        case "send": NotificationCenter.default.post(name: .pinguDebugComposerSend, object: nil)
                        default: break
                        }
                        sample("\(step.op) \(text)")
                    }
                }
            }
            let timer = Timer(timeInterval: 0.005, repeats: true) { timer in
                MainActor.assumeIsolated {
                    sample("")
                    guard Date().timeIntervalSince(start) >= probe.seconds else { return }
                    timer.invalidate()
                    sample("end")
                    composerProbeMark = nil
                    if let data = try? JSONSerialization.data(withJSONObject: samples, options: [.prettyPrinted]) {
                        try? data.write(to: URL(fileURLWithPath: probe.path))
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
        }
        on("composermark") { label in composerProbeMark?(label) }
        on("screencapture") { json in
            guard let arguments = try? JSONDecoder().decode([String].self, from: Data(json.utf8)) else { return }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = arguments
            try? process.run()
        }
        on("composerframe") { path in
            guard let window = mainWindow, let textView = findComposer(in: window.contentView),
                  let scroll = textView.enclosingScrollView, let screen = window.screen ?? NSScreen.main else { return }
            let rect = window.convertToScreen(scroll.convert(scroll.bounds, to: nil))
            let info: [String: Any] = ["x": rect.minX, "y": screen.frame.maxY - rect.maxY, "w": rect.width, "h": rect.height,
                                       "window": NSStringFromRect(window.frame), "screen": NSStringFromRect(screen.frame),
                                       "screenRecording": CapturePermissions.screenRecording, "active": NSApp.isActive]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("composerstate") { path in
            // What the composer shows, what the store holds and what is in the drafts file.
            let shown = mainWindow.flatMap { findComposer(in: $0.contentView)?.string }
            let file = DraftCache.fileURL(server: store.serverURLString).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "<no file>"
            let info: [String: Any] = ["selection": String(describing: store.selection), "composerText": shown ?? "<no composer>",
                                       "drafts": store.drafts, "file": file, "hasLoadedOnce": store.hasLoadedOnce,
                                       "someThreadIDs": Array(store.threads.keys.sorted().suffix(5)),
                                       "server": store.serverURLString, "toast": store.toast ?? "",
                                       "attachments": store.draftAttachments.mapValues { $0.map(\.name) }]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("quit") { _ in NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0) }
        on("videocompress") { value in
            for (key, list) in store.draftAttachments {
                for attachment in list where attachment.isVideo { store.setCompress(value != "off", attachment: attachment.id, in: key) }
            }
        }
        on("attachvideo") { path in
            NotificationCenter.default.post(name: .pinguDebugAttachVideo, object: path)
        }
        on("videoplay") { argument in
            if argument == "close" {
                VideoPresenter.openWindows.forEach { $0.close() }
                return
            }
            guard case .thread(let id)? = store.selection else { return }
            let refs = store.messageList(id).items.flatMap { message in
                (message.meta?.attachments ?? []).filter { $0.video != nil }.map { (message, $0) }
            }
            guard let (message, ref) = refs.last, let url = store.attachmentURL(ref, threadID: message.threadId) else { return }
            VideoPresenter.play(url, title: ref.name)
        }
        on("videostate") { path in
            let drafts = store.draftAttachments.mapValues { list in
                list.map { attachment -> [String: Any] in
                    var entry: [String: Any] = ["name": attachment.name, "bytes": attachment.size]
                    if let video = attachment.video {
                        entry["compress"] = video.compress
                        entry["durationSec"] = video.durationSec
                        entry["width"] = video.width
                        entry["height"] = video.height
                        entry["poster"] = video.poster?.count ?? 0
                    }
                    return entry
                }
            }
            var sent: [[String: Any]] = []
            if case .thread(let id)? = store.selection {
                for message in store.messageList(id).items {
                    for ref in message.meta?.attachments ?? [] where ref.video != nil {
                        sent.append(["message": message.id, "name": ref.name, "url": ref.url ?? "", "size": ref.size ?? 0,
                                     "sha256": ref.sha256 ?? "", "posterUrl": ref.video?.posterUrl ?? "",
                                     "durationSec": ref.video?.durationSec ?? 0, "original": ref.video?.original ?? false])
                    }
                }
            }
            let info: [String: Any] = ["drafts": drafts, "uploads": store.uploadProgress.mapValues { $0.fraction },
                                       "sent": sent, "videoWindows": VideoPresenter.openWindows.count,
                                       "selection": String(describing: store.selection), "toast": store.toast ?? ""]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("composersweep") { json in
            // Puts text in the composer, steps the window through a range of widths and samples the
            // composer every frame at each one, counting scroller and height flips (layout loops).
            struct Sweep: Decodable { var text: String; var from: Double; var to: Double; var step: Double; var path: String }
            guard let sweep = try? JSONDecoder().decode(Sweep.self, from: Data(json.utf8)), sweep.step > 0,
                  let window = mainWindow, let textView = findComposer(in: window.contentView),
                  let scrollView = textView.enclosingScrollView else { return }
            window.makeFirstResponder(textView)
            textView.selectAll(nil)
            textView.insertText(sweep.text, replacementRange: textView.selectedRange())
            var widths: [Double] = []
            var width = sweep.from
            while width <= sweep.to { widths.append(width); width += sweep.step }
            var results: [[String: Any]] = []
            @MainActor func sample() -> String {
                let scroller = scrollView.hasVerticalScroller && !(scrollView.verticalScroller?.isHidden ?? true)
                return "\(scroller ? "S" : "-") w\(Int(textView.frame.width)) h\(Int(scrollView.frame.height)) y\(Int(scrollView.contentView.bounds.minY))"
            }
            @MainActor func run(_ index: Int) {
                guard index < widths.count else {
                    let flipping = results.filter { ($0["changes"] as? Int ?? 0) > 2 }.count
                    let out: [String: Any] = ["widths": results.count, "flipping": flipping, "results": results]
                    if let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]) {
                        try? data.write(to: URL(fileURLWithPath: sweep.path))
                    }
                    return
                }
                var frame = window.frame
                frame.size.width = widths[index]
                window.setFrame(frame, display: true)
                var samples: [String] = []
                // Let 0.15 s settle, then sample every frame for 0.5 s.
                @MainActor func tick(_ count: Int) {
                    if count > 9 { samples.append(sample()) }
                    guard count >= 39 else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { MainActor.assumeIsolated { tick(count + 1) } }
                        return
                    }
                    let changes = zip(samples, samples.dropFirst()).filter { $0 != $1 }.count
                    results.append(["window": widths[index], "changes": changes, "states": Array(Set(samples)).sorted()])
                    run(index + 1)
                }
                tick(0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { run(0) } }
        }
        on("settings") { path in
            // Opens the Settings window and draws it from its layers (works with the screen locked).
            NSApp.activate()
            openSettings?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if let window = settingsWindow { renderLayers(of: window, to: path, settings: true) }
            }
        }
        on("settingspane") { id in
            // Selects a Settings pane by id: general, appearance, notifications, bots, capture, permissions, about.
            UserDefaults.standard.set(id, forKey: SettingsPane.storageKey)
        }
        on("settingsresize") { size in
            // `settingsresize 1100x760`: sets the Settings window's content size, keeping its top edge.
            let parts = size.split(separator: "x").compactMap { Double($0) }
            guard parts.count == 2, let window = settingsWindow else { return }
            var frame = window.frame
            let top = frame.maxY
            frame.size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: parts[0], height: parts[1])).size
            frame.origin.y = top - frame.height
            window.setFrame(frame, display: true)
        }
        on("settingskey") { key in
            // `settingskey up|down`: sends that arrow key to the Settings window, as typing would.
            guard let window = settingsWindow else { return }
            let scalar = key == "up" ? NSUpArrowFunctionKey : NSDownArrowFunctionKey
            let text = String(UnicodeScalar(UInt32(scalar))!)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [.numericPad, .function], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                                                isARepeat: false, keyCode: key == "up" ? 126 : 125) {
                    window.sendEvent(event)
                }
            }
        }
        on("settingsclose") { _ in settingsWindow?.close() }
        on("settingsinfo") { path in
            // The Settings window's frame, selected pane, first responder and whether it can be resized, as JSON.
            guard let window = settingsWindow else { try? "no settings window".write(toFile: path, atomically: true, encoding: .utf8); return }
            let responder = window.firstResponder
            let info: [String: Any] = [
                "frame": NSStringFromRect(window.frame),
                "width": window.frame.width, "height": window.frame.height,
                "contentWidth": window.contentLayoutRect.width, "contentHeight": window.contentLayoutRect.height,
                "resizable": window.styleMask.contains(.resizable),
                "minSize": NSStringFromSize(window.minSize), "contentMinSize": NSStringFromSize(window.contentMinSize),
                "title": window.title,
                "identifier": window.identifier?.rawValue ?? "", "windowID": "\(ObjectIdentifier(window).hashValue) #\(window.windowNumber)", "releasedWhenClosed": window.isReleasedWhenClosed, "mask": window.styleMask.rawValue,
                "pane": UserDefaults.standard.string(forKey: SettingsPane.storageKey) ?? "",
                "firstResponder": responder.map { String(describing: type(of: $0)) } ?? "none",
                "firstResponderIsTextField": responder is NSText || responder is NSTextField,
                "isKey": window.isKeyWindow,
                "buttons": debugButtons(in: window),
                "attachedSheet": window.attachedSheet?.title ?? "none",
            ]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("rowsflip") { _ in
            // Row layout checks: the sample rows change state while on screen.
            DebugRows.flipped = true
            store.applyDebugRows()
        }
        on("appearance") { mode in
            NSApp.appearance = mode == "dark" ? NSAppearance(named: .darkAqua) : mode == "light" ? NSAppearance(named: .aqua) : nil
        }
        on("key") { script in
            // `key '⌥⌘down'`, `key 'cmd+shift+u'`, `key 'down down return'`: posts each key press to the app's queue as the
            // keyboard does, so main-menu key equivalents and the first responder handle it. `settings:` first sends to
            // Settings, `sheet:` to the open sheet.
            var spec = script
            var window = mainWindow
            if spec.hasPrefix("settings:") { spec = String(spec.dropFirst(9)); window = settingsWindow }
            if spec.hasPrefix("sheet:") { spec = String(spec.dropFirst(6)); window = sheetWindow }
            if spec.hasPrefix("panel:") { spec = String(spec.dropFirst(6)); window = openedMenuBarPanel }
            guard let window else { return }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            let presses = spec.split(separator: " ").compactMap { DebugKeyPress(String($0)) }
            @MainActor func post(_ index: Int) {
                guard index < presses.count else { return }
                let press = presses[index]
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: press.flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, characters: press.characters,
                                                    charactersIgnoringModifiers: press.charactersIgnoringModifiers, isARepeat: false, keyCode: press.keyCode) {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
                guard index + 1 < presses.count else { return }
                // Each press gets the menu bar as the one before left it, as a person's next press does.
                syncMenuBar { post(index + 1) }
            }
            syncMenuBar { post(0) }
        }
        on("menusync") { argument in
            // While the screen is locked the app can't become active and has no key window, and SwiftUI then leaves
            // the menu bar as it first built it (titles, enabled items, Go's bots), so key equivalents hit stale items.
            // `menusync <file.json>` tries each step an active app gets, one at a time, and writes the Thread menu
            // after each, to find the one that brings it up to date. `menusync mode:<step,step>` makes the `key` hook
            // run those steps before every press (`mode:` alone stops it).
            if argument.hasPrefix("mode:") {
                menuSyncSteps = argument.dropFirst(5).split(separator: ",").map(String.init)
                return
            }
            func threadMenu() -> [String] {
                guard let menu = NSApp.mainMenu?.items.first(where: { $0.title == "Thread" })?.submenu else { return [] }
                menu.update()
                return menu.items.filter { !$0.isSeparatorItem }.map { "\($0.title)\($0.isEnabled ? "" : " disabled")" }
            }
            let delegates = (NSApp.mainMenu?.items ?? []).compactMap { item in
                item.submenu.map { "\(item.title): \($0.delegate.map { String(describing: type(of: $0)) } ?? "none")" }
            }
            var log: [[String: Any]] = [["step": "start", "thread": threadMenu(), "delegates": delegates,
                                         "mainMenuDelegate": NSApp.mainMenu?.delegate.map { String(describing: type(of: $0)) } ?? "none"]]
            let names = menuSyncStepNames
            @MainActor func run(_ index: Int) {
                guard index < names.count else {
                    if let data = try? JSONSerialization.data(withJSONObject: log, options: [.prettyPrinted]) {
                        try? data.write(to: URL(fileURLWithPath: argument))
                    }
                    return
                }
                runMenuSyncStep(names[index])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    MainActor.assumeIsolated {
                        log.append(["step": names[index], "thread": threadMenu()])
                        run(index + 1)
                    }
                }
            }
            run(0)
        }
        on("navstate") { path in
            // Keyboard checks: where the selection is, what the list holds, who has the keyboard, and the menu bar's items.
            // While the screen is locked the app can't become active, so there is no key window: the main window's
            // first responder is the one key presses reach.
            let responder = (NSApp.keyWindow ?? mainWindow)?.firstResponder
            func row(_ t: ChatThread) -> String {
                "\(t.id)\(t.unread ? " unread" : "")\(t.needsYou ? " needsYou" : "")\(t.archived ? " archived" : "")\(t.status.isActive ? " active" : "") \(t.title) | \(t.preview ?? "")"
            }
            var info: [String: Any] = [
                "sidebar": String(describing: store.sidebarSelection),
                "selection": String(describing: store.selection),
                "list": store.listedThreads.map(row),
                "search": store.threadSearch,
                "routine": store.routineSelection ?? "nil",
                "routinesUnread": store.routinesHaveUnread,
                "routineRuns": store.routineSelection.map { store.routineRuns($0).map { "\(row($0))\($0.promoted ? " promoted" : "")" } } ?? [],
                "cosList": store.threadsNeedingYouFirst(for: PinguDefaults.chiefOfStaff).map(row),
                "menuBar": store.inboxThreads.prefix(8).map(\.id),
                "keyWindow": NSApp.keyWindow?.title ?? "none",
                "active": NSApp.isActive,
                "firstResponder": responder.map { String(describing: type(of: $0)) } ?? "none",
                "composerFocused": responder is PastingTextView,
                "listFocused": responder is NSTableView,
                "searchFocused": (responder as? NSTextView)?.isFieldEditor == true,
                "composerFocusRequest": store.composerFocusRequest,
                "commandsBodyCount": PinguCommands.debugBodyCount,
            ]
            var menus: [String: [String]] = [:]
            // The menus as a person opening them would see them (see `menusync`).
            if !NSApp.isActive { for step in menuSyncSteps { runMenuSyncStep(step) } }
            for item in NSApp.mainMenu?.items ?? [] {
                guard let menu = item.submenu else { continue }
                menu.update()
                menus[item.title] = menu.items.map { i in
                    let mods = i.keyEquivalentModifierMask
                    let key = i.keyEquivalent.isEmpty ? "" : (mods.contains(.control) ? "⌃" : "") + (mods.contains(.option) ? "⌥" : "") + (mods.contains(.shift) ? "⇧" : "")
                        + (mods.contains(.command) ? "⌘" : "") + DebugKeyPress.name(of: i.keyEquivalent)
                    return i.isSeparatorItem ? "---" : "\(i.title) [\(key)]\(i.isEnabled ? "" : " disabled")"
                }
            }
            info["menus"] = menus
            // The sidebar's rows with each one's centre from the window's top-left, for `mouse click:x,y` (the layer
            // render doesn't draw the sidebar's glass, so its rows can't be found by eye).
            if let window = mainWindow {
                info["sidebarRows"] = RailHoverLabel.anchors.compactMap { title, box -> String? in
                    guard let view = box.view, view.window === window else { return nil }
                    let frame = view.convert(view.bounds, to: nil)
                    return "\(title) @ \(Int(frame.midX)),\(Int(window.frame.height - frame.midY))"
                }.sorted()
            }
            // Lists in the window, with each row's centre from the top-left, for `mouse click:x,y`.
            if let window = mainWindow {
                info["tables"] = allViews(in: window.contentView).compactMap { $0 as? NSTableView }.map { table -> [String: Any] in
                    let frame = table.convert(table.visibleRect, to: nil)
                    return ["class": String(describing: type(of: table)), "rows": table.numberOfRows, "selectedRow": table.selectedRow,
                            "visible": "\(Int(frame.minX)),\(Int(window.frame.height - frame.maxY)) \(Int(frame.width))x\(Int(frame.height))",
                            "rowCentres": (0..<min(table.numberOfRows, 12)).map { row -> String in
                                let r = table.convert(table.rect(ofRow: row), to: nil)
                                return "\(Int(r.midX)),\(Int(window.frame.height - r.midY))"
                            }]
                }
            }
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        on("login") { argument in
            // Claude login banners: `start <account>`, `code <account>=<code>` (fills the field), `done <account>`,
            // `cancel <account>`, `click …` (below), or `state <file.json>` (the logins, requests, errors, codes and
            // sign-in pages opened).
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return }
            switch parts[0] {
            case "start": store.startLogin(parts[1])
            case "done": store.submitLoginCode(parts[1])
            case "cancel": store.cancelLogin(parts[1])
            case "code":
                let pair = parts[1].split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count == 2 { store.loginCodes[pair[0]] = pair[1] }
            case "click":
                // `click <account> <Re-sign-in|Done|Cancel|Cancel starting|title>|<file.txt>`: a real mouse click on that
                // control, at the place the banner reported (`LoginProbe`); the file says where, or which ones it knew.
                let click = parts[1].split(separator: "|", maxSplits: 1).map(String.init)
                guard click.count == 2, let window = mainWindow else { return }
                guard let frame = LoginProbe.frames[click[0]] else {
                    try? "not found \"\(click[0])\"; known: \(LoginProbe.frames.keys.sorted().joined(separator: ", "))"
                        .write(toFile: click[1], atomically: true, encoding: .utf8)
                    return
                }
                NSApp.activate()
                window.makeKeyAndOrderFront(nil)
                let point = NSPoint(x: frame.midX, y: window.frame.height - frame.midY)
                for (index, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
                    if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: index + 1, clickCount: 1, pressure: 1) {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
                try? "clicked \"\(click[0])\" at \(Int(frame.midX)),\(Int(frame.midY)) (frame \(NSStringFromRect(frame)))"
                    .write(toFile: click[1], atomically: true, encoding: .utf8)
            case "state":
                let info: [String: Any] = [
                    "logins": store.claudeLogins.map { login -> [String: Any] in
                        ["account": login.account, "email": login.email ?? "", "kind": login.kind.rawValue, "method": login.method.rawValue,
                         "flow": login.flow.map { "\($0.state.rawValue) \($0.url?.absoluteString ?? "-") \($0.error ?? "")" } ?? "none",
                         "alertThreadId": login.alertThreadId ?? ""]
                    },
                    "requests": store.loginRequests.mapValues { String(describing: $0) },
                    "errors": store.loginErrors,
                    "codes": store.loginCodes,
                    "startedHere": store.loginsStartedHere.sorted(),
                    "openedPages": store.debugOpenedLoginPages,
                    "copiedCommands": store.debugCopiedCommands,
                    "selection": String(describing: store.selection),
                    "probes": LoginProbe.frames.mapValues { NSStringFromRect($0) },
                    "window": mainWindow.map { window -> [String: String] in
                        ["frame": NSStringFromRect(window.frame), "screen": window.screen.map { NSStringFromRect($0.visibleFrame) } ?? "none",
                         "contentView": window.contentView.map { NSStringFromRect($0.frame) } ?? "none",
                         "fitting": window.contentView.map { NSStringFromSize($0.fittingSize) } ?? "none",
                         "minSize": NSStringFromSize(window.contentMinSize)]
                    } ?? [:],
                ]
                if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: parts[1]))
                }
            default: break
            }
        }
    }

    private final class TickLogger: NSObject {
        var handler: ((CADisplayLink) -> Void)?
        @objc func tick(_ link: CADisplayLink) { handler?(link) }
    }

    /// Scrolls a scroll view by `total` points (positive towards the top, negative towards the end) in 40 pt steps a frame apart.
    private static func scrollSteps(_ scroll: NSScrollView, by total: Double) {
        let steps = max(1, Int(abs(total) / 40))
        for index in 0..<steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(index)) {
                moveClip(scroll, by: total / Double(steps))
            }
        }
    }

    /// Moves the clip by `points` (positive towards the top), kept inside the document as a real wheel is. The true
    /// end is the document's height less the clip's, plus the bottom inset (the composer): the clip runs under it.
    private static func moveClip(_ scroll: NSScrollView, by points: Double) {
        let clip = scroll.contentView
        let flipped = scroll.documentView?.isFlipped ?? true
        let insets = scroll.contentInsets
        let step = points * (flipped ? -1 : 1)
        let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height + insets.bottom)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(maxY, max(-insets.top, clip.bounds.minY + step))))
        scroll.reflectScrolledClipView(clip)
    }

    /// The chat's scroll view: the tallest one in the detail column.
    private static func chatScrollView(in window: NSWindow) -> NSScrollView? {
        allViews(in: window.contentView).compactMap { $0 as? NSScrollView }
            .filter { $0.frame.width > 300 && $0.convert($0.bounds, to: nil).minX > window.frame.width * 0.2 }
            .max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    /// Sends the scroll view one synthetic wheel event: a trackpad one (pixels, continuous, with a scroll phase:
    /// began 1, changed 2, ended 4) or a mouse wheel's (lines, not continuous, no phase fields).
    private static func scrollEvent(_ scroll: NSScrollView, window: NSWindow, delta: Double, phase: Int64, line: Bool) {
        let whole = line ? delta.rounded(delta > 0 ? .up : .down) : delta.rounded()
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: line ? .line : .pixel, wheelCount: 1,
                               wheel1: Int32(whole), wheel2: 0, wheel3: 0) else { return }
        if !line {
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(whole))
            cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: whole)
        }
        let center = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
        let screenPoint = window.convertPoint(toScreen: center)
        cg.location = CGPoint(x: screenPoint.x, y: (NSScreen.screens.first?.frame.height ?? 0) - screenPoint.y)
        guard let event = NSEvent(cgEvent: cg) else { return }
        let before = scroll.contentView.bounds.minY
        scroll.scrollWheel(with: event)
        ChatProbe.shared.log("\(line ? "wheel" : "drag") event delta=\(Int(whole)) precise=\(event.hasPreciseScrollingDeltas) ph=\(event.phase.rawValue) mph=\(event.momentumPhase.rawValue) eventMovedClip=\(Int(scroll.contentView.bounds.minY - before))")
    }

    private static func allViews(in view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap { allViews(in: $0) }
    }

    private static var composerProbeMark: (@MainActor (String) -> Void)?

    private static func allComposers(in view: NSView?) -> [PastingTextView] {
        guard let view else { return [] }
        if let textView = view as? PastingTextView { return [textView] }
        return view.subviews.flatMap { allComposers(in: $0) }
    }

    private static func findComposer(in view: NSView?) -> PastingTextView? {
        guard let view else { return nil }
        if let textView = view as? PastingTextView { return textView }
        for sub in view.subviews { if let found = findComposer(in: sub) { return found } }
        return nil
    }

    private struct DropSim: Decodable {
        var kind: String
        var path: String
        var deleteSourceAfter: Bool
        var out: String
    }

    private static func runDropSim(_ sim: DropSim, store: AppStore) {
        func finish(_ result: [String: Any]) {
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: sim.out))
            }
        }
        guard let window = mainWindow, let textView = findComposer(in: window.contentView) else {
            finish(["error": "no composer"])
            return
        }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("\(PinguDefaults.bundleID).dropsim.\(UUID().uuidString)"))
        pasteboard.clearContents()
        let url = URL(fileURLWithPath: sim.path)
        let promiseDelegate = DropSimPromiseDelegate(url: url)
        switch sim.kind {
        case "file":
            // Finder writes the file URL and also the path as a string.
            pasteboard.writeObjects([url as NSURL])
            pasteboard.addTypes([.string], owner: nil)
            pasteboard.setString(sim.path, forType: .string)
        case "text":
            pasteboard.setString(sim.path, forType: .string)
        case "promise":
            let type = UTType(filenameExtension: url.pathExtension)?.identifier ?? UTType.data.identifier
            pasteboard.writeObjects([NSFilePromiseProvider(fileType: type, delegate: promiseDelegate)])
        default:
            finish(["error": "unknown kind \(sim.kind)"])
            return
        }
        let centre = textView.convert(NSPoint(x: textView.bounds.midX, y: textView.bounds.midY), to: nil)
        let info = DropSimInfo(pasteboard: pasteboard, location: centre, window: window)
        var calls: [String: Any] = [:]
        let before = textView.string
        calls["draggingEntered"] = textView.draggingEntered(info).rawValue
        calls["draggingUpdated"] = textView.draggingUpdated(info).rawValue
        calls["prepareForDragOperation"] = textView.prepareForDragOperation(info)
        calls["performDragOperation"] = textView.performDragOperation(info)
        // screencaptureui deletes the thumbnail's temp folder as soon as the drag ends.
        if sim.deleteSourceAfter {
            let folder = url.deletingLastPathComponent()
            try? FileManager.default.removeItem(at: folder.lastPathComponent.hasPrefix("NSIRD_") ? folder : url)
        }
        textView.concludeDragOperation(info)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            MainActor.assumeIsolated {
                withExtendedLifetime(promiseDelegate) {}
                let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.appendingPathComponent("PinguDrops").path))?.count ?? 0
                finish([
                    "kind": sim.kind,
                    "calls": calls,
                    "textBefore": before,
                    "text": textView.string,
                    "registeredDraggedTypes": textView.registeredDraggedTypes.map(\.rawValue),
                    "sourceStillExists": FileManager.default.fileExists(atPath: sim.path),
                    "attachments": store.draftAttachments.mapValues { $0.map { "\($0.name) \($0.size)" } },
                    "dropFolderLeftovers": leftovers,
                ])
                pasteboard.releaseGlobally()
            }
        }
    }

    private static func findButton(in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton { return button }
        for sub in view.subviews { if let found = findButton(in: sub) { return found } }
        return nil
    }

    private static var settingsWindow: NSWindow? {
        NSApp.windows.first { $0.isVisible && ($0.identifier?.rawValue.contains("Settings") ?? false) && $0.contentView != nil }
    }

    private static var menuEvents: [[String: Any]] = []
    /// The steps the `key` hook runs before each press (`menusync mode:`).
    private static var menuSyncSteps: [String] = []
    private static let menuSyncStepNames = ["mainMenuNeedsUpdate", "submenusNeedUpdate", "submenusOpenClose", "windowBecameKey",
                                            "appBecameActive", "updateWindows"]

    /// One way of bringing the menu bar up to date, by name (see `menusync`).
    private static func runMenuSyncStep(_ name: String) {
        let center = NotificationCenter.default
        let submenus = (NSApp.mainMenu?.items ?? []).compactMap(\.submenu)
        switch name {
        case "mainMenuNeedsUpdate":
            if let menu = NSApp.mainMenu { menu.delegate?.menuNeedsUpdate?(menu) }
        case "submenusNeedUpdate":
            for menu in submenus { menu.delegate?.menuNeedsUpdate?(menu) }
        case "submenusOpenClose":
            for menu in submenus {
                menu.delegate?.menuWillOpen?(menu)
                menu.delegate?.menuDidClose?(menu)
            }
        case "windowBecameKey":
            if let window = mainWindow {
                center.post(name: NSWindow.didBecomeKeyNotification, object: window)
                center.post(name: NSWindow.didBecomeMainNotification, object: window)
            }
        case "appBecameActive":
            center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        case "updateWindows":
            NSApp.setWindowsNeedUpdate(true)
            NSApp.updateWindows()
        default: break
        }
    }

    /// Runs the `menusync mode:` steps, then `then` once SwiftUI has had a moment to apply them.
    private static func syncMenuBar(then: @escaping @MainActor () -> Void) {
        guard !menuSyncSteps.isEmpty, !NSApp.isActive else { return then() }
        for step in menuSyncSteps { runMenuSyncStep(step) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { then() } }
    }
    private static var menuLogPath = ""
    private static var pendingMenuPick: String?

    private static func writeMenuLog() {
        if let data = try? JSONSerialization.data(withJSONObject: menuEvents, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: menuLogPath))
        }
    }

    /// The Bot Settings sheet: the visible sheet that isn't a file panel.
    private static var sheetWindow: NSWindow? {
        NSApp.windows.first { $0.isSheet && $0.isVisible && !($0 is NSSavePanel) }
    }

    private static var mainWindow: NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.contentView != nil && $0.frame.width > 500 }
    }

    /// The menu bar panel, once `menubar keep` has opened it.
    private static weak var openedMenuBarPanel: NSWindow?

    /// `main`, `sheet`, `settings` or `panel` (the menu bar panel).
    private static func debugWindow(_ name: String) -> NSWindow? {
        switch name {
        case "sheet": sheetWindow
        case "settings": settingsWindow
        case "panel": openedMenuBarPanel
        default: mainWindow
        }
    }

    /// Captures Pingu's own window. Own windows need no Screen Recording permission.
    /// CGWindowListCreateImage is hidden from the Swift SDK, so it's looked up at runtime;
    /// if that fails, falls back to rendering the view tree (which can't draw glass).
    private static func snapshot(to path: String) {
        guard let window = mainWindow else { return }
        if let image = captureWindow(window) {
            let rep = NSBitmapImageRep(cgImage: image)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
                return
            }
        }
        guard let frameView = window.contentView?.superview else { return }
        let bounds = frameView.bounds
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        frameView.cacheDisplay(in: bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    /// Layer rendering draws the main window's glass sidebar as a white block over its rows. Draws the window, paints
    /// a sidebar-coloured panel over that column, then draws the sidebar's hosting view from its layers on top (Core
    /// Animation layers such as the running dot included). Writes `<path>.txt` with the column's views.
    private static func renderSidebar(_ column: NSView, of window: NSWindow, to path: String, overlays: [(CGImage, CGRect)] = []) {
        guard let frameView = window.contentView?.superview ?? window.contentView, let root = frameView.layer else { return }
        let scale = window.backingScaleFactor
        let width = max(1, Int((frameView.bounds.width * scale).rounded())), height = max(1, Int((frameView.bounds.height * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.scaleBy(x: scale, y: scale)
        root.render(in: context)
        // Window coordinates, which share the bitmap's bottom-left origin.
        let columnFrame = column.convert(column.bounds, to: nil)
        let panel = columnFrame.insetBy(dx: 8, dy: 8)
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            context.saveGState()
            context.setFillColor(NSColor.controlBackgroundColor.blended(withFraction: 0.5, of: .windowBackgroundColor)?.cgColor ?? NSColor.controlBackgroundColor.cgColor)
            context.addPath(CGPath(roundedRect: panel, cornerWidth: 18, cornerHeight: 18, transform: nil))
            context.fillPath()
            context.restoreGState()
        }
        let views = allViews(in: column)
        // The sidebar's NSHostingView; the _NSCoreHostingView beside it is the glass, which draws as the white block.
        let hosts = views.filter { String(describing: type(of: $0)).hasPrefix("NSHostingView") }
        var lines = views.map {
            "\(type(of: $0)) \(NSStringFromRect($0.convert($0.bounds, to: nil))) hidden=\($0.isHidden) layer=\($0.layer.map { String(describing: type(of: $0)) } ?? "-")"
        }
        for host in hosts where !hosts.contains(where: { $0 !== host && host.isDescendant(of: $0) }) {
            guard let layer = host.layer else { continue }
            let frame = host.convert(host.bounds, to: nil)
            lines.append("render \(type(of: host)) \(NSStringFromRect(frame))")
            context.saveGState()
            // A flipped view's layer draws top-down; the bitmap's origin is at the bottom.
            if host.isFlipped {
                context.translateBy(x: frame.minX, y: frame.maxY)
                context.scaleBy(x: 1, y: -1)
            } else {
                context.translateBy(x: frame.minX, y: frame.minY)
            }
            layer.render(in: context)
            context.restoreGState()
        }
        for (picture, frame) in overlays { context.draw(picture, in: frame) }
        try? lines.joined(separator: "\n").write(toFile: path + ".txt", atomically: true, encoding: .utf8)
        guard let image = context.makeImage() else { return }
        // Also `<path minus .png>-sidebar.png`: the sidebar and a strip of the column beside it.
        let crop = CGRect(x: 0, y: 0, width: min(CGFloat(width), (columnFrame.maxX + 60) * scale), height: CGFloat(height))
        for (file, picture) in [(path, image), (path.replacingOccurrences(of: ".png", with: "-sidebar.png"), image.cropping(to: crop))] {
            guard let picture, let png = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]) else { continue }
            try? png.write(to: URL(fileURLWithPath: file))
        }
    }

    private static func writeAccessibilityTexts(of window: NSWindow, to file: String) {
        var lines: [String] = []
        var visited = 0
        let roles: Set<String> = ["AXStaticText", "AXButton", "AXTextArea", "AXTextField"]
        func walk(_ element: Any, _ depth: Int) {
            guard depth < 40, visited < 8000, lines.count < 600, let object = element as? NSAccessibilityProtocol else { return }
            visited += 1
            let role = object.accessibilityRole()?.rawValue ?? "-"
            if roles.contains(role) {
                let label = object.accessibilityLabel() ?? ""
                let value = (object.accessibilityValue() as? String) ?? ""
                if !label.isEmpty || !value.isEmpty {
                    let frame = object.accessibilityFrame()
                    lines.append("\(role) label=\"\(label)\" value=\"\(value.prefix(80))\" frame=\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height))")
                }
            }
            for child in object.accessibilityChildren() ?? [] { walk(child, depth + 1) }
        }
        walk(window, 0)
        lines.append("visited=\(visited)")
        try? lines.joined(separator: "\n").write(toFile: file, atomically: true, encoding: .utf8)
    }

    /// Draws a window from its layer tree, which works with the screen locked (glass and some effects are missing).
    private static func renderLayers(of window: NSWindow, to path: String, settings: Bool = false) {
        guard let view = window.contentView?.superview ?? window.contentView, let root = view.layer else { return }
        let scale = window.backingScaleFactor
        let width = max(1, Int((view.bounds.width * scale).rounded())), height = max(1, Int((view.bounds.height * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.scaleBy(x: scale, y: scale)
        root.render(in: context)
        if settings { compositeSidebar(of: window, frameView: view, into: context, scale: scale) }
        guard let image = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }

    /// Layer rendering leaves the Settings sidebar's glass blank white and its rows out. Paints a sidebar-coloured
    /// column and draws the list and search field over it from their views (an approximation of the material).
    private static func compositeSidebar(of window: NSWindow, frameView: NSView, into context: CGContext, scale: CGFloat) {
        let views = allViews(in: frameView)
        guard let list = views.first(where: { String(describing: type(of: $0)).contains("OutlineListView") }),
              let scroll = list.enclosingScrollView else { return }
        let column = scroll.convert(scroll.bounds, to: frameView)
        let dark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let panel = CGRect(x: column.minX, y: 8, width: column.width, height: frameView.bounds.height - 16)
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            context.saveGState()
            context.setFillColor(NSColor.controlBackgroundColor.blended(withFraction: 0.5, of: .windowBackgroundColor)?.cgColor ?? NSColor.controlBackgroundColor.cgColor)
            context.addPath(CGPath(roundedRect: panel, cornerWidth: 26, cornerHeight: 26, transform: nil))
            context.fillPath()
            context.restoreGState()
        }
        func draw(_ target: NSView, isField: Bool = false) {
            guard target.bounds.width > 0, target.bounds.height > 0,
                  let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { return }
            window.effectiveAppearance.performAsCurrentDrawingAppearance { target.cacheDisplay(in: target.bounds, to: rep) }
            // Offscreen drawing has no window material to take its colours from, so a few things come out
            // in light-mode colours: on dark, labels are black and the search pill is light; on light, the
            // icons are white. Recolour just those (an approximation for screenshots only).
            if rep.bitsPerPixel == 32, rep.samplesPerPixel == 4, let data = rep.bitmapData {
                for pixel in 0..<(rep.pixelsWide * rep.pixelsHigh) {
                    let p = data + pixel * 4
                    let alpha = Int(p[3])
                    guard alpha > 128 else { continue }
                    let average = (Int(p[0]) + Int(p[1]) + Int(p[2])) / 3 * 255
                    var level: Int?
                    if dark && isField { level = average > 128 * alpha ? 28 : 60 }
                    else if dark && average < 40 * alpha { level = 90 }
                    else if !dark && !isField && average > 240 * alpha { level = 38 }
                    if let level { let v = UInt8(alpha * level / 100); p[0] = v; p[1] = v; p[2] = v }
                }
            }
            guard let image = rep.cgImage else { return }
            context.draw(image, in: target.convert(target.bounds, to: frameView))
        }
        draw(list)
        for field in views where field is NSSearchField { draw(field, isField: true) }
    }

    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    private static func captureWindow(_ window: NSWindow, retina: Bool = true) -> CGImage? {
        guard window.windowNumber > 0, window.windowNumber < Int(UInt32.max), let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        // kCGWindowListOptionIncludingWindow = 1 << 3; boundsIgnoreFraming | bestResolution = 1 | 8
        // The second flag is bestResolution (8) or, for recordings, nominalResolution (16): one pixel per point keeps frames small.
        return create(.null, 1 << 3, UInt32(window.windowNumber), 1 | (retina ? 8 : 16))?.takeRetainedValue()
    }
}

/// A stand-in for the system's drag, carrying just a pasteboard, for the `dropsim` hook.
private final class DropSimInfo: NSObject, NSDraggingInfo {
    let pasteboard: NSPasteboard
    let location: NSPoint
    let window: NSWindow
    init(pasteboard: NSPasteboard, location: NSPoint, window: NSWindow) {
        self.pasteboard = pasteboard
        self.location = location
        self.window = window
    }
    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .generic] }
    var draggingLocation: NSPoint { location }
    var draggedImageLocation: NSPoint { location }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pasteboard }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:], using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

/// Writes the promised file by copying the original, for the `dropsim` hook's "promise" kind.
private final class DropSimPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    let url: URL
    init(url: URL) { self.url = url }
    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { url.lastPathComponent }
    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo destination: URL, completionHandler: @escaping (Error?) -> Void) {
        do { try FileManager.default.copyItem(at: url, to: destination); completionHandler(nil) } catch { completionHandler(error) }
    }
}

/// The window's labelled buttons from the accessibility tree, each as "label @ x,y" with its centre from the window's
/// top-left, for `mouse click:x,y`.
@MainActor private func debugButtons(in window: NSWindow) -> [String] {
    var rows: [String] = []
    var visited = 0
    func walk(_ element: Any, _ depth: Int) {
        guard depth < 40, visited < 8000, rows.count < 40, let object = element as? NSAccessibilityProtocol else { return }
        visited += 1
        if object.accessibilityRole() == .button, let label = object.accessibilityLabel(), !label.isEmpty {
            let frame = object.accessibilityFrame()
            let x = frame.midX - window.frame.minX, y = window.frame.maxY - frame.midY
            if x > 0, y > 0 { rows.append("\(label) @ \(Int(x)),\(Int(y))") }
        }
        for child in object.accessibilityChildren() ?? [] { walk(child, depth + 1) }
    }
    walk(window, 0)
    return rows
}

/// One key press for the `key` hook: modifiers as symbols or words (`⌥⌘down`, `cmd+opt+down`, `shift-cmd-u`), then a key name
/// (`up`, `down`, `left`, `right`, `return`, `esc`, `tab`, `space`, `delete`, `home`, `end`, `pageup`, `pagedown`) or one character.
private struct DebugKeyPress {
    var flags: NSEvent.ModifierFlags = []
    var characters = ""
    var charactersIgnoringModifiers = ""
    var keyCode: UInt16 = 0

    private static let named: [String: (code: UInt16, scalar: Int)] = [
        "up": (126, NSUpArrowFunctionKey), "down": (125, NSDownArrowFunctionKey), "left": (123, NSLeftArrowFunctionKey),
        "right": (124, NSRightArrowFunctionKey), "home": (115, NSHomeFunctionKey), "end": (119, NSEndFunctionKey),
        "pageup": (116, NSPageUpFunctionKey), "pagedown": (121, NSPageDownFunctionKey), "return": (36, 13), "enter": (76, 3),
        "esc": (53, 27), "tab": (48, 9), "backtab": (48, 0x19), "space": (49, 32), "delete": (51, 127),
    ]
    /// ANSI key codes, so an app that reads `keyCode` sees the key it expects.
    private static let codes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
        "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]

    init?(_ spec: String) {
        var rest = Substring(spec)
        let words: [String: NSEvent.ModifierFlags] = ["cmd": .command, "opt": .option, "alt": .option, "ctrl": .control, "shift": .shift]
        let symbols: [Character: NSEvent.ModifierFlags] = ["⌘": .command, "⌥": .option, "⌃": .control, "⇧": .shift]
        while true {
            if let first = rest.first, let flag = symbols[first] { flags.insert(flag); rest = rest.dropFirst(); continue }
            if let word = words.keys.first(where: { rest.lowercased().hasPrefix($0 + "+") || rest.lowercased().hasPrefix($0 + "-") }) {
                flags.insert(words[word]!)
                rest = rest.dropFirst(word.count + 1)
                continue
            }
            break
        }
        let key = String(rest)
        if let named = Self.named[key.lowercased()] {
            keyCode = named.code
            characters = String(UnicodeScalar(UInt32(named.scalar))!)
            charactersIgnoringModifiers = characters
            if named.scalar >= 0xF700 { flags.insert(.function) }
            if (123...126).contains(named.code) { flags.insert(.numericPad) }
        } else if key.count == 1, let char = key.lowercased().first {
            keyCode = Self.codes[char] ?? 0
            // A shifted letter types the capital but keeps the plain letter ignoring modifiers: that is the form the menu
            // bar matches against ⇧⌘U. With both capitals no item matches. A synthetic ⇧⌘X still hits a plain ⌘X item
            // first if the menu bar has one, so shifted shortcuts that share a letter with a ⌘ one can't be tested here.
            charactersIgnoringModifiers = key.lowercased()
            characters = flags.contains(.shift) ? key.uppercased() : key.lowercased()
            // Control turns a letter into its control character, as the keyboard does.
            if flags.contains(.control), let ascii = char.asciiValue, char.isLetter { characters = String(UnicodeScalar(ascii - 96)) }
        } else {
            return nil
        }
    }

    /// A menu item's key equivalent as a readable name (`down`, `return`, `u`).
    static func name(of keyEquivalent: String) -> String {
        guard let scalar = keyEquivalent.unicodeScalars.first else { return "" }
        return named.first { $0.value.scalar == Int(scalar.value) }?.key ?? keyEquivalent
    }
}
#endif
