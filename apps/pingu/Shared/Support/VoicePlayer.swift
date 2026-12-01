import AVFoundation
import Foundation
import Observation

/// Voice notes downloaded from the server, kept in the caches folder so a note plays instantly the second time.
enum VoiceCache {
    private static var folder: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PinguVoice", isDirectory: true)
    }

    private static func file(forRemote path: String) -> URL {
        let name = path.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return folder.appendingPathComponent(name.hasSuffix(".m4a") ? name : name + ".m4a")
    }

    static func existing(remote path: String) -> URL? {
        let url = file(forRemote: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Moves a file into the cache under the server path it is served from. Returns the cached copy.
    @discardableResult
    static func store(_ source: URL, remote path: String, move: Bool = true) -> URL? {
        let target = file(forRemote: path)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            if move {
                try FileManager.default.moveItem(at: source, to: target)
            } else {
                try FileManager.default.copyItem(at: source, to: target)
            }
            return target
        } catch {
            return nil
        }
    }

    /// Drops cached notes older than 30 days. Call once at launch.
    static func sweep() {
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            if modified < cutoff { try? FileManager.default.removeItem(at: entry) }
        }
    }
}

/// The one place voice notes play: only one note sounds at a time, across every thread and the composer's review.
@Observable
@MainActor
final class VoicePlayer {
    static let shared = VoicePlayer()

    /// The note that is playing or paused part-way; nil when nothing is loaded.
    private(set) var currentID: String?
    private(set) var isPlaying = false
    /// The note being downloaded before it plays.
    private(set) var loadingID: String?

    @ObservationIgnored private var player: AVAudioPlayer?
    /// The loaded player's delegate (a player holds its delegate weakly).
    @ObservationIgnored private var delegate: PlayerDelegate?
    @ObservationIgnored private var loadToken = 0

    private init() {
        #if os(iOS)
        // A call or another app taking the audio: pause where it is, so playing again carries on from there.
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) == .began
            guard began else { return }
            Task { @MainActor in
                self?.player?.pause()
                self?.isPlaying = false
            }
        }
        #endif
    }

    /// A note's id changed (a message just sent went from its local id to the server's) while it was loading or playing.
    func rekey(from old: String, to new: String) {
        if currentID == old { currentID = new }
        if loadingID == old { loadingID = new }
    }

    func isPlaying(_ id: String) -> Bool { currentID == id && isPlaying }
    func isLoading(_ id: String) -> Bool { loadingID == id }

    /// Where the note is, in seconds. Read it from a `TimelineView` for a smooth progress bar.
    func time(for id: String) -> TimeInterval {
        currentID == id ? (player?.currentTime ?? 0) : 0
    }

    func duration(for id: String) -> TimeInterval? {
        currentID == id ? player?.duration : nil
    }

    /// Plays, pauses or resumes the note. `file` fetches its audio when it isn't the one loaded.
    func toggle(id: String, file: @escaping () async -> URL?) {
        if currentID == id, let player {
            if isPlaying {
                player.pause()
                isPlaying = false
            } else {
                resumePlaying(player)
            }
            return
        }
        load(id: id, file: file, seek: nil)
    }

    /// Jumps to a point in the note (0...1 of its length). A note that isn't loaded is loaded and starts from there.
    func seek(id: String, fraction: Double, file: @escaping () async -> URL?) {
        let fraction = min(max(fraction, 0), 1)
        if currentID == id, let player {
            player.currentTime = fraction * player.duration
            return
        }
        load(id: id, file: file, seek: fraction)
    }

    func stop() {
        loadToken += 1
        player?.stop()
        player = nil
        currentID = nil
        loadingID = nil
        isPlaying = false
        #if os(iOS)
        VoiceAudioSession.deactivate()
        #endif
    }

    /// Stops playback if this note is the one sounding (a note that was thrown away, say).
    func stop(id: String) {
        if currentID == id || loadingID == id { stop() }
    }

    private func load(id: String, file: @escaping () async -> URL?, seek fraction: Double?) {
        stop()
        loadToken += 1
        let token = loadToken
        loadingID = id
        Task {
            let url = await file()
            guard token == loadToken else { return }
            loadingID = nil
            guard let url, let player = try? AVAudioPlayer(contentsOf: url) else { return }
            // The end is reported with this load's token: a note that ends just as another starts can't stop the new one.
            let delegate = PlayerDelegate { [weak self] in Task { @MainActor in self?.finished(token) } }
            player.delegate = delegate
            self.delegate = delegate
            player.prepareToPlay()
            if let fraction { player.currentTime = fraction * player.duration }
            self.player = player
            currentID = id
            resumePlaying(player)
        }
    }

    private func resumePlaying(_ player: AVAudioPlayer) {
        #if os(iOS)
        VoiceAudioSession.activateForPlayback()
        #endif
        isPlaying = player.play()
    }

    private func finished(_ token: Int) {
        guard token == loadToken else { return }
        player?.currentTime = 0
        player = nil
        currentID = nil
        isPlaying = false
        #if os(iOS)
        VoiceAudioSession.deactivate()
        #endif
    }
}

private final class PlayerDelegate: NSObject, AVAudioPlayerDelegate {
    private let onFinish: () -> Void

    init(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish()
    }
}
