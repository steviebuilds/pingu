import Foundation
import ImageIO
import MarkdownUI
import SwiftUI

/// A downsampled image and the size it really is, in pixels.
struct ChatBitmap: @unchecked Sendable {
    let cgImage: CGImage
    let pixelSize: CGSize
}

/// Downloads, downsamples and keeps the images in bot replies.
final class ChatImageLoader: @unchecked Sendable {
    static let shared = ChatImageLoader()

    /// Pixels on the longest side once downsampled: sharp across the column (the Mac's at 2x, the
    /// iPhone's at 3x), and a few MB each, as a thread keeps all its images while it is open.
    #if os(macOS)
    private static let maxPixels: CGFloat = 1600
    #else
    private static let maxPixels: CGFloat = 1200
    #endif

    private let bitmaps: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        cache.countLimit = 60
        cache.totalCostLimit = 160 * 1024 * 1024
        return cache
    }()
    private let lock = NSLock()
    private var inflight: [URL: Task<ChatBitmap?, Never>] = [:]

    private final class Box {
        let bitmap: ChatBitmap
        init(_ bitmap: ChatBitmap) { self.bitmap = bitmap }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ChatImages", isDirectory: true)
        configuration.urlCache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 150 * 1024 * 1024, directory: directory)
        return URLSession(configuration: configuration)
    }()

    /// A few downloads at a time, so a thread full of screenshots loads them in turn rather than all
    /// at once, each racing its own timeout on a slow connection.
    private static let gate = DownloadGate(slots: 4)

    func cached(_ url: URL) -> ChatBitmap? {
        bitmaps.object(forKey: url as NSURL)?.bitmap
    }

    /// The image, from memory, a download already under way, or a new one; nil if it can't be had.
    func load(_ url: URL) async -> ChatBitmap? {
        if let hit = cached(url) { return hit }
        let task: Task<ChatBitmap?, Never> = lock.withLock {
            if let running = inflight[url] { return running }
            // The download keeps its result and clears itself, so a caller arriving as it finishes
            // finds the image in memory rather than starting another.
            let task = Task.detached(priority: .userInitiated) { [self] in
                let bitmap = await Self.fetch(url)
                if let bitmap {
                    bitmaps.setObject(Box(bitmap), forKey: url as NSURL, cost: bitmap.cgImage.bytesPerRow * bitmap.cgImage.height)
                    ImageSizeMemory.remember(bitmap.pixelSize, for: url)
                }
                lock.withLock { inflight[url] = nil }
                return bitmap
            }
            inflight[url] = task
            return task
        }
        return await task.value
    }

    private static func fetch(_ url: URL) async -> ChatBitmap? {
        await gate.enter()
        let result = try? await session.data(from: url)
        await gate.leave()
        guard let (data, response) = result else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        return decode(data)
    }

    private static func decode(_ data: Data) -> ChatBitmap? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else { return nil }
        // Orientations 5–8 are turned a quarter, so the picture is as tall as the pixels are wide.
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let size = orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixels, max(width, height)),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return ChatBitmap(cgImage: image, pixelSize: size)
    }
}

/// Lets a fixed number of callers through at once; the rest wait their turn.
private actor DownloadGate {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(slots: Int) { free = slots }

    func enter() async {
        if free > 0 {
            free -= 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty {
            free += 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}

/// Image sizes, in pixels, by URL, kept across launches so the chat can reserve each image's box
/// before it loads. The most recent few hundred.
enum ImageSizeMemory {
    private static let key = "ChatImageSizes"
    private static let limit = 400
    private static let lock = NSLock()
    /// URL string to [width, height]; `order` is oldest first.
    nonisolated(unsafe) private static var sizes: [String: [Double]] = [:]
    nonisolated(unsafe) private static var order: [String] = []
    nonisolated(unsafe) private static var loaded = false

    static func size(for url: URL) -> CGSize? {
        lock.withLock {
            loadIfNeeded()
            guard let pair = sizes[url.absoluteString], pair.count == 2, pair[0] > 0, pair[1] > 0 else { return nil }
            return CGSize(width: pair[0], height: pair[1])
        }
    }

    static func remember(_ size: CGSize, for url: URL) {
        lock.withLock {
            loadIfNeeded()
            let id = url.absoluteString
            let pair = [Double(size.width), Double(size.height)]
            if sizes[id] == pair { return }
            sizes[id] = pair
            order.removeAll { $0 == id }
            order.append(id)
            while order.count > limit { sizes[order.removeFirst()] = nil }
            UserDefaults.standard.set(["sizes": sizes, "order": order], forKey: key)
        }
    }

    private static func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        let saved = UserDefaults.standard.dictionary(forKey: key)
        sizes = saved?["sizes"] as? [String: [Double]] ?? [:]
        order = (saved?["order"] as? [String] ?? []).filter { sizes[$0] != nil }
    }
}

/// An image in a bot reply, fitted to the column; its box is the right shape before it loads.
struct ChatImage: View {
    let url: URL?
    @State private var bitmap: ChatBitmap?
    @State private var failed = false

    init(url: URL?) {
        self.url = url
        _bitmap = State(initialValue: url.flatMap { ChatImageLoader.shared.cached($0) })
    }

    var body: some View {
        if failed {
            Label("Image unavailable", systemImage: "photo")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
        } else {
            FittedImageLayout(size: bitmap?.pixelSize ?? url.flatMap(ImageSizeMemory.size(for:))) {
                if let bitmap {
                    Image(decorative: bitmap.cgImage, scale: 1)
                        .resizable()
                        .interpolation(.high)
                } else {
                    Color.secondary.opacity(0.08)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.5)
            )
            .task(id: url) {
                guard bitmap == nil else { return }
                guard let url else {
                    failed = true
                    return
                }
                // Three tries, a few seconds apart: a download that fails on a weak connection
                // usually works a moment later.
                for attempt in 0..<3 {
                    if attempt > 0 { try? await Task.sleep(for: .seconds(4 * attempt)) }
                    if Task.isCancelled { return }
                    if let loaded = await ChatImageLoader.shared.load(url) {
                        if !Task.isCancelled { bitmap = loaded }
                        return
                    }
                }
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

/// As wide as the column allows, but no wider than the image really is (a pixel to a point) and no
/// taller than ChatMetrics.maxImageHeight; always the image's own shape. Unknown size: a 16:10 box
/// across the column.
struct FittedImageLayout: Layout {
    /// The image's size in pixels, if known.
    let size: CGSize?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let natural = size ?? CGSize(width: CGFloat.infinity, height: CGFloat.infinity)
        let aspect = size.map { $0.width / $0.height } ?? 1.6
        var width = min(natural.width, ChatMetrics.maxImageHeight * aspect)
        if let available = proposal.width, available.isFinite { width = min(width, available) }
        if !width.isFinite { width = ChatMetrics.maxColumnWidth }
        width = max(width, 1)
        return CGSize(width: width, height: width / aspect)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        }
    }
}

/// An image in the middle of a line of text can't be fitted to the column, so it is drawn small:
/// at most 240 points on its longest side. Images on a line of their own are split out by
/// MarkdownBlockParser and drawn by ChatImage.
struct ChatInlineImageProvider: InlineImageProvider {
    private static let maxSide: CGFloat = 240

    func image(with url: URL, label: String) async throws -> Image {
        guard let bitmap = await ChatImageLoader.shared.load(url) else { throw URLError(.cannotDecodeContentData) }
        let pixels = CGFloat(max(bitmap.cgImage.width, bitmap.cgImage.height))
        return Image(bitmap.cgImage, scale: max(1, pixels / Self.maxSide), label: Text(label))
    }
}
