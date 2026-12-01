import Foundation
import MarkdownUI
import Observation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import Quartz
#endif

// Clicking (Mac) or tapping (iPhone) an image in a bot reply opens it full size in Quick Look, as
// the composer's attachment chips do. Quick Look only takes file URLs, so the image is downloaded
// into PinguPreview first (AttachmentPreview; old folders are swept at launch) and kept for as long as the chat is
// open, so a second click is instant.

/// One per chat. Downloads the images it is asked to show and holds what Quick Look is showing.
@MainActor
@Observable
final class ImagePreviewer {
    /// The local file Quick Look is showing; nil while no preview is open.
    var previewURL: URL?
    /// What the arrow keys move through on the Mac: the thread's images that have been downloaded, in thread order.
    var items: [URL] = []

    /// Most files kept for the chat; the oldest go first, never one Quick Look has.
    static let maxCached = 30
    /// Bytes: a bigger image than this isn't previewed.
    static let maxBytes = 50 * 1024 * 1024

    @ObservationIgnored private weak var store: AppStore?
    @ObservationIgnored private var threadID = ""
    /// Remote URL to the local file, oldest first in `order`.
    @ObservationIgnored private var cache: [URL: URL] = [:]
    @ObservationIgnored private var order: [URL] = []
    @ObservationIgnored private var inflight: [URL: Download] = [:]
    /// The chat went away while a preview was open: delete the files when it closes.
    @ObservationIgnored private var retireWhenClosed = false

    /// A download in progress; a class so a finished one can tell whether it is still the one in `inflight`.
    private final class Download {
        let task: Task<URL?, Never>
        init(_ remote: URL) { task = Task { await ImageDownload.fetch(remote) } }
    }
    /// Bumped when the chat goes away, so a download that lands after that is thrown away.
    @ObservationIgnored private var epoch = 0
    /// Bumped by each click, so the previous click's neighbours don't replace this one's.
    @ObservationIgnored private var generation = 0
    #if DEBUG
    /// The chat on screen, for the `imagepreview` and `previewinfo` debug hooks.
    static weak var current: ImagePreviewer?
    #endif

    // Whatever way the chat goes, its files go with it: one that went while a preview was open, and whose
    // preview never reported closing, would otherwise leave them for the 12-hour sweep.
    deinit {
        for local in cache.values { AttachmentPreview.remove(local) }
    }

    func attach(store: AppStore, threadID: String) {
        self.store = store
        self.threadID = threadID
        retireWhenClosed = false
        #if DEBUG
        Self.current = self
        #endif
    }

    var threadImages: [URL] {
        guard let store else { return [] }
        var seen = Set<URL>()
        return store.messageList(threadID).items
            .flatMap { message -> [URL] in
                switch message.role {
                case .assistant:
                    let linked = Self.linkedImageURLs(in: message.text)
                    return Self.imageURLs(in: message.text).filter { !linked.contains($0) }
                case .user:
                    return store.sentImageURLs(message)
                default:
                    return []
                }
            }
            .filter { seen.insert($0).inserted }
    }

    /// The URLs of `![alt](url)` images in Markdown text.
    nonisolated static func imageURLs(in markdown: String) -> [URL] {
        guard markdown.contains("![") else { return [] }
        let pattern = #/!\[[^\]]*\]\(\s*<?([^)\s>]+)/#
        return markdown.matches(of: pattern).compactMap { match in
            guard let url = URL(string: String(match.output.1)), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return nil }
            return url
        }
    }

    /// The images that are a link's text, `[![alt](image)](link)`: a tap on one follows the link.
    nonisolated static func linkedImageURLs(in markdown: String) -> Set<URL> {
        guard markdown.contains("[![") else { return [] }
        let pattern = #/\[\s*!\[[^\]]*\]\(\s*<?([^)\s>]+)[^)]*\)\s*\]\(/#
        return Set(markdown.matches(of: pattern).compactMap { URL(string: String($0.output.1)) })
    }

    /// Opens the image: as soon as it is downloaded it is shown, then the thread's other images are
    /// fetched and added for the arrow keys.
    func open(_ remote: URL) {
        generation += 1
        let mine = generation
        let started = epoch
        Task {
            guard let local = await file(for: remote) else {
                // Not when the chat went away meanwhile: that download was thrown away on purpose.
                if started == epoch { store?.showToast("Couldn't open a preview of that image.") }
                return
            }
            guard mine == generation else { return }
            items = [local]
            previewURL = local
            await addNeighbours(of: remote, shown: local, generation: mine)
        }
    }

    func retire() {
        #if os(macOS)
        if previewURL != nil {
            let panel = QLPreviewPanel.sharedPreviewPanelExists() ? QLPreviewPanel.shared() : nil
            #if DEBUG
            DebugLog.note("preview.retire", ["panelVisible": panel?.isVisible ?? false])
            #endif
            if let panel, panel.isVisible { panel.close() }
            previewURL = nil
        }
        #endif
        guard previewURL == nil else {
            retireWhenClosed = true
            return
        }
        epoch += 1
        for download in inflight.values { download.task.cancel() }
        inflight = [:]
        for local in cache.values { AttachmentPreview.remove(local) }
        cache = [:]
        order = []
        items = []
    }

    /// Quick Look closed: nothing is showing any more, so the arrow-key list goes, and so do the files if the chat went away meanwhile.
    func previewClosed() {
        guard previewURL == nil else { return }
        items = []
        if retireWhenClosed {
            retireWhenClosed = false
            retire()
        }
    }

    // MARK: Files

    private func addNeighbours(of remote: URL, shown local: URL, generation mine: Int) async {
        // Up to 30 images around the clicked one, so the cache can hold them all.
        let thread = threadImages
        let start = max(0, min((thread.firstIndex(of: remote) ?? 0) - Self.maxCached / 2, thread.count - Self.maxCached))
        let all = Array(thread[start...].prefix(Self.maxCached))
        let others = all.filter { $0 != remote }
        guard !others.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for url in others { group.addTask { _ = await self.file(for: url) } }
        }
        // One update at the end, and only if Quick Look is still on this click's image, so the panel isn't reloaded under the reader.
        guard mine == generation, previewURL == local else { return }
        var ordered = all.compactMap { cache[$0] }
        if !ordered.contains(local) { ordered.insert(local, at: 0) }
        items = ordered
    }

    private func file(for remote: URL) async -> URL? {
        if let local = cache[remote], FileManager.default.fileExists(atPath: local.path) {
            // Used again, so it is the last to go.
            order.removeAll { $0 == remote }
            order.append(remote)
            return local
        }
        let started = epoch
        let download = inflight[remote] ?? {
            let download = Download(remote)
            inflight[remote] = download
            return download
        }()
        let local = await download.task.value
        if inflight[remote] === download { inflight[remote] = nil }
        guard let local else { return nil }
        // The chat went away while this downloaded.
        guard started == epoch else {
            AttachmentPreview.remove(local)
            return nil
        }
        cache[remote] = local
        order.removeAll { $0 == remote }
        order.append(remote)
        trim(keeping: local)
        return local
    }

    /// Drops the oldest files over the limit, never the one just added or one Quick Look has.
    private func trim(keeping added: URL) {
        let showing = Set(items).union([added]).union(previewURL.map { [$0] } ?? [])
        while cache.count > Self.maxCached,
              let oldest = order.first(where: { cache[$0].map { !showing.contains($0) } ?? true }) {
            if let local = cache[oldest] { AttachmentPreview.remove(local) }
            cache[oldest] = nil
            order.removeAll { $0 == oldest }
        }
    }
}

/// Downloads an image into PinguPreview.
enum ImageDownload {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }()

    /// The local file, or nil if the download failed, took too long, was over the size limit or isn't an image.
    static func fetch(_ remote: URL) async -> URL? {
        var request = URLRequest(url: remote)
        request.timeoutInterval = 30
        guard let (downloaded, response) = try? await session.download(for: request) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: downloaded)
            return nil
        }
        // An image type, or none given / a generic one from a server that doesn't know, when the name says it is an image.
        let mimeType = response.mimeType ?? ""
        let namedAsImage = UTType(filenameExtension: remote.pathExtension)?.conforms(to: .image) == true
        guard mimeType.hasPrefix("image/") || (namedAsImage && (mimeType.isEmpty || mimeType == "application/octet-stream")) else {
            try? FileManager.default.removeItem(at: downloaded)
            return nil
        }
        let size = (try? downloaded.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= ImagePreviewer.maxBytes else {
            try? FileManager.default.removeItem(at: downloaded)
            return nil
        }
        var name = remote.lastPathComponent == "/" ? "" : remote.lastPathComponent
        if name.isEmpty { name = "Image" }
        // Quick Look picks its viewer by the extension, so a name whose extension isn't an image's gets the MIME type's added.
        let mime = response.mimeType ?? ""
        if UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .image) != true,
           let ext = UTType(mimeType: mime)?.preferredFilenameExtension {
            name += "." + ext
        }
        return AttachmentPreview.adopt(downloaded, name: name, mime: mime)
    }
}

// MARK: Views

/// Sets up a chat's previews: the previewer in the environment for the images, and the Quick Look
/// presentation. A modifier of its own, so the chat's body doesn't re-run when a preview opens or closes.
struct ImagePreviewHost: ViewModifier {
    let previewer: ImagePreviewer

    func body(content: Content) -> some View {
        @Bindable var previewer = previewer
        content
            .environment(previewer)
            .quickLookPreview($previewer.previewURL, in: previewer.items)
            .onChange(of: previewer.previewURL) { _, new in
                if new == nil { previewer.previewClosed() }
            }
    }
}

/// A reply's image (ChatImage, fitted to the column), made clickable. Nothing is added to the layout:
/// a tap target, a cursor and accessibility on the image as it is drawn.
struct PreviewableImageProvider: ImageProvider {
    func makeImage(url: URL?) -> some View {
        PreviewableImage(url: url, image: ChatImage(url: url).id(url))
    }
}

extension EnvironmentValues {
    /// The reply's images that are links (`[![alt](image)](link)`), which open their link rather than a preview.
    @Entry var linkedImageURLs: Set<URL> = []
}

extension MessageAttachmentRef {
    /// A picture, by its MIME type or, without one, its name.
    var isImage: Bool {
        if let mime, !mime.isEmpty { return mime.hasPrefix("image/") }
        return UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .image) == true
    }
}

extension AppStore {
    func sentImageURLs(_ message: ChatMessage) -> [URL] {
        (message.meta?.attachments ?? [])
            .filter { $0.voice == nil && $0.isImage }
            .compactMap { attachmentURL($0, threadID: message.threadId) }
    }
}

struct PreviewableImage<Image: View>: View {
    let url: URL?
    let image: Image
    var label = "Preview image"
    /// Nil outside a chat (nothing to present with), where the image is just drawn.
    @Environment(ImagePreviewer.self) private var previewer: ImagePreviewer?
    @Environment(\.linkedImageURLs) private var linked

    var body: some View {
        if previewer == nil || url.map(linked.contains) == true {
            // A linked image keeps MarkdownUI's own button around it, which opens the link.
            image
        } else {
            image
                .contentShape(Rectangle())
                .onTapGesture {
                    if let url, let previewer { previewer.open(url) }
                }
                #if os(macOS)
                .pointerStyle(.link)
                .allowsWindowActivationEvents(true)
                #endif
                // The drawn image is decorative, which hides it from VoiceOver, so the button is an element of its own.
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(label)
                .accessibilityAction {
                    if let url, let previewer { previewer.open(url) }
                }
        }
    }
}
