import SwiftUI
#if os(macOS)
import AppKit
import os

struct EmojiPaletteAnchor: NSViewRepresentable {
    let messageID: String
    let open: Bool
    /// `AppStore.reactionPickerPress`: the palette opens only for a press this anchor saw, never because a new anchor
    /// (the button moving into a reaction bar) starts out open.
    let press: Int
    let picked: (String) -> Void
    let closed: () -> Void

    func makeNSView(context: Context) -> EmojiAnchorView {
        let view = EmojiAnchorView(frame: .zero)
        view.press = press
        return view
    }

    func updateNSView(_ view: EmojiAnchorView, context: Context) {
        view.messageID = messageID
        view.picked = picked
        view.closed = closed
        view.wantsOpen = open
        if open, press != view.press {
            view.press = press
            // Not while SwiftUI is updating: taking first responder makes the old one resign.
            DispatchQueue.main.async { if view.wantsOpen { EmojiCatcherView.open(at: view) } }
        } else if open {
            // The button was rebuilt mid-session: the catcher moves into this anchor and takes the keyboard back.
            DispatchQueue.main.async { if view.wantsOpen { EmojiCatcherView.adopt(at: view) } }
        } else if EmojiCatcherView.isOpen(at: view) {
            EmojiCatcherView.end(.silently, "store closed")
        }
    }
}

/// Behind each add-reaction button: a plain view, so a long chat's rows stay cheap. The catcher moves in when pressed.
final class EmojiAnchorView: NSView {
    var messageID: String?
    var picked: ((String) -> Void)?
    var closed: (() -> Void)?
    var press = 0
    var wantsOpen = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class EmojiCatcherView: NSTextView, NSTextViewDelegate {
    /// The one catcher, made on the first press and placed in whichever anchor was pressed.
    private static var shared: EmojiCatcherView?
    /// Inside keyDown: text that arrives now was typed, not picked in the palette.
    private var typing = false
    /// How the text being changed arrived, for the log.
    private var path = "other"

    /// The open palette, if any: the message a pick goes to (whichever button is showing it), and what had the keyboard
    /// before (usually the composer), which gets it back when the palette is done.
    private final class Session {
        let messageID: String
        let picked: (String) -> Void
        let closed: () -> Void
        weak var previous: NSResponder?
        weak var catcher: EmojiCatcherView?
        /// The window it opened in: a rebuilt button for the same message in another window doesn't adopt the catcher.
        weak var window: NSWindow?
        /// The field editor's selection when `previous` is a text field: giving a field the keyboard back selects all
        /// its text, so a typed letter would replace the whole draft.
        var selection: [NSValue]?
        /// Actions in the main menu: while the palette is open they go to `previous`, not to the catcher's own text
        /// view methods (Select All, Paste).
        let menuActions: Set<Selector>
        var clicks: Any?
        var resign: NSObjectProtocol?

        init(messageID: String, picked: @escaping (String) -> Void, closed: @escaping () -> Void, previous: NSResponder?,
             catcher: EmojiCatcherView) {
            self.messageID = messageID
            self.picked = picked
            self.closed = closed
            self.previous = previous
            self.catcher = catcher
            var actions = Set<Selector>()
            func collect(_ menu: NSMenu?) {
                for item in menu?.items ?? [] {
                    if let action = item.action { actions.insert(action) }
                    collect(item.submenu)
                }
            }
            collect(NSApp.mainMenu)
            menuActions = actions
        }
    }
    private static var session: Session?
    private static let log = Logger(subsystem: PinguDefaults.bundleID, category: "emoji")
    #if DEBUG
    static weak var active: EmojiCatcherView?
    static var events: [String] = []
    #endif

    var isOpen: Bool { Self.session.map { $0.catcher === self } ?? false }
    static func isOpen(at anchor: NSView) -> Bool {
        guard let session else { return false }
        // Rebuilt and not yet adopted: any anchor for the message counts, so the store closing still ends the session.
        if session.catcher == nil { return session.messageID == (anchor as? EmojiAnchorView)?.messageID }
        return shared.map { $0.isOpen && $0.superview === anchor } ?? false
    }
    /// The system's current text input context is this catcher's, so the palette's picks come here.
    var contextIsCurrent: Bool { inputContext != nil && NSTextInputContext.current === inputContext }

    func configure() {
        delegate = self
        isEditable = true
        isSelectable = true
        isRichText = false
        importsGraphics = false
        allowsUndo = false
        usesFindBar = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        drawsBackground = false
        textColor = .clear
        insertionPointColor = .clear
        focusRingType = .none
        textContainerInset = .zero
        unregisterDraggedTypes()
        setAccessibilityElement(false)
    }

    override var canBecomeKeyView: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    // The button's own cursor rather than a text view's I-beam, and never a drop target.
    override func resetCursorRects() {}
    override func cursorUpdate(with event: NSEvent) {}
    override func mouseMoved(with event: NSEvent) {}
    override func updateDragTypeRegistration() {}
    // Inside the chat's scroll view: a caret that wants to be seen must not scroll the chat.
    override func scrollRangeToVisible(_ range: NSRange) {}
    override func scrollToVisible(_ rect: NSRect) -> Bool { false }

    static func open(at anchor: EmojiAnchorView) {
        guard let window = anchor.window, let messageID = anchor.messageID, let picked = anchor.picked, let closed = anchor.closed else {
            anchor.closed?()
            return
        }
        let catcher: EmojiCatcherView
        if let shared {
            catcher = shared
        } else {
            catcher = EmojiCatcherView(frame: .zero)
            catcher.configure()
            shared = catcher
        }
        if let session, session.catcher === catcher, catcher.superview === anchor, window.firstResponder === catcher {
            // Pressed again while open: the palette may have gone (Esc in its search field), so bring it back.
            note("reopen message=\(messageID)")
            catcher.launch(session)
            return
        }
        end(.silently, "another press")
        var previous = window.firstResponder
        var selection: [NSValue]?
        // A text field's field editor goes when the field stops editing: the field itself gets the keyboard back.
        if let editor = previous as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSResponder {
            previous = field
            selection = editor.selectedRanges
        }
        catcher.place(in: anchor)
        guard window.makeFirstResponder(catcher) else {
            note("open refused message=\(messageID) firstResponder=\(name(window.firstResponder))")
            catcher.removeFromSuperview()
            closed()
            return
        }
        let session = Session(messageID: messageID, picked: picked, closed: closed, previous: previous, catcher: catcher)
        session.selection = selection
        session.window = window
        self.session = session
        watch(session)
        #if DEBUG
        active = catcher
        #endif
        note("open message=\(messageID) firstResponder=\(window.firstResponder === catcher) previous=\(name(previous)) active=\(NSApp.isActive)")
        catcher.launch(session)
    }

    /// Fills the anchor, so `firstRect` is the button. Adding it to the new anchor takes it out of the old one.
    private func place(in anchor: NSView) {
        if superview !== anchor { anchor.addSubview(self) }
        frame = anchor.bounds
        autoresizingMask = [.width, .height]
    }

    /// Opens the palette once AppKit has made the catcher's text input context the current one (the system does that
    /// after the first-responder change; launched before it, the palette found no context). While Pingu is active it
    /// waits a few main-queue turns for that; an inactive app has no current context to wait for.
    private func launch(_ session: Session, turn: Int = 0, since: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        DispatchQueue.main.async { [weak self] in
            guard let self, Self.session === session, session.catcher === self, let window = self.window else {
                Self.note("launch skipped: session over")
                return
            }
            let waited = Int((ProcessInfo.processInfo.systemUptime - since) * 1000)
            if NSApp.isActive, !self.contextIsCurrent, turn < Self.launchTurns, waited < Self.launchWaitMs {
                self.launch(session, turn: turn + 1, since: since)
                return
            }
            if NSApp.isActive, !self.contextIsCurrent {
                // Apple says not to call this; it is the last resort when the system hasn't switched contexts by now.
                Self.note("launch activates the context itself: not current after \(turn) turns, \(waited) ms (current client \(Self.name(NSTextInputContext.current?.client as? NSResponder)))")
                self.inputContext?.activate()
            }
            NSApp.orderFrontCharacterPalette(nil)
            Self.note("launch message=\(session.messageID) firstResponder=\(window.firstResponder === self) contextCurrent=\(self.contextIsCurrent) active=\(NSApp.isActive) key=\(window.isKeyWindow) turns=\(turn) waitedMs=\(waited)")
        }
    }
    private static let launchTurns = 5
    private static let launchWaitMs = 100

    /// The catcher left the window with its anchor (SwiftUI rebuilt the button): the new anchor for the same message
    /// takes it in and gives it the keyboard again.
    static func adopt(at anchor: EmojiAnchorView) {
        guard let session, session.catcher == nil, session.messageID == anchor.messageID, let window = anchor.window,
              window === session.window, let catcher = shared else { return }
        catcher.place(in: anchor)
        guard window.makeFirstResponder(catcher) else { return }
        session.catcher = catcher
        note("adopt message=\(session.messageID) firstResponder=\(window.firstResponder === catcher) contextCurrent=\(catcher.contextIsCurrent)")
    }

    enum Closing { case now, later, silently }

    /// Ends the session and gives the keyboard back, unless something else has already taken it. `closed` runs `now`,
    /// `later` (from inside AppKit's responder changes) or not at all (the store has already moved on).
    static func end(_ closing: Closing, _ reason: String) {
        guard let session else { return }
        self.session = nil
        if let clicks = session.clicks { NSEvent.removeMonitor(clicks) }
        if let resign = session.resign { NotificationCenter.default.removeObserver(resign) }
        let catcher = session.catcher
        if let window = catcher?.window, window.firstResponder === catcher {
            window.makeFirstResponder(session.previous)
            restoreSelection(session)
        } else if catcher == nil, let previous = session.previous as? NSView, let window = previous.window,
                  window.firstResponder === window {
            window.makeFirstResponder(previous)
            restoreSelection(session)
        }
        let window = catcher?.window ?? (session.previous as? NSView)?.window
        note("close \(closing) reason=\(reason) message=\(session.messageID) firstResponder=\(window.map { name($0.firstResponder) } ?? "no window")")
        // Out of the button once AppKit is done with it, unless a new press has placed it again.
        DispatchQueue.main.async { if Self.session == nil { Self.shared?.removeFromSuperview() } }
        switch closing {
        case .now: session.closed()
        case .later: DispatchQueue.main.async { if Self.session == nil { session.closed() } }
        case .silently: break
        }
    }

    /// Back in a text field, the caret goes where it was rather than all the field's text being selected.
    private static func restoreSelection(_ session: Session) {
        guard let ranges = session.selection,
              let editor = (session.previous as? NSControl)?.currentEditor() as? NSTextView else { return }
        let length = (editor.string as NSString).length
        let kept = ranges.filter { NSMaxRange($0.rangeValue) <= length }
        editor.selectedRanges = kept.isEmpty ? [NSValue(range: NSRange(location: length, length: 0))] : kept
    }

    /// The palette says nothing when it closes without a pick, so the session also ends on the next click in one of
    /// Pingu's windows (a click on an add button then opens it again) and when Pingu stops being the active app.
    private static func watch(_ session: Session) {
        session.clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            // The palette's own panel can't become main: a click there is a pick, not a way out.
            MainActor.assumeIsolated {
                if event.window?.canBecomeMain == true { end(.now, "click") }
            }
            return event
        }
        session.resign = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                                object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { end(.now, "resign active") }
        }
    }

    static func note(_ event: String) {
        log.notice("\(event, privacy: .public)")
        #if DEBUG
        events.append(event)
        #endif
    }

    private static func hex(_ text: String) -> String {
        text.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ")
    }

    private static func name(_ responder: NSResponder?) -> String { responder.map { "\(type(of: $0))" } ?? "none" }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        // Rebuilt by SwiftUI mid-session: the session stays open for the new catcher to adopt.
        if newWindow == nil, let session = Self.session, session.catcher === self { session.catcher = nil }
        super.viewWillMove(toWindow: newWindow)
    }

    override func resignFirstResponder() -> Bool {
        // external: AppKit is already moving the keyboard to the view clicked, so the session lets go of it without
        // asking for it back.
        if isOpen {
            Self.session?.catcher = nil
            Self.end(.later, "resigned")
        }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        // Through the input context, so the palette's search can take its keystrokes.
        typing = true
        defer { typing = false }
        super.keyDown(with: event)
    }

    /// A menu action (Paste, Select All, Undo) while the palette is open: the session ends and the action goes to
    /// whatever had the keyboard before. The catcher doesn't answer menu actions itself meanwhile, or its own text
    /// view methods would take them.
    override func responds(to selector: Selector!) -> Bool {
        if let selector, Thread.isMainThread, let session = Self.session, session.catcher === self,
           session.menuActions.contains(selector) {
            return false
        }
        return super.responds(to: selector)
    }

    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        guard let session = Self.session, session.catcher === self else {
            return super.supplementalTarget(forAction: action, sender: sender)
        }
        var responder = session.previous
        while let candidate = responder, !candidate.responds(to: action) { responder = candidate.nextResponder }
        guard let target = responder else { return super.supplementalTarget(forAction: action, sender: sender) }
        return EmojiMenuForwarder(action: action, target: target) {
            Self.end(.now, "menu \(action)")
        }
    }

    // MARK: Text input

    override func insertText(_ string: Any, replacementRange: NSRange) {
        path = replacementRange.location == NSNotFound ? "insertText" : "insertText+range"
        defer { path = "other" }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        path = "markedText"
        defer { path = "other" }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    /// Every way text arrives (a palette pick, typing, marked text committed, paste) asks here first. A single emoji
    /// is the reaction; a typed key goes back to what had the keyboard; nothing is ever kept.
    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard let text = replacementString else { return true }
        let typed = typing
        let emoji = ReactionEmoji.single(text)
        // Characters only for an emoji: typed or composed words never reach the log.
        let what = emoji.map { "scalars=\(Self.hex($0))" } ?? "count=\(text.count)"
        Self.note("insert path=\(path) typing=\(typed) \(what) session=\(isOpen)")
        guard let session = Self.session, session.catcher === self, !text.isEmpty else { return false }
        if let emoji {
            Self.end(.now, "picked")
            Self.note("pick message=\(session.messageID) scalars=\(Self.hex(emoji))")
            session.picked(text)
        } else if typed {
            // A key typed after the palette went away (Esc): it was meant for what had the keyboard.
            let window = self.window
            Self.end(.now, "typed")
            Self.keyboard(in: window, previous: session.previous)?.insertText(text)
        }
        // Anything else from the Character Viewer (a letter, an arrow, a maths symbol) is ignored.
        return false
    }

    override func doCommand(by selector: Selector) {
        guard let session = Self.session, session.catcher === self else { return super.doCommand(by: selector) }
        // Esc, Return or an arrow with no palette to take it: done, and the key goes where it was meant to.
        let window = self.window
        Self.end(.now, "command \(selector)")
        if selector != #selector(cancelOperation(_:)) {
            Self.keyboard(in: window, previous: session.previous)?.doCommand(by: selector)
        }
    }

    /// Who has the keyboard once a session has given it back: a text field's field editor rather than the field.
    private static func keyboard(in window: NSWindow?, previous: NSResponder?) -> NSResponder? {
        guard let responder = window?.firstResponder, responder !== window, !(responder is EmojiCatcherView) else { return previous }
        return responder
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        return window.convertToScreen(convert(bounds, to: nil))
    }
}

/// Stands in for the target of one menu action while the palette is open: menus validate against the real target, and
/// performing the action first ends the palette session, then goes to that target.
private final class EmojiMenuForwarder: NSObject, NSMenuItemValidation {
    let action: Selector
    let target: NSResponder
    let perform: () -> Void

    init(action: Selector, target: NSResponder, perform: @escaping () -> Void) {
        self.action = action
        self.target = target
        self.perform = perform
    }

    override func responds(to selector: Selector!) -> Bool {
        selector == action || super.responds(to: selector)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        guard selector == action else { return super.forwardingTarget(for: selector) }
        perform()
        return target
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let validating = target as? NSMenuItemValidation { return validating.validateMenuItem(item) }
        if let validating = target as? NSUserInterfaceValidations { return validating.validateUserInterfaceItem(item) }
        return true
    }
}
#else
import UIKit

/// Raises the emoji keyboard for the message in `store.reactionPicker` when it is in this chat, through a hidden field.
struct EmojiKeyboardHost: ViewModifier {
    let threadID: String
    @Environment(AppStore.self) private var store

    func body(content: Content) -> some View {
        let messageID = store.reactionPicker.flatMap { id in store.messages[threadID]?.contains { $0.id == id } == true ? id : nil }
        content.background(alignment: .bottom) {
            EmojiKeyboardField(messageID: messageID) { emoji, id in
                store.pickReaction(emoji, messageID: id, in: threadID)
            } closed: { id in
                if store.reactionPicker == id { store.reactionPicker = nil }
            } missing: {
                store.showToast("Turn on the Emoji keyboard in Settings › General › Keyboard")
            }
            .frame(width: 1, height: 1)
            .accessibilityHidden(true)
        }
    }
}

private struct EmojiKeyboardField: UIViewRepresentable {
    let messageID: String?
    let picked: (String, String) -> Void
    let closed: (String) -> Void
    let missing: () -> Void

    func makeUIView(context: Context) -> EmojiInputField { EmojiInputField() }

    func updateUIView(_ field: EmojiInputField, context: Context) {
        field.picked = picked
        field.closed = closed
        field.missing = missing
        field.show(messageID)
    }
}

/// A text field nobody sees whose keyboard is the emoji keyboard, with its own search. One pick reacts and puts the
/// keyboard away; Cancel on the bar above it, or scrolling the chat, puts it away with nothing picked.
final class EmojiInputField: UITextField, UITextFieldDelegate {
    var picked: ((String, String) -> Void)?
    var closed: ((String) -> Void)?
    var missing: (() -> Void)?
    /// The message a pick reacts to, while the keyboard is (or is coming) up.
    private(set) var messageID: String?
    private var raising: Task<Void, Never>?
    #if DEBUG
    static weak var active: EmojiInputField?
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        tintColor = .clear
        textColor = .clear
        autocorrectionType = .no
        spellCheckingType = .no
        inputAccessoryView = Self.bar(cancel: UIAction { [weak self] _ in _ = self?.resignFirstResponder() })
        #if DEBUG
        Self.active = self
        #endif
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var textInputMode: UITextInputMode? {
        UITextInputMode.activeInputModes.first { $0.primaryLanguage == "emoji" } ?? super.textInputMode
    }

    func show(_ id: String?) {
        guard id != messageID else { return }
        messageID = id
        raising?.cancel()
        guard let id else {
            if isFirstResponder { resignFirstResponder() }
            return
        }
        guard UITextInputMode.activeInputModes.contains(where: { $0.primaryLanguage == "emoji" }) else {
            messageID = nil
            closed?(id)
            missing?()
            return
        }
        // becomeFirstResponder fails while a context menu is still going away: try again for a moment.
        raising = Task { [weak self] in
            for _ in 0..<6 {
                guard let self, !Task.isCancelled, self.messageID == id else { return }
                if self.isFirstResponder || self.becomeFirstResponder() {
                    #if DEBUG
                    DebugLog.note("emoji.raise", ["message": id, "mode": self.textInputMode?.primaryLanguage ?? "none"])
                    #endif
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard let self, self.messageID == id else { return }
            self.messageID = nil
            self.closed?(id)
        }
    }

    override func insertText(_ text: String) { take(text) }

    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        if !string.isEmpty { take(string) }
        return false
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool { false }

    func textFieldDidEndEditing(_ textField: UITextField) {
        text = ""
        guard let id = messageID else { return }
        messageID = nil
        raising?.cancel()
        #if DEBUG
        DebugLog.note("emoji.end", ["message": id])
        #endif
        closed?(id)
    }

    /// A pick: the reaction, then the keyboard goes away. A letter typed on another keyboard is ignored.
    private func take(_ text: String) {
        #if DEBUG
        DebugLog.note("emoji.insert", ["text": text, "message": messageID ?? "none", "emoji": ReactionEmoji.single(text) != nil])
        #endif
        guard let id = messageID, let emoji = ReactionEmoji.single(text) else { return }
        messageID = nil
        raising?.cancel()
        picked?(emoji, id)
        resignFirstResponder()
    }

    private static func bar(cancel: UIAction) -> UIView {
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        let label = UILabel()
        label.text = "React with an emoji"
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .secondaryLabel
        bar.items = [UIBarButtonItem(customView: label), .flexibleSpace(), UIBarButtonItem(systemItem: .cancel, primaryAction: cancel)]
        bar.sizeToFit()
        return bar
    }
}
#endif
