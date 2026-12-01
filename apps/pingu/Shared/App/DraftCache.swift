import CryptoKit
import Foundation

/// One unsent composer draft as written to disk.
struct SavedDraft: Codable, Equatable {
    var text: String
    /// When the text last changed, so drafts nobody has touched for a month can be dropped.
    var updatedAt: Date
}

/// The drafts of one server. Keys are `ComposerMode.draftKey`: "t:<threadID>" or "n:<botID>".
struct DraftSnapshot: Codable {
    static let currentVersion = 1
    /// File layout version; a file from another layout is ignored.
    var version = Self.currentVersion
    /// The server these drafts were written against (`ThreadCache.key`), so another server never shows them.
    var server: String
    var drafts: [String: SavedDraft]
}

/// Unsent composer text, kept between launches so a quit or a crash doesn't lose it. One small file per
/// server beside the thread cache, so going to another server and back keeps each one's drafts.
/// Attachments are not kept.
enum DraftCache {
    /// A draft nobody has touched for this long is dropped when the file is read.
    static let maxAge: TimeInterval = 30 * 24 * 3600

    /// File names start with this. Test copies use their own, so they never touch the installed app's.
    #if DEBUG
    private static let prefix = "pingu-test-drafts-"
    #else
    private static let prefix = "pingu-drafts-"
    #endif

    /// The file for `server`, named from a hash of its key, so any URL gives a safe file name.
    static func fileURL(server: String) -> URL? {
        fileURL(key: ThreadCache.key(server))
    }

    private static func fileURL(key: String) -> URL? {
        let hash = SHA256.hash(data: Data(key.utf8))
        let id = hash.prefix(8).map { String(format: "%02x", $0) }.joined()
        return ThreadCache.folderFile("\(prefix)\(id).json")
    }

    /// Dates go out as milliseconds, which `JSONDecoder.pingu` reads back.
    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    struct Loaded {
        var drafts: [String: SavedDraft] = [:]
        /// Drafts older than `maxAge` were left out; the file loses them at the next write.
        var dropped = false
        /// False when the file is there but couldn't be read (an iPhone not yet unlocked since it started).
        /// It mustn't be written over until a later read works.
        var readable = true
    }

    /// Reads the drafts saved for `server`: none when there is no file, or it is for another layout or server.
    static func load(server: String) -> Loaded {
        guard let url = fileURL(server: server), FileManager.default.fileExists(atPath: url.path) else { return Loaded() }
        guard let data = try? Data(contentsOf: url) else { return Loaded(readable: false) }
        guard let snapshot = try? JSONDecoder.pingu.decode(DraftSnapshot.self, from: data),
              snapshot.version == DraftSnapshot.currentVersion,
              snapshot.server == ThreadCache.key(server) else { return Loaded() }
        let oldest = Date().addingTimeInterval(-maxAge)
        let kept = snapshot.drafts.filter { $0.value.updatedAt >= oldest && !$0.value.text.isEmpty }
        return Loaded(drafts: kept, dropped: kept.count != snapshot.drafts.count)
    }

    /// Writes go through one serial queue so two saves never interleave.
    private static let queue = DispatchQueue(label: "\(PinguDefaults.bundleID).drafts", qos: .utility)

    /// Encodes and writes off the main thread; `wait` blocks until it is on disk, for the moment the
    /// app goes to the background or quits. With no drafts left the file is removed, so no old text stays behind.
    static func save(_ snapshot: DraftSnapshot, wait: Bool = false) {
        let work = {
            guard let url = fileURL(key: snapshot.server) else { return }
            if snapshot.drafts.isEmpty {
                try? FileManager.default.removeItem(at: url)
            } else if let data = try? encoder.encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
            #if DEBUG
            logWrite(snapshot)
            #endif
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    /// Returns once every write already queued is on disk, for the moment the app quits.
    static func flush() {
        queue.sync {}
    }

    /// Removes other servers' files that nothing has written to for `maxAge`, off the main thread.
    static func sweep(keeping server: String) {
        queue.async {
            guard let keep = fileURL(server: server) else { return }
            let oldest = Date().addingTimeInterval(-maxAge)
            let files = (try? FileManager.default.contentsOfDirectory(at: keep.deletingLastPathComponent(),
                                                                      includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for url in files where url.lastPathComponent.hasPrefix(prefix) && url.pathExtension == "json" && url.lastPathComponent != keep.lastPathComponent {
                if let changed = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, changed < oldest {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    #if DEBUG
    /// `-PinguDebugDraftLog <path>`: one line per write, with the thread it ran on, to show that
    /// writes are batched and off the main thread.
    private static func logWrite(_ snapshot: DraftSnapshot) {
        guard let path = UserDefaults.standard.string(forKey: "PinguDebugDraftLog"), !path.isEmpty else { return }
        let bytes = snapshot.drafts.values.reduce(0) { $0 + $1.text.utf8.count }
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
        let line = "\(stamp) write drafts=\(snapshot.drafts.count) textBytes=\(bytes) mainThread=\(Thread.isMainThread)\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? line.write(toFile: path, atomically: false, encoding: .utf8)
        }
    }
    #endif
}
