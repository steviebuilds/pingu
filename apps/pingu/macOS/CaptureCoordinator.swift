import AppKit
import ApplicationServices
import ObjectiveC

/// The two permissions the capture shortcut can use, and the System Settings panes for them.
enum CapturePermissions {
    static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }
    static var accessibility: Bool { AXIsProcessTrusted() }

    /// Opens Privacy & Security › Screen Recording. Pingu also asks macOS for access, which is what
    /// adds it to that list (an app doesn't appear there until it has asked). Once macOS has been
    /// asked it doesn't prompt again, so repeating the request is harmless.
    static func openScreenRecording() {
        if !screenRecording { _ = CGRequestScreenCaptureAccess() }
        open("Privacy_ScreenCapture")
    }

    /// Same for Accessibility, where asking is what adds Pingu to the list.
    static func openAccessibility() {
        if !accessibility {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        open("Privacy_Accessibility")
    }

    private static func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// What happens when the chord is pressed: pick the window (Pingu's own when Pingu is in front),
/// capture it, read its text, then bring Pingu forward with it in the composer. It never sends.
@MainActor
final class CaptureCoordinator {
    static let shared = CaptureCoordinator()
    private var busy = false
    /// Counts captures, so a finished one only clears `busy` if no newer one has started since.
    private var generation = 0
    private static let textWait: TimeInterval = 3

    /// The task's result, or nil if it hasn't finished in `seconds`. The task carries on in the background.
    private static func result<T: Sendable>(of task: Task<T?, Never>, within seconds: TimeInterval) async -> T? {
        await withCheckedContinuation { continuation in
            let once = OneShot()
            Task { let value = await task.value; if once.take() { continuation.resume(returning: value) } }
            Task { try? await Task.sleep(for: .seconds(seconds)); if once.take() { continuation.resume(returning: nil) } }
        }
    }

    func capture() {
        let store = AppStore.shared
        guard !busy else { return }
        guard CapturePermissions.screenRecording else {
            busy = true
            defer { busy = false }
            bringPinguForward(store)
            explainScreenRecording()
            return
        }
        busy = true
        generation += 1
        let mine = generation
        // The last capture's overlay mustn't end up in this picture; it is taken down now and the
        // grab below waits a moment for the window server to remove it.
        let hadOverlay = CaptureFeedback.shared.cancel()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication
        let picked = WindowPicker.pick(from: WindowInfo.onScreen(), frontPID: front?.processIdentifier, ownPID: ownPID)
        let target: ScreenGrabber.Target
        // Where the picture came from, for the feedback: CGWindow coordinates, origin top left.
        let sourceRect: CGRect
        if let picked {
            target = .window(picked.id)
            sourceRect = picked.bounds
        } else if let display = ScreenGrabber.displayUnderMouse() {
            target = .display(display)
            sourceRect = CGDisplayBounds(display)
        } else {
            busy = false
            failed(store, CaptureError.noDisplay)
            return
        }
        // The sound acknowledges the chord, so it starts before the grab rather than after the encode.
        CaptureFeedback.shared.playSound()
        let appName = picked.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.localizedName ?? $0.ownerName } ?? "the screen"
        let title = picked?.title ?? ""
        let readable: WindowInfo? = picked?.pid == ownPID ? nil : picked

        Task {
            defer { release(mine) }
            let started = Date()
            // The window's text is read at the same time as the picture, off the main actor.
            let reading = Task.detached(priority: .userInitiated) { readable.map { AccessibilityReader.read(window: $0) } }
            do {
                if hadOverlay { try? await Task.sleep(for: .milliseconds(50)) }
                let image = try await ScreenGrabber.image(of: target)
                let encoded = await Task.detached(priority: .userInitiated) { ImageCompressor.jpeg(from: image) }.value
                guard let encoded else { throw CaptureError.encodeFailed }
                // The grab is done, so the flash can start now rather than after the text is read, and
                // the picture goes into the message box at once so the flight has somewhere to land.
                let stamp = Self.stamp()
                let attachment = Self.imageAttachment(jpeg: encoded.data, stamp: stamp)
                CaptureFeedback.shared.begin(sourceRect: sourceRect, image: image, attachmentID: attachment.id, cornerRadius: picked == nil ? 0 : 12)
                let receipt = enter(note: CaptureContext(appName: appName, windowTitle: title).draftNote, image: attachment, store: store)
                // The picture is in; another capture may start while the text is still being read.
                release(mine)
                // The window's text isn't waited for beyond about 3 s in all; it follows the picture.
                let read = await Self.result(of: reading, within: max(0.1, Self.textWait - Date().timeIntervalSince(started)))
                var context = CaptureContext(appName: appName, windowTitle: title.isEmpty ? (read?.title ?? "") : title)
                context.url = read?.url
                context.text = read?.text
                context.textTruncated = read?.truncated ?? false
                await finish(receipt, context: context, stamp: stamp, store: store)
            } catch {
                failed(store, error)
            }
        }
    }

    private func release(_ capture: Int) {
        if generation == capture { busy = false }
    }

    private static func stamp() -> String {
        Date.now.formatted(.dateTime.hour().minute().second()).replacingOccurrences(of: ":", with: ".")
    }

    private static func imageAttachment(jpeg: Data, stamp: String) -> PendingAttachment {
        PendingAttachment(name: "Capture \(stamp).jpg", mime: "image/jpeg", data: jpeg)
    }

    /// Puts the capture in the composer and brings Pingu forward. Separate from `capture()` so it
    /// can be exercised without Screen Recording permission. With `feedback` (the captured area in
    /// CGWindow coordinates, its picture and the corner radius to draw it with) it also starts the
    /// capture animation, as `capture()` does. The page address is added to the note afterwards,
    /// as `capture()` does once the window has been read.
    func deliver(context: CaptureContext, jpeg: Data, store: AppStore, feedback: (rect: CGRect, image: CGImage, cornerRadius: CGFloat)? = nil) {
        let stamp = Self.stamp()
        let image = Self.imageAttachment(jpeg: jpeg, stamp: stamp)
        if let feedback {
            CaptureFeedback.shared.begin(sourceRect: feedback.rect, image: feedback.image, attachmentID: image.id, cornerRadius: feedback.cornerRadius)
        }
        var early = context
        early.url = nil
        let receipt = enter(note: early.draftNote, image: image, store: store)
        Task { await finish(receipt, context: context, stamp: stamp, store: store) }
    }

    /// The first half of the hand-off: the picture and a note without the page address go into the
    /// composer, Pingu comes forward and the feedback is told its landing spot is on the way.
    /// Nil if the picture was left out (the 28 MB cap).
    private func enter(note: String, image: PendingAttachment, store: AppStore) -> AppStore.CaptureReceipt? {
        let receipt = store.receiveCapture(note: note, image: image)
        CaptureFeedback.shared.attachmentAdded(image.id)
        bringPinguForward(store)
        // macOS sometimes declines the first activation and the window may not be key yet; try again.
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !NSApp.isActive { NSApp.activate() }
            try? await Task.sleep(for: .milliseconds(200))
            if !NSApp.isActive { Self.forceActivate() }
            store.composerFocusRequest += 1
        }
        return receipt
    }

    /// The second half, once the window has been read: the page address goes into the note and the
    /// window's text becomes a file beside the picture. Both wait (a second at most) for the card to
    /// land, so the attachments row doesn't move under it.
    private func finish(_ receipt: AppStore.CaptureReceipt?, context: CaptureContext, stamp: String, store: AppStore) async {
        guard let receipt else { return }
        for _ in 0..<40 where store.landingIDs.contains(receipt.imageID) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        store.completeCapture(receipt, note: context.draftNote, extras: [context.textFile(stamp: stamp)].compactMap { $0 })
    }

    /// The old forceful activation, for when macOS refuses the polite one. It's deprecated, so it's
    /// called through the runtime to keep the build free of warnings.
    private static func forceActivate() {
        typealias Activate = @convention(c) (AnyObject, Selector, Bool) -> Void
        let selector = NSSelectorFromString("activateIgnoringOtherApps:")
        guard let method = class_getInstanceMethod(NSApplication.self, selector) else { return }
        unsafeBitCast(method_getImplementation(method), to: Activate.self)(NSApp, selector, true)
    }

    private func failed(_ store: AppStore, _ error: Error) {
        bringPinguForward(store)
        // Capture errors are whole sentences already; system errors get a lead-in.
        store.showToast(error is CaptureError ? error.localizedDescription : "Couldn't capture the window: \(error.localizedDescription)")
    }

    private func bringPinguForward(_ store: AppStore) {
        for window in NSApp.windows where window.isMiniaturized { window.deminiaturize(nil) }
        if let show = store.showMainWindow { show() } else { NSApp.activate() }
    }

    /// Shown whenever the chord is pressed without permission, so it never fails silently.
    private func explainScreenRecording() {
        let alert = NSAlert()
        alert.messageText = "Allow Pingu to record your screen"
        alert.informativeText = """
            The capture shortcut (hold both \(CaptureKeyPair.stored.keyName) keys) takes a picture of the window you're looking at and puts it in the message box. macOS only allows that once you switch Pingu on under Privacy & Security › Screen Recording. It may ask you to quit and reopen Pingu afterwards.

            Optional: also allow Pingu under Accessibility, and each capture will include the window's text and, in a browser, the page address.
            """
        alert.addButton(withTitle: "Open Screen Recording Settings")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn { CapturePermissions.openScreenRecording() }
    }
}

extension AppStore {
    /// What `receiveCapture` put in a composer, so `completeCapture` can add to it later.
    struct CaptureReceipt {
        let key: String
        let imageID: UUID
        /// The note exactly as it was inserted into the draft.
        let note: String
    }

    /// Adds a capture's picture and note to the composer of the open thread, or to a new Chief of
    /// Staff draft when nothing is open, and moves the cursor there. Nothing is sent. If the picture
    /// doesn't fit (the 28 MB cap) nothing is added and the result is nil. Finish with
    /// `completeCapture` once the rest (the page address, the window's text) is known.
    func receiveCapture(note: String, image: PendingAttachment) -> CaptureReceipt? {
        let mode: ComposerMode
        switch selection {
        case .thread(let id)?:
            mode = .thread(id)
        case .new(let bot)?:
            mode = .new(bot)
        case nil:
            startNewThread(bot: PinguDefaults.chiefOfStaff)
            mode = .new(PinguDefaults.chiefOfStaff)
        }
        let key = mode.draftKey
        addAttachments([image], to: key)
        guard draftAttachments[key]?.contains(where: { $0.id == image.id }) == true else { return nil }
        let existing = drafts[key] ?? ""
        let separator = existing.isEmpty || existing.hasSuffix("\n\n") ? "" : existing.hasSuffix("\n") ? "\n" : "\n\n"
        drafts[key] = existing + separator + note + "\n\n"
        draftRevision += 1
        composerFocusRequest += 1
        return CaptureReceipt(key: key, imageID: image.id, note: note)
    }

    /// Replaces the inserted note with `note` (which has the page address) if that exact text, and
    /// the blank line after it, is still in the draft, and adds `extras` beside the picture. Does
    /// nothing if the picture has been sent or removed in the meantime.
    func completeCapture(_ receipt: CaptureReceipt, note: String, extras: [PendingAttachment]) {
        guard draftAttachments[receipt.key]?.contains(where: { $0.id == receipt.imageID }) == true else { return }
        if note != receipt.note, let draft = drafts[receipt.key], let range = draft.range(of: receipt.note + "\n\n", options: .backwards) {
            drafts[receipt.key] = draft.replacingCharacters(in: range, with: note + "\n\n")
            draftRevision += 1
        }
        addAttachments(extras, to: receipt.key)
    }
}
