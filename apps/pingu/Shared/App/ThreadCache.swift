import Foundation

/// What the app keeps between launches so the bot lists show at once, before the
/// server has answered: the thread list (not archived ones, no message bodies) and the bots.
/// Live data always replaces it, and nothing in it ever counts as news (no banners, no badge).
struct ThreadCacheSnapshot: Codable {
    static let currentVersion = 1
    /// Cache layout version; a file from another layout is ignored.
    var version = Self.currentVersion
    /// The server these threads came from (`ThreadCache.key`), so another server never shows them.
    var server: String
    var savedAt: Date
    var bots: [Bot]
    var threads: [ChatThread]
}

enum ThreadCache {
    /// Threads kept in the file, pinned and newest first. The server lists at most 200 anyway.
    static let maxThreads = 200

    /// One file for the app. Test copies use their own, so they never touch the installed app's.
    static var fileURL: URL? {
        #if DEBUG
        return folderFile("pingu-cache-test.json")
        #else
        return folderFile("pingu-cache.json")
        #endif
    }

    /// A file in the Pingu folder of Application Support, which is made if it isn't there yet.
    static func folderFile(_ name: String) -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        var folder = base.appendingPathComponent("Pingu", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // A cache is rebuilt from the server, so it needn't go into backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        return folder.appendingPathComponent(name)
    }

    /// The server URL in a form that survives trailing slashes and capitals in the host.
    static func key(_ server: String) -> String {
        var key = server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while key.hasSuffix("/") { key.removeLast() }
        return key
    }

    /// Dates go out as milliseconds, which `JSONDecoder.pingu` reads back.
    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    /// Reads the cache for `server`: nil when there is none, it is for another server, or it is unreadable.
    /// One small file, so it is quick enough to read while the app starts.
    static func load(server: String) -> ThreadCacheSnapshot? {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder.pingu.decode(ThreadCacheSnapshot.self, from: data),
              snapshot.version == ThreadCacheSnapshot.currentVersion,
              snapshot.server == key(server) else { return nil }
        return snapshot
    }

    /// Writes go through one serial queue so two saves never interleave.
    private static let queue = DispatchQueue(label: "\(PinguDefaults.bundleID).cache", qos: .utility)

    /// Encodes and writes off the main thread; `wait` blocks until it is on disk, for the moment
    /// the app goes to the background or quits.
    static func save(_ snapshot: ThreadCacheSnapshot, wait: Bool = false) {
        let work = {
            guard let url = fileURL, let data = try? encoder.encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }
}
