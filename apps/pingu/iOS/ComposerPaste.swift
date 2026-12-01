import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Paste with a picture or a file on the pasteboard attaches it, as a drop does; text pastes as before.
struct ComposerPasteHook: UIViewRepresentable {
    let add: (AttachmentBatch) -> Void

    func makeUIView(context: Context) -> HookView {
        let view = HookView()
        view.isUserInteractionEnabled = false
        view.delegate.add = add
        return view
    }

    func updateUIView(_ view: HookView, context: Context) {
        view.delegate.add = add
        DispatchQueue.main.async { view.attach() }
    }

    final class HookView: UIView {
        let delegate = ComposerPasteDelegate()
        private weak var textView: UITextView?

        override init(frame: CGRect) {
            super.init(frame: frame)
            for name in [UIPasteboard.changedNotification, UIApplication.didBecomeActiveNotification, UITextView.textDidBeginEditingNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(syncWithPasteboard), name: name, object: nil)
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attach()
        }

        /// The nearest editable text view: the field this sits behind. SwiftUI may replace it, so this runs
        /// again on layout and update; it does nothing while the same text view is set up.
        func attach() {
            guard window != nil else { return }
            var ancestor = superview
            var found: UITextView?
            for _ in 0..<6 {
                guard let current = ancestor else { break }
                found = Self.editableTextView(in: current)
                if found != nil { break }
                ancestor = current.superview
            }
            guard let found, found !== textView || found.pasteDelegate !== delegate else { return }
            textView = found
            if found.pasteDelegate !== delegate { delegate.original = found.pasteDelegate }
            found.pasteDelegate = delegate
            found.pasteConfiguration = ComposerPasteDelegate.configuration
            syncWithPasteboard()
            #if DEBUG
            DebugLog.note("paste.hook", ["textView": "\(type(of: found))", "originalDelegate": delegate.original.map { "\(type(of: $0))" } ?? "nil"])
            #endif
        }

        @objc private func syncWithPasteboard() {
            guard let textView else { return }
            let board = UIPasteboard.general
            let attachable = board.numberOfItems > 0 && !board.hasStrings && (board.hasImages || !board.hasURLs)
            if textView.allowsEditingTextAttributes != attachable { textView.allowsEditingTextAttributes = attachable }
        }

        private static func editableTextView(in view: UIView) -> UITextView? {
            var queue = [view]
            while !queue.isEmpty {
                let next = queue.removeFirst()
                if let text = next as? UITextView, text.isEditable { return text }
                queue += next.subviews
            }
            return nil
        }
    }
}

/// Text (and links) go to the text view as before; a picture or any other file is taken out of the paste
/// and loaded as a drop's would be. Copied files win, then text, as on the Mac: rich text often carries a
/// picture of itself, and that should paste as text.
final class ComposerPasteDelegate: NSObject, UITextPasteDelegate {
    var add: ((AttachmentBatch) -> Void)?
    /// Whatever delegate the text view had, so its other paste behaviour is kept.
    weak var original: UITextPasteDelegate?

    /// Text as before, plus pictures and files.
    static let configuration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.text, .url, .image, .data].map(\.identifier))

    func textPasteConfigurationSupporting(_ textPasteConfigurationSupporting: UITextPasteConfigurationSupporting, transform item: UITextPasteItem) {
        let provider = item.itemProvider
        let kind = Self.kind(of: provider)
        #if DEBUG
        DebugLog.note("paste.item", ["types": provider.registeredTypeIdentifiers, "kind": kind.rawValue])
        #endif
        guard kind != .text else {
            if let original, original.responds(to: #selector(UITextPasteDelegate.textPasteConfigurationSupporting(_:transform:))) {
                original.textPasteConfigurationSupporting?(textPasteConfigurationSupporting, transform: item)
            } else {
                item.setDefaultResult()
            }
            return
        }
        let add = add
        Task { @MainActor in
            let batch = kind == .file ? await Self.loadFile(provider) : await AttachmentLoader.load(providers: [provider])
            #if DEBUG
            DebugLog.note("paste.attach", ["attachments": batch.attachments.map(\.name), "tooLarge": batch.tooLarge])
            #endif
            if !batch.attachments.isEmpty || !batch.tooLarge.isEmpty { add?(batch) }
            item.setNoResult()
        }
    }

    // Everything else the original delegate does stays with it.
    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : nil
    }

    /// `dropped`: what a drop carries (copied files, pictures), loaded as a drop is. `file`: any other data.
    private enum Kind: String { case text, dropped, file }

    private static func kind(of provider: NSItemProvider) -> Kind {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        if types.contains(where: { $0.conforms(to: .fileURL) }) { return .dropped }
        if types.contains(where: { $0.conforms(to: .text) || $0.conforms(to: .url) }) { return .text }
        if types.contains(where: { $0.conforms(to: .image) }) { return .dropped }
        return types.contains(where: { $0.conforms(to: .data) }) ? .file : .text
    }

    /// A copied file (a PDF from Files or Mail), from the copy the system hands over, under the name it came with.
    private static func loadFile(_ provider: NSItemProvider) async -> AttachmentBatch {
        guard let typeID = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true }) else { return AttachmentBatch() }
        let copy: URL? = await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, _ in
                // The system deletes its copy when this returns, so keep one of our own.
                guard let url else { return continuation.resume(returning: nil) }
                let ext = url.pathExtension.isEmpty ? (UTType(typeID)?.preferredFilenameExtension ?? "") : url.pathExtension
                var name = provider.suggestedName ?? "Pasted file"
                if (name as NSString).pathExtension.isEmpty, !ext.isEmpty { name += ".\(ext)" }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PinguPaste-\(UUID().uuidString)", isDirectory: true)
                let file = folder.appendingPathComponent(name)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: file)
                    continuation.resume(returning: file)
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    continuation.resume(returning: nil)
                }
            }
        }
        guard let copy else { return AttachmentBatch() }
        let batch = await AttachmentLoader.files(urls: [copy])
        try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
        return batch
    }
}
