import CryptoKit
import Foundation

struct CachedPage: Codable {
    var threadID: String
    var hasOlder: Bool
    var messages: [ChatMessage]
}

struct PageSnapshot: Codable {
    static let currentVersion = 1
    var version = Self.currentVersion
    var server: String
    var pages: [CachedPage]
}

enum MessagePageCache {
    static let maxThreads = 20
    static let maxCounted = AppStore.pageSize
    static let maxRows = 200
    static let maxTextBytes = 120_000

    #if DEBUG
    private static let prefix = "pingu-test-pages-"
    #else
    private static let prefix = "pingu-pages-"
    #endif

    static func fileURL(server: String) -> URL? {
        let hash = SHA256.hash(data: Data(ThreadCache.key(server).utf8))
        let id = hash.prefix(8).map { String(format: "%02x", $0) }.joined()
        return ThreadCache.folderFile("\(prefix)\(id).json")
    }

    static func page(threadID: String, items: [ChatMessage], hasOlder: Bool) -> CachedPage {
        let kept = items.filter { !$0.isPending }
        var start = kept.count
        var counted = 0
        var bytes = 0
        while start > 0 {
            let message = kept[start - 1]
            let isCounted = message.role != .activity
            if isCounted, counted == maxCounted { break }
            if start < kept.count, kept.count - start >= maxRows || bytes + message.text.utf8.count > maxTextBytes { break }
            start -= 1
            bytes += message.text.utf8.count
            if isCounted { counted += 1 }
        }
        return CachedPage(threadID: threadID, hasOlder: hasOlder || start > 0, messages: Array(kept[start...]))
    }

    static func load(server: String) -> [CachedPage] {
        guard let url = fileURL(server: server), let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder.pingu.decode(PageSnapshot.self, from: data),
              snapshot.version == PageSnapshot.currentVersion,
              snapshot.server == ThreadCache.key(server) else { return [] }
        return Array(snapshot.pages.prefix(maxThreads))
    }

    private static let queue = DispatchQueue(label: "\(PinguDefaults.bundleID).pages", qos: .utility)

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    static func save(_ snapshot: PageSnapshot, wait: Bool = false) {
        let work = {
            guard let url = fileURL(server: snapshot.server) else { return }
            if snapshot.pages.isEmpty {
                try? FileManager.default.removeItem(at: url)
            } else if let data = try? encoder.encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    static func loadInBackground(server: String, then done: @escaping @MainActor @Sendable ([CachedPage]) -> Void) {
        queue.async {
            let pages = load(server: server)
            Task { @MainActor in done(pages) }
        }
    }
}
