import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Multi-line composer: Return sends, Shift-Return (or Option-Return) adds a line,
/// pasting images or files turns them into attachments.
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var focusToken: Int
    var maxHeight: CGFloat = 240
    var onSubmit: () -> Void
    var onPasteAttachments: (AttachmentBatch) -> Void
    /// ⇧Tab: hands the keyboard back to the thread list. Returns false to leave ⇧Tab to the text view.
    var onBacktab: () -> Bool = { false }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// Arrows, Page Up and Down, Home, End, Return and Enter.
    private static let movementKeyCodes: Set<UInt16> = [123, 124, 125, 126, 116, 121, 115, 119, 36, 76]

    /// Whether the last press was a key that moves through the list (a movement key, or ⌃⌘A moving on from an
    /// archived thread) rather than a click or another key, and the window it went to. A thread opens a moment
    /// after the press that opened it, once SwiftUI has caught up, so `NSApp.currentEvent` is no longer that press.
    private static var lastPressMovedInList = false
    private static var lastPressWindowNumber = 0
    private static let pressMonitor: Any? = NSEvent.addLocalMonitorForEvents(
        matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
    ) { event in
        var moves = false
        if event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad])
            let archive = event.charactersIgnoringModifiers?.lowercased() == "a" && modifiers == [.command, .control]
            moves = movementKeyCodes.contains(event.keyCode) || archive
        }
        let window = event.windowNumber
        MainActor.assumeIsolated {
            lastPressMovedInList = moves
            lastPressWindowNumber = window
            pressMovedSidebar = false
        }
        return event
    }

    /// Whether the thread opening now was opened from the keyboard while the keyboard is in the thread list or the
    /// search field: ↑/↓, ⌥⌘↓ and friends, Return on a search, or ⌃⌘A moving on to the next thread. Its composer
    /// then leaves the keyboard where it is, so the next press carries on through the list. A click on a row, ⌘L,
    /// ⌘N and Return in the list still put the keyboard in the composer.
    static var openedFromListKeyboard: Bool {
        guard lastPressMovedInList, let window = NSApp.window(withWindowNumber: lastPressWindowNumber) else { return false }
        let responder = window.firstResponder
        return pressMovedSidebar || responder is NSTableView || (responder as? NSTextView)?.isFieldEditor == true
    }

    /// Set by the Mac sidebar when ↑/↓ moves it on, and cleared by the next press, so a bot's New Thread composer
    /// opened by that press leaves the keyboard in the sidebar.
    static var pressMovedSidebar = false

    /// Starts watching presses (at launch), so the first thread opened from the keyboard knows how it was opened.
    static func watchPresses() { _ = pressMonitor }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = PastingTextView(usingTextLayoutManager: false)
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: ChatMetrics.bodySize)
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.textContainerInset = NSSize(width: 0, height: 3)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.string = text
        context.coordinator.lastSynced = text
        textView.onPasteAttachments = { [weak coordinator = context.coordinator] attachments in
            coordinator?.parent.onPasteAttachments(attachments)
        }
        textView.postsFrameChangedNotifications = true

        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        // recalculateHeight turns the vertical scroller on once the text outgrows maxHeight.
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView

        context.coordinator.textView = textView
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.frameChanged(_:)),
            name: NSView.frameDidChangeNotification,
            object: textView
        )
        DispatchQueue.main.async { context.coordinator.recalculateHeight() }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        context.coordinator.sync(text, into: textView)
        if context.coordinator.lastFocusToken != focusToken {
            // A new composer takes the keyboard, unless its thread was opened from the keyboard in the list.
            let isNew = context.coordinator.lastFocusToken == .min
            context.coordinator.lastFocusToken = focusToken
            if !(isNew && Self.openedFromListKeyboard) {
                DispatchQueue.main.async {
                    textView.window?.makeFirstResponder(textView)
                }
            }
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        weak var textView: PastingTextView?
        var lastFocusToken = Int.min
        /// Set while measuring, so the frame changes it causes (the scroller coming or going) don't re-enter.
        private var recalculating = false

        init(_ parent: ComposerTextView) {
            self.parent = parent
        }

        /// Set while an outside edit is applied, so the text view's change callback doesn't write the
        /// text back to the binding it just came from.
        private var applyingOutsideText = false
        /// True once the user has typed, or text has come in from outside. Until then the first text to
        /// arrive is the saved draft being loaded, which Undo must not be able to remove.
        private var touched = false

        var lastSynced = ""

        func textDidChange(_ notification: Notification) {
            guard let textView, !applyingOutsideText else { return }
            touched = true
            // external: AppKit can commit a pending autocorrection or inline prediction after Return or a click on
            // Send has already cleared the binding. Writing the view's text back would undo the clear; the queued
            // updateNSView applies it once the input system's callback has returned.
            guard ComposerTextSync.viewEditMayWrite(binding: parent.text, lastSynced: lastSynced) else { return }
            lastSynced = textView.string
            parent.text = textView.string
            recalculateHeight()
        }

        #if DEBUG
        var debugSyncs = 0
        #endif

        func sync(_ newText: String, into textView: NSTextView) {
            #if DEBUG
            debugSyncs += 1
            #endif
            switch ComposerTextSync.decide(binding: newText, lastSynced: lastSynced, shown: textView.string, hasMarkedText: textView.hasMarkedText()) {
            case .leave: break
            case .apply: applyOutsideText(newText, to: textView)
            case .discardMarkedTextAndApply: applyOutsideText(newText, to: textView, discardingMarkedText: true)
            }
            if textView.string == newText { lastSynced = newText }
        }

        /// Puts text that changed outside the view (a capture's note, a cleared draft) into the text
        /// view by replacing only the part that differs, as an ordinary undoable edit. Replacing the whole
        /// string would throw the cursor to the end and leave Undo pointing at the wrong text. The selection
        /// stays on the same characters: it shifts by the edit when it's after it, and lands at the end
        /// of the new text when it was inside the replaced part (or the cursor sat where text was added).
        func applyOutsideText(_ newText: String, to textView: NSTextView, discardingMarkedText: Bool = false) {
            applyingOutsideText = true
            defer { applyingOutsideText = false }
            if discardingMarkedText || newText.isEmpty {
                // external: the input method keeps its own state (an inline prediction, a composition, a spelling
                // correction bubble) and draws it over the text; it must be told the text it was working on is gone.
                NSSpellChecker.shared.dismissCorrectionIndicator(for: textView)
                textView.inputContext?.discardMarkedText()
                textView.unmarkText()
            }
            defer { Self.redisplay(textView, emptied: newText.isEmpty) }
            if !touched && textView.string.isEmpty {
                // Loading the saved draft into a fresh composer: not an edit, so nothing to undo.
                touched = true
                textView.string = newText
                textView.setSelectedRange(NSRange(location: (newText as NSString).length, length: 0))
                recalculateHeight()
                return
            }
            touched = true
            let edit = Self.minimalEdit(from: textView.string, to: newText)
            let selection = textView.selectedRange()
            let oldEnd = NSMaxRange(edit.range)
            let newEnd = edit.range.location + (edit.replacement as NSString).length
            func mapped(_ position: Int) -> Int {
                if position >= oldEnd { return position + newEnd - oldEnd }
                if position <= edit.range.location { return position }
                return newEnd
            }
            let start = mapped(selection.location)
            let end = mapped(NSMaxRange(selection))
            // A programmatic edit, kept apart from the typing around it so Undo reverts it on its own.
            textView.breakUndoCoalescing()
            if textView.shouldChangeText(in: edit.range, replacementString: edit.replacement) {
                var attributes: [NSAttributedString.Key: Any] = [:]
                if let font = textView.font { attributes[.font] = font }
                if let color = textView.textColor { attributes[.foregroundColor] = color }
                textView.textStorage?.replaceCharacters(in: edit.range, with: NSAttributedString(string: edit.replacement, attributes: attributes))
                textView.didChangeText()
            }
            textView.breakUndoCoalescing()
            if textView.string != newText { textView.string = newText }
            let length = (textView.string as NSString).length
            let clampedStart = min(start, length)
            textView.setSelectedRange(NSRange(location: clampedStart, length: min(end, length) - clampedStart))
            recalculateHeight()
        }

        static func redisplay(_ textView: NSTextView, emptied: Bool) {
            if let clip = textView.enclosingScrollView?.contentView {
                if emptied && clip.bounds.origin != .zero {
                    clip.scroll(to: .zero)
                    textView.enclosingScrollView?.reflectScrolledClipView(clip)
                }
                clip.needsDisplay = true
            }
            textView.needsDisplay = true
        }

        /// The smallest single replacement that turns `old` into `new`: the text between their common
        /// prefix and common suffix (in UTF-16 units), widened so neither end cuts through a composed
        /// character sequence (a surrogate pair, an accent, an emoji with modifiers) in either string.
        static func minimalEdit(from old: String, to new: String) -> (range: NSRange, replacement: String) {
            let a = old as NSString, b = new as NSString
            func isBoundary(_ s: NSString, _ i: Int) -> Bool {
                i <= 0 || i >= s.length || s.rangeOfComposedCharacterSequence(at: i).location == i
            }
            let limit = min(a.length, b.length)
            var prefix = 0
            while prefix < limit, a.character(at: prefix) == b.character(at: prefix) { prefix += 1 }
            while prefix > 0, !(isBoundary(a, prefix) && isBoundary(b, prefix)) { prefix -= 1 }
            var suffix = 0
            while suffix < limit - prefix, a.character(at: a.length - 1 - suffix) == b.character(at: b.length - 1 - suffix) { suffix += 1 }
            while suffix > 0, !(isBoundary(a, a.length - suffix) && isBoundary(b, b.length - suffix)) { suffix -= 1 }
            return (
                NSRange(location: prefix, length: a.length - prefix - suffix),
                b.substring(with: NSRange(location: prefix, length: b.length - prefix - suffix))
            )
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let flags = NSApp.currentEvent?.modifierFlags ?? []
                if flags.contains(.shift) || flags.contains(.option) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                } else {
                    parent.onSubmit()
                }
                return true
            }
            if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                return parent.onBacktab()
            }
            return false
        }

        @objc func frameChanged(_ notification: Notification) {
            recalculateHeight()
        }

        /// Sizes the composer to its text and shows the scroller only once the text is taller than
        /// `maxHeight`. A legacy scroller (AppleShowScrollBars=Always) narrows the text, which can add a
        /// line; if AppKit hid and showed it on its own, text on a wrap boundary flipped between two
        /// layouts every frame. Deciding at the current width is stable: showing it never removes lines,
        /// hiding it never adds them.
        func recalculateHeight() {
            guard !recalculating, let textView, let scrollView = textView.enclosingScrollView else { return }
            recalculating = true
            defer { recalculating = false }
            var used = usedHeight(textView)
            let needsScroller = used.rounded(.up) > parent.maxHeight
            if scrollView.hasVerticalScroller != needsScroller {
                scrollView.hasVerticalScroller = needsScroller
                scrollView.tile()
                used = usedHeight(textView)
            }
            let font = textView.font ?? .systemFont(ofSize: ChatMetrics.bodySize)
            let oneLine = (textView.layoutManager?.defaultLineHeight(for: font) ?? 0) + textView.textContainerInset.height * 2
            let newHeight = min(max(used, oneLine), parent.maxHeight).rounded(.up)
            if abs(newHeight - parent.height) > 0.5 {
                let binding = parent.$height
                DispatchQueue.main.async { binding.wrappedValue = newHeight }
            }
        }

        private func usedHeight(_ textView: NSTextView) -> CGFloat {
            guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return 0 }
            layoutManager.ensureLayout(for: container)
            return layoutManager.usedRect(for: container).height + textView.textContainerInset.height * 2
        }
    }
}

final class PastingTextView: NSTextView {
    var onPasteAttachments: ((AttachmentBatch) -> Void)?

    private var lastMarkedLength = 0

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        if hasMarkedText() { lastMarkedLength = markedRange().length }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let committedLength = max(markedRange().length, lastMarkedLength)
        lastMarkedLength = 0
        super.insertText(string, replacementRange: replacementRange)
        // external: with an inline prediction showing, the text input system takes Return before keyDown, unmarks
        // the grey prediction, commits it through insertText and drops the key, so Return would never send. With a
        // keyboard layout only a prediction marks a whole word; press-and-hold marks the one letter it replaces, and
        // an input method's composition (Vietnamese, Japanese) still takes Return.
        guard committedLength > 1, let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.function, .numericPad, .capsLock]).isEmpty,
              let inserted = (string as? String) ?? (string as? NSAttributedString)?.string,
              inserted != "\n", inserted != "\r", !hasMarkedText(),
              inputContext?.selectedKeyboardInputSource?.contains(".keylayout.") == true else { return }
        doCommand(by: #selector(NSResponder.insertNewline(_:)))
    }

    /// True from the time a drag carrying files or an image enters until it ends, so the text
    /// drag machinery (drop caret, insertion) only sees drags that really are text.
    private var attachmentDrag = false

    override func paste(_ sender: Any?) {
        if let source = PasteboardAttachments.read(.general) {
            let handler = onPasteAttachments
            Task {
                let batch = await PasteboardAttachments.load(source)
                if batch.isEmpty {
                    // Nothing could be attached (an unreadable file, a folder, an image that
                    // wouldn't convert), so paste whatever text is there instead.
                    pasteAsPlainText(nil)
                } else {
                    handler?(batch)
                }
            }
            return
        }
        pasteAsPlainText(sender)
    }

    // MARK: Drops

    // AppKit hands a drag to the deepest view registered for its types and never passes it up, so the
    // text view has to take file and image drops itself; a SwiftUI drop handler around it never sees them.
    // The text view also re-registers its own types whenever it changes state, so registering once isn't enough.

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        var types = super.acceptableDragTypes
        let extra: [NSPasteboard.PasteboardType] = [.fileURL]
            + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
            + [.png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier)]
        for type in extra where !types.contains(type) { types.append(type) }
        return types
    }

    override func updateDragTypeRegistration() {
        super.updateDragTypeRegistration()
        if isEditable { registerForDraggedTypes(acceptableDragTypes) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        attachmentDrag = PasteboardAttachments.readDrop(sender.draggingPasteboard) != nil
        return attachmentDrag ? Self.attachOperation(sender) : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        attachmentDrag ? Self.attachOperation(sender) : super.draggingUpdated(sender)
    }

    /// Copy when the source allows it, else whatever it does allow: an answer outside the source's
    /// mask counts as no drop.
    private static func attachOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        let mask = sender.draggingSourceOperationMask
        for operation in [NSDragOperation.copy, .generic, .move] where mask.contains(operation) { return operation }
        return []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if !attachmentDrag { super.draggingExited(sender) }
        attachmentDrag = false
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        attachmentDrag ? true : super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard attachmentDrag else { return super.performDragOperation(sender) }
        // Never hand an attachment drag to the text machinery: it would type the path.
        guard let drop = PasteboardAttachments.readDrop(sender.draggingPasteboard) else {
            attachmentDrag = false
            return false
        }
        attach(drop)
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if !attachmentDrag { super.concludeDragOperation(sender) }
        attachmentDrag = false
    }

    /// Turns a drop into attachments. Files in a temporary location are copied here, before
    /// `performDragOperation` returns: the screenshot thumbnail's file lives in a folder that
    /// screencaptureui deletes as soon as the drag ends. An empty result (an unreadable file,
    /// a folder) attaches nothing and never falls back to typing the path.
    private func attach(_ drop: PasteboardAttachments.Drop) {
        let handler = onPasteAttachments
        switch drop {
        case .files(let urls):
            let secured = PasteboardAttachments.secureDroppedFiles(urls)
            Task {
                let batch = await AttachmentLoader.files(urls: secured.urls)
                if let folder = secured.folder { try? FileManager.default.removeItem(at: folder) }
                Self.deliver(batch, to: handler)
            }
        case .promises(let receivers):
            // Asked for now, while the drag is still going: a source may drop its promise once it ends.
            let folder = PasteboardAttachments.newDropFolder()
            let promised = PasteboardAttachments.receive(receivers, into: folder)
            Task {
                let urls = await promised.files(timeout: 30)
                let batch = await AttachmentLoader.files(urls: urls)
                try? FileManager.default.removeItem(at: folder)
                Self.deliver(batch, to: handler)
            }
        case .image(let data, let type):
            Task {
                guard let attachment = await AttachmentLoader.loadImage(data: data, name: "Dropped image", type: type) else { return }
                Self.deliver(AttachmentBatch(attachments: [attachment]), to: handler)
            }
        }
    }

    private static func deliver(_ batch: AttachmentBatch, to handler: ((AttachmentBatch) -> Void)?) {
        guard !batch.isEmpty else { return }
        handler?(batch)
    }
}

enum PasteboardAttachments {
    /// What's on the pasteboard that should become attachments. Reading it is quick; the
    /// slow work (file reads, conversion) happens in `load`, off the main actor.
    enum Source: Sendable {
        case files([URL])
        case image(Data, UTType?)
    }

    /// Files copied in Finder, or image data (screenshots) when there's no text to paste.
    static func read(_ pasteboard: NSPasteboard) -> Source? {
        if let urls = fileURLs(pasteboard) { return .files(urls) }
        return imageSource(pasteboard)
    }

    private static func fileURLs(_ pasteboard: NSPasteboard) -> [URL]? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls?.isEmpty == false ? urls : nil
    }

    private static func imageSource(_ pasteboard: NSPasteboard) -> Source? {
        if let string = pasteboard.string(forType: .string), !string.isEmpty { return nil }
        let candidates: [NSPasteboard.PasteboardType] = [.png, NSPasteboard.PasteboardType(UTType.jpeg.identifier), .tiff]
        for type in candidates {
            if let data = pasteboard.data(forType: type) { return .image(data, UTType(type.rawValue)) }
        }
        return nil
    }

    /// What a drop carries that should become attachments. Files come first and win even when a string
    /// is there too (Finder adds the path as one), then file promises (apps that write the file only
    /// when asked), then image data when there's no text. Nil means a plain-text drop.
    enum Drop {
        case files([URL])
        case promises([NSFilePromiseReceiver])
        case image(Data, UTType?)
    }

    static func readDrop(_ pasteboard: NSPasteboard) -> Drop? {
        if let urls = fileURLs(pasteboard) { return .files(urls) }
        // A browser link drag can carry a promise of a .webloc next to the URL text; that should stay text.
        // Promised images and PDFs (a browser image drag) attach even then.
        if let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
           !receivers.isEmpty {
            let hasText = pasteboard.string(forType: .string)?.isEmpty == false
            let attachable = receivers.allSatisfy { receiver in
                !receiver.fileTypes.isEmpty && receiver.fileTypes.allSatisfy { UTType($0).map { $0.conforms(to: .image) || $0.conforms(to: .pdf) } ?? false }
            }
            if !hasText || attachable { return .promises(receivers) }
        }
        if case .image(let data, let type)? = imageSource(pasteboard) { return .image(data, type) }
        return nil
    }

    /// A fresh folder for files that are copied or received for a drop. The caller deletes it after loading.
    static func newDropFolder() -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PinguDrops", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Dropped files in a temporary location (a screenshot thumbnail's NSIRD_ folder) are copied into a
    /// folder of ours now, because their owner deletes them the moment the drag ends. The copy is an
    /// APFS clone, so it's instant. Other files are read where they are.
    static func secureDroppedFiles(_ urls: [URL]) -> (urls: [URL], folder: URL?) {
        var folder: URL?
        let secured = urls.enumerated().map { index, url -> URL in
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix("/private/var/folders/") || path.hasPrefix("/var/folders/") || path.contains("/NSIRD_") else { return url }
            let root = folder ?? newDropFolder()
            folder = root
            // A folder per file, so two dropped files with the same name can't collide.
            let directory = root.appendingPathComponent(String(index), isDirectory: true)
            let copy = directory.appendingPathComponent(url.lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: copy)
                return copy
            } catch {
                return url
            }
        }
        return (secured, folder)
    }

    /// Asks every promise to write its files into `folder` at once. Each receiver reports once per file
    /// it stands for; `files(timeout:)` waits for them all, or gives up with what has arrived.
    static func receive(_ receivers: [NSFilePromiseReceiver], into folder: URL) -> PromisedFiles {
        let promised = PromisedFiles()
        let queue = OperationQueue()
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { url, error in
                promised.add(error == nil ? url : nil)
            }
        }
        // A receiver's file names are only known once receiving has started.
        promised.expect(receivers.reduce(0) { $0 + max(1, $1.fileNames.count) })
        return promised
    }

    /// Collects the files promises write, from any thread.
    final class PromisedFiles: @unchecked Sendable {
        private let lock = NSLock()
        private var expected: Int?
        private var reported = 0
        private var urls: [URL] = []
        private var waiter: CheckedContinuation<[URL], Never>?

        func expect(_ count: Int) {
            lock.lock()
            expected = count
            finishIfDone()
        }

        func add(_ url: URL?) {
            lock.lock()
            reported += 1
            if let url { urls.append(url) }
            finishIfDone()
        }

        func files(timeout seconds: Double) async -> [URL] {
            await withCheckedContinuation { continuation in
                lock.lock()
                waiter = continuation
                finishIfDone()
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
                    lock.lock()
                    finish()
                }
            }
        }

        /// Call with the lock held; unlocks it.
        private func finishIfDone() {
            if let expected, reported >= expected { finish() } else { lock.unlock() }
        }

        /// Call with the lock held; unlocks it, then hands what has arrived to the waiter, once.
        private func finish() {
            let waiter = self.waiter, urls = self.urls
            self.waiter = nil
            lock.unlock()
            waiter?.resume(returning: urls)
        }
    }

    static func load(_ source: Source) async -> AttachmentBatch {
        switch source {
        case .files(let urls):
            return await AttachmentLoader.files(urls: urls)
        case .image(let data, let type):
            guard let attachment = await AttachmentLoader.loadImage(data: data, name: "Pasted image", type: type) else { return AttachmentBatch() }
            return AttachmentBatch(attachments: [attachment])
        }
    }
}
