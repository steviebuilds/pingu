import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A decoded bot photo. A `CGImage` never changes once made, so sharing it between threads is safe.
struct AvatarBitmap: @unchecked Sendable {
    let image: CGImage

    /// Decodes at up to `maxPixels` on the long side, applying the EXIF orientation. Safe off the main actor.
    static func decode(_ data: Data, maxPixels: Int) -> AvatarBitmap? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return AvatarBitmap(image: image)
    }

    /// The bitmap as a file: PNG when it has transparency, otherwise a JPEG (a photo's PNG is several times larger).
    func encoded() -> Data? {
        let opaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let output = NSMutableData()
        let type = opaque ? UTType.jpeg : UTType.png
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        let properties: [CFString: Any] = opaque ? [kCGImageDestinationLossyCompressionQuality: 0.9] : [:]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}

/// Bot photos by bot and version: in memory, and on disk in Caches. A new version is a new key, so a stale
/// image is never shown for a new photo. Downloads go through the app's own API client.
final class BotAvatarCache: @unchecked Sendable {
    static let shared = BotAvatarCache()

    private final class Box { let bitmap: AvatarBitmap; init(_ bitmap: AvatarBitmap) { self.bitmap = bitmap } }

    /// Avatars show at most ~90 pt, so 256 px covers a 2x display with room to spare.
    private static let maxPixels = 256

    private let memory = NSCache<NSString, Box>()
    private let lock = NSLock()
    private var inflight: [String: Task<AvatarBitmap?, Never>] = [:]
    /// Keys with no file on disk. `cached` runs in view bodies, so a photo not downloaded yet must not mean a
    /// disk read on every frame. Cleared for a key when its file is written.
    private var notOnDisk: Set<String> = []
    /// When a server answered a key with no photo (404) or bytes that aren't an image: for a few minutes
    /// asking again would get the same answer, so the avatar views on screen don't each keep downloading it.
    /// A network failure isn't remembered, so a later try still works.
    private var notOnServer: [String: Date] = [:]
    private static let missLifetime: TimeInterval = 300

    private static func key(_ botID: String, _ version: String) -> String { "\(botID)@\(version)" }

    /// What is already decoded, or on disk (a small file), for the first frame of a view: no waiting and
    /// no placeholder flash, even right after a launch.
    func cached(botID: String, version: String) -> AvatarBitmap? {
        let key = Self.key(botID, version)
        if let hit = memory.object(forKey: key as NSString)?.bitmap { return hit }
        if lock.withLock({ notOnDisk.contains(key) }) { return nil }
        guard let file = Self.fileURL(botID: botID, version: version), let data = try? Data(contentsOf: file),
              let bitmap = AvatarBitmap.decode(data, maxPixels: Self.maxPixels) else {
            lock.withLock { _ = notOnDisk.insert(key) }
            return nil
        }
        insert(bitmap, botID: botID, version: version)
        return bitmap
    }

    func insert(_ bitmap: AvatarBitmap, botID: String, version: String) {
        memory.setObject(Box(bitmap), forKey: Self.key(botID, version) as NSString)
    }

    /// Memory, then disk, then the server. Concurrent calls for one key share a single download.
    func load(botID: String, version: String, api: APIClient) async -> AvatarBitmap? {
        if let hit = cached(botID: botID, version: version) { return hit }
        let key = Self.key(botID, version)
        let missed = lock.withLock { notOnServer[Self.serverKey(api, key)] }
        if let missed, Date().timeIntervalSince(missed) < Self.missLifetime { return nil }
        let task = lock.withLock {
            if let running = inflight[key] { return running }
            let started = Task.detached(priority: .userInitiated) { [self] in
                let bitmap = await fetch(botID: botID, version: version, api: api)
                lock.withLock { inflight[key] = nil }
                return bitmap
            }
            inflight[key] = started
            return started
        }
        return await task.value
    }

    private func fetch(botID: String, version: String, api: APIClient) async -> AvatarBitmap? {
        let file = Self.fileURL(botID: botID, version: version)
        #if DEBUG
        // Screenshots: `-PinguDebugBotOverride` can point a bot at a local image instead of the server.
        if let local = Self.debugFiles[botID], let data = try? Data(contentsOf: local),
           let bitmap = AvatarBitmap.decode(data, maxPixels: Self.maxPixels) {
            insert(bitmap, botID: botID, version: version)
            return bitmap
        }
        #endif
        let answer: Data?
        do {
            answer = try await api.botAvatar(botID, version: version)
        } catch {
            return nil
        }
        let key = Self.key(botID, version)
        guard let data = answer, let bitmap = AvatarBitmap.decode(data, maxPixels: Self.maxPixels) else {
            lock.withLock { notOnServer[Self.serverKey(api, key)] = Date() }
            return nil
        }
        insert(bitmap, botID: botID, version: version)
        // The decoded 256 px copy, not the server's bytes: smaller to keep and quicker to decode in a first frame.
        if let file, let small = bitmap.encoded() {
            removeOldFiles(botID: botID, keeping: file)
            if (try? small.write(to: file, options: .atomic)) != nil {
                lock.withLock { _ = notOnDisk.remove(key) }
            }
        }
        return bitmap
    }

    private static func serverKey(_ api: APIClient, _ key: String) -> String { "\(api.baseURL.absoluteString) \(key)" }

    // MARK: Disk

    private static let folder: URL? = {
        guard let base = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        // Test copies use their own folder, so they never touch the installed app's photos (Pingu Test shares its bundle id).
        #if DEBUG
        let folder = base.appendingPathComponent("BotAvatars-test", isDirectory: true)
        #else
        let folder = base.appendingPathComponent("BotAvatars", isDirectory: true)
        #endif
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    private static func fileName(botID: String, version: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let part = { (text: String) in text.addingPercentEncoding(withAllowedCharacters: safe) ?? "x" }
        return "\(filePrefix(botID))\(part(version)).img"
    }

    /// A bot's files all start with this. "@" can't appear in an encoded id, so one id is never a prefix of another's.
    private static func filePrefix(_ botID: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return (botID.addingPercentEncoding(withAllowedCharacters: safe) ?? "x") + "@"
    }

    private static func fileURL(botID: String, version: String) -> URL? {
        folder?.appendingPathComponent(fileName(botID: botID, version: version))
    }

    static func sweep() {
        guard let folder else { return }
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            if !url.lastPathComponent.contains("@") { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// A bot keeps one photo on disk: the others for it are older versions.
    private func removeOldFiles(botID: String, keeping file: URL) {
        guard let folder = Self.folder else { return }
        let prefix = Self.filePrefix(botID)
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            if url.lastPathComponent.hasPrefix(prefix), url != file { try? FileManager.default.removeItem(at: url) }
        }
    }

    #if DEBUG
    nonisolated(unsafe) static var debugFiles: [String: URL] = [:]
    #endif
}

/// A chosen photo, ready to upload: a centred square, 512 x 512.
struct PreparedAvatar: Sendable {
    let data: Data
    let mime: String
    /// What the sheet previews, and what the cache is seeded with after the upload.
    let bitmap: AvatarBitmap

    var upload: AvatarUpload { AvatarUpload(data: data.base64EncodedString(), mime: mime) }
}

enum AvatarPreparer {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    static let side = 512
    /// A PNG larger than this is sent as a JPEG instead; the server takes up to 1 MB.
    static let pngLimit = 900_000

    /// Crops to a centred square and resizes to 512 x 512, PNG (JPEG at quality 0.85 when the PNG is too big).
    /// Does the work on the calling thread; call it from a background task.
    static func prepare(_ data: Data) throws -> PreparedAvatar {
        guard let full = AvatarBitmap.decode(data, maxPixels: 2048)?.image else {
            throw Failure(errorDescription: "That file isn't an image Pingu can read.")
        }
        let shortSide = min(full.width, full.height)
        guard shortSide >= 16 else { throw Failure(errorDescription: "That image is too small. Use one at least 16 pixels across.") }
        let crop = CGRect(x: (full.width - shortSide) / 2, y: (full.height - shortSide) / 2, width: shortSide, height: shortSide)
        guard let square = full.cropping(to: crop) else { throw Failure(errorDescription: "Couldn't crop that image.") }

        guard let png = render(square, opaque: false), var bytes = encode(png, type: .png, quality: nil) else {
            throw Failure(errorDescription: "Couldn't prepare that image.")
        }
        var mime = "image/png"
        var final = png
        if bytes.count > pngLimit {
            guard let flat = render(square, opaque: true), let jpeg = encode(flat, type: .jpeg, quality: 0.85) else {
                throw Failure(errorDescription: "Couldn't prepare that image.")
            }
            bytes = jpeg
            mime = "image/jpeg"
            final = flat
        }
        guard bytes.count <= 1_000_000 else { throw Failure(errorDescription: "That image is too large to upload.") }
        return PreparedAvatar(data: bytes, mime: mime, bitmap: AvatarBitmap(image: final))
    }

    private static func render(_ image: CGImage, opaque: Bool) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: opaque ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        if opaque {
            context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            context.fill(rect)
        }
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        return context.makeImage()
    }

    private static func encode(_ image: CGImage, type: UTType, quality: Double?) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        var properties: [CFString: Any] = [:]
        if let quality { properties[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
