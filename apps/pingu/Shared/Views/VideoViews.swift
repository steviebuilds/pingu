import AVFoundation
import AVKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct VideoPoster: View {
    var image: Image?
    var duration: Double?
    var compact = false

    init(image: Image?, duration: Double?, compact: Bool = false) {
        self.image = image
        self.duration = duration
        self.compact = compact
    }

    init(poster: Data?, duration: Double?, compact: Bool = false) {
        self.init(image: poster.flatMap { PlatformImage.image($0) }, duration: duration, compact: compact)
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let image {
                image
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Rectangle()
                    .fill(Color(white: 0.16))
                    .overlay {
                        Image(systemName: "film")
                            .font(compact ? .body : .title2)
                            .foregroundStyle(.white.opacity(0.55))
                    }
            }
            if let duration, duration > 0 {
                Text(duration.videoDuration)
                    .font((compact ? Font.caption2 : Font.caption).weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, compact ? 4 : 6)
                    .padding(.vertical, compact ? 1 : 2)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(compact ? 4 : 7)
            }
        }
        .clipped()
    }
}

struct UploadBar: View {
    let progress: UploadProgress
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ProgressView(value: min(1, max(0, progress.fraction)))
                .progressViewStyle(.linear)
                .tint(progress.compressing ? Color.secondary : Color.brand)
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel upload")
        }
        .padding(.vertical, 2)
    }
}

struct SentVideoTile: View {
    let message: ChatMessage
    let ref: MessageAttachmentRef
    @Environment(AppStore.self) private var store
    @State private var poster: CGImage?

    static let height: CGFloat = 160

    private var progress: UploadProgress? { store.uploadProgress[message.id] }

    private var aspect: CGFloat {
        guard let width = ref.video?.width, let height = ref.video?.height, width > 0, height > 0 else { return 16 / 9 }
        return min(16 / 9, max(9 / 16, CGFloat(width) / CGFloat(height)))
    }

    private var posterKey: String {
        [ref.video?.posterUrl, ref.url, ref.localFile?.path].compactMap { $0 }.joined(separator: "|")
    }

    var body: some View {
        ZStack {
            Button(action: play) {
                ZStack {
                    VideoPoster(image: poster.map { Image(decorative: $0, scale: 1) }, duration: ref.video?.durationSec)
                    if progress == nil {
                        Image(systemName: "play.fill")
                            .font(.title2)
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                            .background(.black.opacity(0.45), in: Circle())
                            .opacity(message.isPending ? 0.6 : 1)
                    }
                }
                .frame(width: Self.height * aspect, height: Self.height)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.5))
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play \(ref.name)")
            .accessibilityHidden(progress != nil)

            if let progress {
                Button { store.cancelUpload(message.id) } label: {
                    ZStack {
                        Circle()
                            .stroke(.white.opacity(0.3), lineWidth: 3)
                        Circle()
                            .trim(from: 0, to: max(0.02, min(1, progress.fraction)))
                            .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.linear(duration: 0.2), value: progress.fraction)
                        Image(systemName: "xmark")
                            .font(.callout.weight(.bold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 40, height: 40)
                    .padding(6)
                    .background(.black.opacity(0.45), in: Circle())
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel upload of \(ref.name)")
            }
        }
        .task(id: posterKey) { await loadPoster() }
    }

    private func play() {
        guard progress == nil, let url = playURL else { return }
        VideoPresenter.play(url, title: ref.name)
    }

    private var playURL: URL? {
        if let local = ref.localFile, FileManager.default.fileExists(atPath: local.path) { return local }
        return store.attachmentURL(ref, threadID: message.threadId)
    }

    private func loadPoster() async {
        if let path = ref.video?.posterUrl, !path.isEmpty {
            let url = path.hasPrefix("http") ? URL(string: path) : store.api.url(path)
            if let url {
                if let cached = ChatImageLoader.shared.cached(url) {
                    poster = cached.cgImage
                    return
                }
                if let loaded = await ChatImageLoader.shared.load(url) {
                    if !Task.isCancelled { poster = loaded.cgImage }
                    return
                }
            }
        }
        if poster != nil { return }
        guard let source = playURL else { return }
        let frame = await VideoImport.frameImage(AVURLAsset(url: source), at: ref.video?.durationSec ?? 0, maxPixel: 640)
        if !Task.isCancelled, let frame { poster = frame }
    }
}

@MainActor
enum VideoPresenter {
    static func play(_ url: URL, title: String) {
        VideoLog.note("video.play", ["url": url.isFileURL ? "file" : url.absoluteString])
        let player = AVPlayer(url: url)
        watch(player)
        #if os(iOS)
        VoiceAudioSession.activateForPlayback()
        let controller = AVPlayerViewController()
        controller.player = player
        guard let presenter = topController() else { return }
        presenter.present(controller, animated: true) { player.play() }
        #else
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = title
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.center()
        windows.insert(window)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let closing = note.object as? NSWindow else { return }
                (closing.contentView as? AVPlayerView)?.player?.pause()
                windows.remove(closing)
            }
        }
        window.makeKeyAndOrderFront(nil)
        player.play()
        #endif
    }

    private static var observations: [NSKeyValueObservation] = []

    private static func watch(_ player: AVPlayer) {
        observations.removeAll()
        guard let item = player.currentItem else { return }
        observations.append(item.observe(\.status, options: [.new]) { item, _ in
            let state = switch item.status {
            case .readyToPlay: "ready"
            case .failed: "failed"
            default: "unknown"
            }
            VideoLog.note("video.status", ["status": state, "error": item.error.map { "\($0)" } ?? ""])
        })
    }

    #if os(iOS)
    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
    #else
    private static var windows: Set<NSWindow> = []

    static var openWindows: [NSWindow] { Array(windows) }
    #endif
}
