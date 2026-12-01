#if DEBUG
import Foundation

/// Test-only, Debug builds only: with `-PinguDebugLog YES`, appends one JSON line per event to
/// `pingu-debug.jsonl` (the app's Documents on iOS, the temporary folder on the Mac), so a check can
/// prove what happened at runtime (which column the iPhone showed, when a chat appeared or went away).
enum DebugLog {
    static let enabled = UserDefaults.standard.bool(forKey: "PinguDebugLog")
    private static let start = Date()

    static var url: URL? {
        #if os(iOS)
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("pingu-debug.jsonl")
        #else
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pingu-debug.jsonl")
        #endif
    }

    static func note(_ event: String, _ fields: [String: Any] = [:]) {
        guard enabled, let url else { return }
        var entry = fields
        entry["event"] = event
        entry["t"] = (Date().timeIntervalSince(start) * 10).rounded() / 10
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        let line = data + Data("\n".utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        } else {
            try? line.write(to: url)
        }
    }
}
#endif
