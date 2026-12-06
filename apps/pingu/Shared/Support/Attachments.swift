import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct PendingAttachment: Identifiable, Hashable {
    let id = UUID()
    var name: String
    var mime: String
    var data: Data
    /// Set on a voice note: sent along so the server can transcribe it and draw the waveform.
    var voice: VoicePayload?
    /// The recording on this device, kept until the sent note can reuse it for playback.
    var localFile: URL?
    var video: PendingVideo?

    var isImage: Bool { mime.hasPrefix("image/") }
    var isVoice: Bool { voice != nil }
    var isVideo: Bool { video != nil }
    var size: Int64 { video?.size ?? Int64(data.count) }
    var payload: AttachmentPayload { AttachmentPayload(name: name, mime: mime, dataBase64: data.base64EncodedString(), voice: voice) }

    /// A finished recording as an attachment.
    static func voiceNote(_ clip: VoiceClip) -> PendingAttachment? {
        guard let data = try? Data(contentsOf: clip.file), !data.isEmpty else { return nil }
        return PendingAttachment(name: "voice-note.m4a", mime: "audio/mp4", data: data,
                                 voice: VoicePayload(durationSec: clip.duration, levels: clip.sentLevels), localFile: clip.file)
    }

    /// Base64-encodes every file off the main actor.
    static func payloads(_ attachments: [PendingAttachment]) async -> [AttachmentPayload]? {
        guard !attachments.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) { attachments.map(\.payload) }.value
    }

    static func video(_ video: PendingVideo, name: String, mime: String) -> PendingAttachment {
        PendingAttachment(name: name, mime: mime, data: Data(), video: video)
    }
}

/// What a load produced: the attachments, plus the names of any left out for size.
struct AttachmentBatch: Sendable {
    var attachments: [PendingAttachment] = []
    var tooLarge: [String] = []
    var videosTooLarge: [String] = []

    var isEmpty: Bool { attachments.isEmpty && tooLarge.isEmpty && videosTooLarge.isEmpty }

    mutating func append(_ other: AttachmentBatch) {
        attachments.append(contentsOf: other.attachments)
        tooLarge.append(contentsOf: other.tooLarge)
        videosTooLarge.append(contentsOf: other.videosTooLarge)
    }
}

/// File reads, image conversion and base64 can be slow, so the async entry points run them
/// off the main actor. The synchronous helpers below are for use inside those tasks.
enum AttachmentLoader {
    /// The server rejects bodies over 40 MB and base64 adds a third, so one message's
    /// attachments are capped well under that.
    static let maxBytes = 25 * 1024 * 1024
    static let maxTotalBytes = 28 * 1024 * 1024
    static let maxPixel = 2048
    /// A photo at `maxPixel` comes to a few hundred KB at this quality; Apple's own are several MB.
    static let jpegQuality = 0.8
    /// A PNG this small, within `maxPixel`, stays as it is, so a screenshot stays crisp.
    private static let maxKeptPNGBytes = 1_000_000
    private static let maxKeptGIFBytes = 4_000_000
    private static let maxKeptGIFPixel: CGFloat = 2560

    // MARK: Async entry points

    static func files(urls: [URL]) async -> AttachmentBatch {
        var batch = await Task.detached(priority: .userInitiated) { filesSync(urls: urls) }.value
        batch.attachments = await VideoImport.described(batch.attachments)
        return batch
    }

    static func loadImage(data: Data, name: String, type: UTType?) async -> PendingAttachment? {
        await Task.detached(priority: .userInitiated) { image(data: data, name: name, type: type) }.value
    }

    static func load(providers: [NSItemProvider]) async -> AttachmentBatch {
        var out = AttachmentBatch()
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                if let url = await loadURL(provider) { out.append(await files(urls: [url])) }
                continue
            }
            if let typeID = provider.registeredTypeIdentifiers.first(where: { VideoImport.isVideo(UTType($0)) }) {
                if let file = await loadMovie(provider, typeID) { out.attachments.append(await VideoImport.attachment(for: file)) }
                continue
            }
            if let typeID = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }),
               let data = await loadData(provider, typeID),
               let attachment = await loadImage(data: data, name: provider.suggestedName ?? "Image", type: UTType(typeID)) {
                out.attachments.append(attachment)
            }
        }
        return out
    }

    // MARK: Synchronous helpers (call off the main actor)

    static func filesSync(urls: [URL]) -> AttachmentBatch {
        var batch = AttachmentBatch()
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if VideoImport.isVideo(UTType(filenameExtension: url.pathExtension)) {
                if VideoImport.fileSize(url) > VideoImport.maxBytes {
                    batch.videosTooLarge.append(url.lastPathComponent)
                } else if let video = VideoImport.importSync(url) {
                    batch.attachments.append(video)
                }
                continue
            }
            // Check the size first so a huge file is never read into memory.
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxBytes {
                batch.tooLarge.append(url.lastPathComponent)
                continue
            }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            if data.count > maxBytes {
                batch.tooLarge.append(url.lastPathComponent)
                continue
            }
            let type = UTType(filenameExtension: url.pathExtension)
            if let type, type.conforms(to: .image),
               let image = image(data: data, name: url.lastPathComponent, type: type) {
                batch.attachments.append(image)
            } else {
                batch.attachments.append(PendingAttachment(name: url.lastPathComponent, mime: type?.preferredMIMEType ?? "application/octet-stream", data: data))
            }
        }
        return batch
    }

    /// Pictures become JPEGs of at most `maxPixel` at `jpegQuality`, even small ones (HEIC, TIFF, WebP and JPEG alike), unless
    /// that would make a JPEG bigger. A small PNG or GIF stays as it is. A picture with see-through pixels becomes a PNG of
    /// at most `maxPixel` instead, so it isn't flattened onto black; a PNG or WebP stays as it is when that PNG wouldn't be
    /// smaller. A PNG, JPEG, GIF or WebP that ImageIO can't handle goes as it is; any other type that fails is nil.
    static func image(data: Data, name: String, type: UTType?) -> PendingAttachment? {
        let mime = type?.preferredMIMEType ?? "image/png"
        let kept: PendingAttachment = {
            let ext = type?.preferredFilenameExtension ?? "png"
            let finalName = (name as NSString).pathExtension.isEmpty ? "\(name).\(ext)" : name
            return PendingAttachment(name: finalName, mime: mime, data: data)
        }()
        let fallback = ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mime) ? kept : nil
        guard let info = ImageNormalizer.info(data) else { return fallback }
        if mime == "image/gif", data.count < maxKeptGIFBytes, info.pixel <= maxKeptGIFPixel { return kept }
        if mime == "image/png", data.count <= maxKeptPNGBytes, info.pixel <= CGFloat(maxPixel) { return kept }
        guard let picture = ImageNormalizer.thumbnail(data, maxPixel: maxPixel) else { return fallback }
        let base = (name as NSString).deletingPathExtension.isEmpty ? "image" : (name as NSString).deletingPathExtension
        // Screenshots and exports often have an alpha channel with nothing see-through in it; those go as JPEG.
        if info.hasAlpha, !ImageNormalizer.isOpaque(picture) {
            // A HEIC or TIFF isn't kept: not every reader takes it.
            let keepsAlpha = mime == "image/png" || mime == "image/webp"
            if keepsAlpha, info.pixel <= CGFloat(maxPixel) { return kept }
            guard let png = ImageNormalizer.encode(picture, as: .png) else { return fallback }
            // Shrinking a well-compressed PNG or WebP can make it bigger; then the original goes.
            if keepsAlpha, png.count >= data.count { return kept }
            return PendingAttachment(name: base + ".png", mime: "image/png", data: png)
        }
        guard let jpeg = ImageNormalizer.encode(picture, as: .jpeg, quality: jpegQuality) else { return fallback }
        if mime == "image/jpeg", jpeg.count >= data.count { return kept }
        return PendingAttachment(name: base + ".jpg", mime: "image/jpeg", data: jpeg)
    }

    /// A photo already decoded and upright (the camera's, drawn at most `maxPixel`): one JPEG encode at `jpegQuality`.
    static func photo(_ image: CGImage, name: String) -> PendingAttachment? {
        guard let jpeg = ImageNormalizer.encode(image, as: .jpeg, quality: jpegQuality) else { return nil }
        return PendingAttachment(name: name + ".jpg", mime: "image/jpeg", data: jpeg)
    }

    private static func loadURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }

    private static func loadMovie(_ provider: NSItemProvider, _ type: String) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                continuation.resume(returning: url.flatMap { VideoImport.copyIn($0) })
            }
        }
    }

    private static func loadData(_ provider: NSItemProvider, _ type: String) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in continuation.resume(returning: data) }
        }
    }
}

/// Puts a pending attachment in a temporary file so Quick Look can show it (it only takes file
/// URLs). Each preview gets its own folder under PinguPreview, so the original name is kept and
/// the whole folder can be removed when the preview closes.
enum AttachmentPreview {
    private static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("PinguPreview", isDirectory: true) }

    /// Writes the data off the main actor. Nil if the file couldn't be written.
    static func write(_ attachment: PendingAttachment) async -> URL? {
        if let video = attachment.video { return video.file }
        return await Task.detached(priority: .userInitiated) { writeSync(attachment) }.value
    }

    /// Moves a downloaded file (an image from a bot reply) into a folder of its own under PinguPreview, named
    /// like `fileName(name:mime:)` says. Nil if it couldn't be moved.
    static func adopt(_ downloaded: URL, name: String, mime: String) -> URL? {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = folder.appendingPathComponent(fileName(name: name, mime: mime))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: downloaded, to: file)
            return file
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
    }

    /// Clears out what a preview left behind (one open when the app quit, or that nothing closed): folders
    /// older than 12 hours. Younger ones stay, as another running copy of the app (a test copy next to
    /// the real one) may be showing them. Call once at launch.
    static func sweep() {
        let cutoff = Date().addingTimeInterval(-12 * 3600)
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys) else { return }
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            if modified < cutoff { try? FileManager.default.removeItem(at: entry) }
        }
    }

    /// Deletes the folder a preview file was written into. Anything outside PinguPreview is left alone.
    static func remove(_ file: URL) {
        let folder = file.deletingLastPathComponent()
        guard folder.deletingLastPathComponent().lastPathComponent == root.lastPathComponent else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// A name that is safe as a single path component: no slashes, no leading dot, an extension
    /// (from the MIME type when the name has none) because Quick Look chooses its viewer by it, and
    /// a base of at most 200 bytes of UTF-8, since file systems stop at 255 for the whole name.
    static func fileName(for attachment: PendingAttachment) -> String {
        fileName(name: attachment.name, mime: attachment.mime)
    }

    static func fileName(name rawName: String, mime: String) -> String {
        var name = rawName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "Attachment" }
        var ext = (name as NSString).pathExtension
        var base = (name as NSString).deletingPathExtension
        // An "extension" that long, with a space, or that no file type claims ("Report v1.2 final")
        // is part of the name, not a file type.
        if ext.utf8.count > 16 || ext.contains(" ") || UTType(filenameExtension: ext)?.isDynamic != false { base = name; ext = "" }
        if ext.isEmpty, let mimeExtension = UTType(mimeType: mime)?.preferredFilenameExtension { ext = mimeExtension }
        base = truncated(base, toBytes: 200)
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    /// The longest start of the text that fits in `limit` bytes of UTF-8, cut between characters.
    private static func truncated(_ text: String, toBytes limit: Int) -> String {
        var out = ""
        var used = 0
        for character in text {
            let size = String(character).utf8.count
            if used + size > limit { break }
            out.append(character)
            used += size
        }
        return out
    }

    private static func writeSync(_ attachment: PendingAttachment) -> URL? {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = folder.appendingPathComponent(fileName(for: attachment))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try attachment.data.write(to: file)
            return file
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
    }
}

enum ImageNormalizer {
    /// The long side in pixels and whether the picture has an alpha channel. Nil if ImageIO can't read it.
    static func info(_ data: Data) -> (pixel: CGFloat, hasAlpha: Bool)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        return (CGFloat(max(w, h)), (props[kCGImagePropertyHasAlpha] as? Bool) ?? false)
    }

    /// The picture decoded at most `maxPixel` on the long side, turned upright by its orientation tag.
    static func thumbnail(_ data: Data, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Whether every pixel is fully opaque, from one pass over the alpha bytes that stops at the first see-through one.
    /// False if the picture can't be drawn to check.
    static func isOpaque(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return true
        default: break
        }
        let width = image.width, height = image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = pixels.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for index in stride(from: 3, to: width * height * 4, by: 4) where bytes[index] != 255 { return false }
        return true
    }

    /// `quality` applies to lossy types (JPEG) only.
    static func encode(_ image: CGImage, as type: UTType, quality: Double = 1) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

enum PlatformImage {
    static func image(_ data: Data) -> Image? {
        #if os(macOS)
        guard let image = NSImage(data: data) else { return nil }
        return Image(nsImage: image)
        #else
        guard let image = UIImage(data: data) else { return nil }
        return Image(uiImage: image)
        #endif
    }
}

enum Clipboard {
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}
