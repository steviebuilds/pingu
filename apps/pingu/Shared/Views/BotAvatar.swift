import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Each bot's colour, for the disc behind a server emoji or the 🐧 fallback.
struct BotStyle {
    let color: Color

    static func of(_ botID: String) -> BotStyle {
        switch botID {
        case "chief-of-staff": return BotStyle(color: Color(red: 0.36, green: 0.42, blue: 0.95))
        default:
            let palette: [Color] = [.blue, .teal, .mint, .orange, .pink, .purple, .indigo, .cyan]
            let index = abs(botID.unicodeScalars.reduce(0) { $0 &* 31 &+ Int($1.value) }) % palette.count
            return BotStyle(color: palette[index])
        }
    }
}

enum BotIcon {
    static let defaultEmoji = "🐧"
}

enum BrandAssets {
    static let hasMark = hasImage("PinguMark")

    private static func hasImage(_ name: String) -> Bool {
        #if os(macOS)
        NSImage(named: name) != nil
        #else
        UIImage(named: name) != nil
        #endif
    }
}

struct PinguMarkView: View {
    var size: CGFloat

    var body: some View {
        if BrandAssets.hasMark {
            Image("PinguMark")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            Text("🐧").font(.system(size: size * 0.8))
        }
    }
}

/// A bot's icon, read live from the store, so a change in Bot Settings shows everywhere at once.
struct BotAvatar: View {
    let botID: String
    var size: CGFloat = 28
    @Environment(AppStore.self) private var store
    /// The last photo shown for this bot. It stays up while a new version loads, so the icon never flashes.
    @State private var shown: ShownPhoto?

    /// A loaded photo and the bot it belongs to, so one bot's photo is never held up for another.
    private struct ShownPhoto {
        let botID: String
        let bitmap: AvatarBitmap
    }

    var body: some View {
        let bot = store.bot(botID)
        BotArtwork(botID: botID, emoji: bot?.emoji, image: image(for: bot), size: size)
            .task(id: "\(botID)@\(bot?.avatarVersion ?? "")") { await load(bot?.avatarVersion) }
    }

    private func image(for bot: Bot?) -> AvatarBitmap? {
        guard let version = bot?.avatarVersion else { return nil }
        // The cache also reads the disk, so a photo seen before shows in the first frame after a launch.
        if let hit = BotAvatarCache.shared.cached(botID: botID, version: version) { return hit }
        return shown?.botID == botID ? shown?.bitmap : nil
    }

    private func load(_ version: String?) async {
        guard let version else {
            shown = nil
            return
        }
        // A failed download is tried again a few times (the network may only just have come back).
        for attempt in 0..<4 {
            let bitmap = await store.loadAvatar(botID: botID, version: version)
            guard !Task.isCancelled else { return }
            if let bitmap {
                shown = ShownPhoto(botID: botID, bitmap: bitmap)
                return
            }
            guard attempt < 3, (try? await Task.sleep(for: .seconds(10 * (attempt + 1)))) != nil else { return }
        }
    }
}

/// The icon itself, from explicit values. `BotAvatar` fills them in from the store; Bot Settings uses
/// it to preview a choice that isn't saved yet.
struct BotArtwork: View {
    let botID: String
    var emoji: String?
    var image: AvatarBitmap?
    var size: CGFloat = 28

    var body: some View {
        if let image {
            tile(Image(decorative: image.image, scale: 1))
        } else if let emoji, !emoji.isEmpty, emoji != BotIcon.defaultEmoji {
            disc { Text(emoji).font(.system(size: size * 0.55)) }
        } else if BrandAssets.hasMark {
            tile(Image("PinguMark"))
        } else {
            disc { Text(BotIcon.defaultEmoji).font(.system(size: size * 0.55)) }
        }
    }

    // Photos, logos and the Pingu mark carry their own background, so they fill the circle with no
    // coloured disc; a hairline keeps a white tile's edge visible on a light background.
    private func tile(_ image: Image) -> some View {
        image
            .resizable()
            .interpolation(.high)
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: max(0.5, size / 48)))
            .accessibilityHidden(true)
    }

    private func disc(@ViewBuilder _ content: () -> some View) -> some View {
        let style = BotStyle.of(botID)
        return ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: [style.color.opacity(0.55), style.color.opacity(0.22)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Circle().strokeBorder(style.color.opacity(0.45), lineWidth: max(0.5, size / 40))
            content()
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// The running sign where there is no avatar to carry it (the Leads header on iPhone and iPad).
struct RunningDot: View {
    var body: some View {
        // The symbol only sizes the dot, so the header lays out as before; the dot and its glow pulse in Core
        // Animation (see `RunningPulse`).
        Image(systemName: "circle.fill")
            .font(.system(size: 7))
            .hidden()
            .overlay { RunningPulseDot(glow: true).aspectRatio(1, contentMode: .fit) }
            .accessibilityElement()
            .accessibilityLabel("Running")
    }
}

extension View {
    /// A green dot on the bottom-right edge of a round icon `size` points wide while its bot runs, like a presence
    /// badge. It takes no space, so nothing in the row moves when it comes and goes.
    func runningBadge(_ running: Bool, size: CGFloat) -> some View {
        modifier(RunningBadge(running: running, size: size))
    }
}

private struct RunningBadge: ViewModifier {
    let running: Bool
    let size: CGFloat

    func body(content: Content) -> some View {
        #if DEBUG
        RunningPulse.bodies += 1
        #endif
        let dot = RunningBadgeCut.dot(size)
        let centre = RunningBadgeCut.centre(size)
        return content
            // The icon is cut away round the dot, so whatever is behind it (the row's highlight, the sidebar's
            // glass) shows as the border, and the dot reads cleanly on any picture. A clip, so the icon is drawn
            // as before and keeps its identity when its bot starts or stops.
            .clipShape(RunningBadgeCut(cut: running), style: FillStyle(eoFill: true))
            .overlay(alignment: .topLeading) {
                if running {
                    RunningPulseDot(glow: false)
                        .frame(width: dot, height: dot)
                        .offset(x: centre - dot / 2, y: centre - dot / 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        // Comes and goes with the hole, not fading in an animated change (opening Leads).
                        .transition(.identity)
                }
            }
    }
}

/// Everything round the icon, less the hole for the dot when `cut` is set (filled even-odd).
private struct RunningBadgeCut: Shape {
    var cut: Bool

    // On a 32-point avatar: a 9.6-point dot in a 2-point cut, centred on the icon's circle 45° below its right side.
    nonisolated static func dot(_ size: CGFloat) -> CGFloat { size * 0.3 }
    nonisolated static func centre(_ size: CGFloat) -> CGFloat { size / 2 * (1 + 1 / 2.squareRoot()) }

    func path(in rect: CGRect) -> Path {
        // Wide of the icon, so nothing it draws is clipped but the hole.
        var path = Path(rect.insetBy(dx: -rect.width, dy: -rect.height))
        if cut {
            let size = rect.width
            let hole = Self.dot(size) + size / 8
            let centre = Self.centre(size)
            path.addEllipse(in: CGRect(x: rect.minX + centre - hole / 2, y: rect.minY + centre - hole / 2, width: hole, height: hole))
        }
        return path
    }
}

/// The green dot itself, a layer that pulses (`RunningPulse`) unless Reduce Motion is on.
private struct RunningPulseDot {
    /// A soft green glow round the dot, for the Leads header, where no cut in an icon frames it.
    var glow: Bool
    @Environment(\.accessibilityReduceMotion) var reduceMotion
}

#if os(macOS)
extension RunningPulseDot: NSViewRepresentable {
    func makeNSView(context: Context) -> RunningPulseView { RunningPulseView(glow: glow) }
    func updateNSView(_ view: RunningPulseView, context: Context) {
        #if DEBUG
        RunningPulse.updates += 1
        #endif
        view.pulsing = !reduceMotion
    }
}

private final class RunningPulseView: NSView {
    var pulsing = false {
        didSet { if pulsing != oldValue { updatePulse() } }
    }
    private let glow: Bool

    init(glow: Bool) {
        self.glow = glow
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // Clicks go to the row underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var wantsUpdateLayer: Bool { true }

    // Runs in the view's appearance, on first display and when light, dark or Increase Contrast changes.
    override func updateLayer() {
        layer?.backgroundColor = NSColor.systemGreen.cgColor
        if glow { layer?.shadowColor = NSColor.systemGreen.cgColor }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let layer { RunningPulse.shape(layer, glow: glow) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updatePulse()
    }

    private func updatePulse() {
        if let layer { RunningPulse.update(layer, on: pulsing && window != nil) }
    }
}
#else
extension RunningPulseDot: UIViewRepresentable {
    func makeUIView(context: Context) -> RunningPulseView { RunningPulseView(glow: glow) }
    func updateUIView(_ view: RunningPulseView, context: Context) {
        #if DEBUG
        RunningPulse.updates += 1
        #endif
        view.pulsing = !reduceMotion
    }
}

private final class RunningPulseView: UIView {
    var pulsing = false {
        didSet { if pulsing != oldValue { updatePulse() } }
    }
    private let glow: Bool

    init(glow: Bool) {
        self.glow = glow
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        // A dynamic colour, so UIKit follows light, dark and Increase Contrast itself.
        backgroundColor = .systemGreen
        guard glow else { return }
        // The glow's colour is a plain CGColor: resolve it again when the appearance changes.
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: RunningPulseView, _: UITraitCollection) in
            view.layer.shadowColor = UIColor.systemGreen.resolvedColor(with: view.traitCollection).cgColor
        }
        layer.shadowColor = UIColor.systemGreen.resolvedColor(with: traitCollection).cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        RunningPulse.shape(layer, glow: glow)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updatePulse()
    }

    private func updatePulse() {
        RunningPulse.update(layer, on: pulsing && window != nil)
    }
}
#endif

enum RunningPulse {
    /// One fade out and back in.
    static let period: CFTimeInterval = 1.8

    #if DEBUG
    /// How often `RunningBadge` and the dot's representable have been evaluated, for `pulsesample`: flat while dots pulse.
    static var bodies = 0
    static var updates = 0
    #endif

    /// Rounds the layer, and gives it its glow.
    static func shape(_ layer: CALayer, glow: Bool) {
        layer.cornerRadius = min(layer.bounds.width, layer.bounds.height) / 2
        guard glow else { return }
        layer.shadowOpacity = 0.7
        layer.shadowRadius = 3
        layer.shadowOffset = .zero
        // A given path, so the render server need not work the shadow out from the layer's contents each frame.
        layer.shadowPath = CGPath(ellipseIn: layer.bounds, transform: nil)
    }

    /// Starts the fade unless it is already going, or stops it (Reduce Motion, or the dot has left the window),
    /// leaving the dot at full strength.
    static func update(_ layer: CALayer, on: Bool) {
        guard on else {
            layer.removeAnimation(forKey: "pulse")
            return
        }
        guard layer.animation(forKey: "pulse") == nil else { return }
        // From full strength to 0.3 and back: clear on an 8-point dot, and slow enough to stay calm in the sidebar.
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0.3
        fade.duration = period / 2
        fade.autoreverses = true
        fade.repeatCount = .infinity
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // At 12 frames a second the fade moves at most about a sixth of its range between frames, which on a dot this
        // small reads as smooth; 12 divides 60 and 120, so the frames fall evenly on either kind of display.
        fade.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 12)
        // Kept when the app goes to the background, which otherwise strips running animations.
        fade.isRemovedOnCompletion = false
        // Whole periods back from now, so every dot on screen keeps the same beat.
        let now = CACurrentMediaTime()
        fade.beginTime = layer.convertTime(now - now.truncatingRemainder(dividingBy: period), from: nil)
        layer.add(fade, forKey: "pulse")
    }
}
