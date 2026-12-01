import AppKit
import QuartzCore
import SwiftUI

// The sounds in Resources/Sounds are CC0, taken from T3 Code (MIT):
//   capture-whoosh.mp3 from freesound.org 704258 "Folder_Whoosh.wav" by BaggoNotes
//   capture-click.mp3 from freesound.org 520684 "Contarex camera shutter.wav" by Tonik1105

/// The sound played when a capture is taken.
enum CaptureSound: String, CaseIterable, Identifiable {
    case off, whoosh, click

    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off"
        case .whoosh: "Whoosh"
        case .click: "Click"
        }
    }
    /// The file in the app bundle (an .mp3), nil for silence.
    var resource: String? {
        switch self {
        case .off: nil
        case .whoosh: "capture-whoosh"
        case .click: "capture-click"
        }
    }
}

/// The three settings that shape the feedback, with their defaults (a gentle sound, flash and flight, all on).
enum CaptureFeedbackSettings {
    static let soundKey = "captureSound"
    static let flashKey = "captureFlash"
    static let animationsKey = "captureAnimations"

    static var sound: CaptureSound {
        UserDefaults.standard.string(forKey: soundKey).flatMap(CaptureSound.init(rawValue:)) ?? .whoosh
    }
    static var flash: Bool { UserDefaults.standard.object(forKey: flashKey) as? Bool ?? true }
    static var animations: Bool { UserDefaults.standard.object(forKey: animationsKey) as? Bool ?? true }
}

@MainActor
final class CaptureFeedback {
    static let shared = CaptureFeedback()

    /// T3's curve for every layer of the flight.
    private static let ease = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
    /// How long to wait for the new thumbnail to appear in the composer before fading out in place.
    private static let destinationWait: TimeInterval = 2
    /// Nothing outlives this, whatever goes wrong.
    private static let safetyTimeout: TimeInterval = 6
    /// The card rests on the window at least this long before it sets off, so the cue is seen.
    private static let minimumHold: TimeInterval = 0.12
    private static let tileRadius: CGFloat = 8

    /// Multiplies every duration, so a screenshot can catch the flight mid-air (Debug builds only).
    private static var slowMo: Double {
        #if DEBUG
        let value = UserDefaults.standard.double(forKey: "PinguDebugCaptureSlowMo")
        return value > 0 ? value : 1
        #else
        return 1
        #endif
    }

    private struct CardLayers {
        let card: CALayer      // the shadow and the rounded white base
        let clip: CALayer      // rounds the picture's corners
        let picture: CALayer
        let flash: CALayer
    }

    private final class Session {
        let id: UUID
        let panel: NSPanel
        var layers: CardLayers?
        /// Set by `attachmentAdded`; the wait for the thumbnail is counted from then.
        var attachmentAddedAt: Date?
        var tasks: [Task<Void, Never>] = []
        init(id: UUID, panel: NSPanel) { self.id = id; self.panel = panel }
    }

    private struct WeakView { weak var view: NSView? }

    private var sounds: [CaptureSound: NSSound] = [:]
    private var session: Session?
    private var landingViews: [UUID: WeakView] = [:]
    /// Each thumbnail's frame in its window, from SwiftUI (`.global`, origin top left).
    private var landingFrames: [UUID: CGRect] = [:]

    // MARK: Sound

    func playSound() { play(CaptureFeedbackSettings.sound) }

    /// For the Settings picker.
    func preview(_ sound: CaptureSound) { play(sound) }

    private func play(_ choice: CaptureSound) {
        guard let name = choice.resource else { return }
        if sounds[choice] == nil {
            // Resources are flattened into the bundle, so there's no subdirectory to look in.
            guard let url = Bundle.main.url(forResource: name, withExtension: "mp3"),
                  let loaded = NSSound(contentsOf: url, byReference: false) else { return }
            sounds[choice] = loaded
        }
        guard let sound = sounds[choice] else { return }
        if sound.isPlaying { sound.stop() }
        _ = sound.play()
    }

    // MARK: Starting and stopping

    /// Starts the visual feedback for a capture (the sound is `playSound`, played when the chord
    /// is pressed): either the card (flash, flight to the thumbnail) or, with animations off or
    /// Reduce Motion on, a brief static flash. `sourceRect` is the captured window's (or display's)
    /// bounds in CGWindow coordinates: global, origin top left. The overlay covers that rectangle's
    /// screen only. Call `attachmentAdded` once the attachment is in the composer.
    func begin(sourceRect: CGRect, image: CGImage, attachmentID: UUID, cornerRadius: CGFloat = 12) {
        endSession()
        let flash = CaptureFeedbackSettings.flash
        let animate = CaptureFeedbackSettings.animations && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard animate || flash else { return }
        let slow = Self.slowMo
        let source = Self.cocoaRect(fromGlobal: sourceRect)
        let panel = Self.makePanel(covering: Self.screenFrame(containing: source))
        let session = Session(id: attachmentID, panel: panel)
        let local = Self.local(source, in: panel)

        if !animate {
            // Reduce Motion: no flight, just a quiet flash on the window.
            let veil = CALayer()
            veil.frame = local
            veil.backgroundColor = NSColor.white.cgColor
            veil.opacity = 0.08
            veil.cornerRadius = cornerRadius
            veil.cornerCurve = .continuous
            panel.contentView?.layer?.addSublayer(veil)
            panel.orderFrontRegardless()
            self.session = session
            session.tasks.append(Task {
                try? await Task.sleep(for: .seconds(0.06 * slow))
                if !Task.isCancelled, self.session === session { self.endSession() }
            })
            return
        }

        let layers = Self.makeCard(image: image, frame: local, cornerRadius: cornerRadius)
        session.layers = layers
        panel.contentView?.layer?.addSublayer(layers.card)
        if flash {
            let keyframes = CAKeyframeAnimation(keyPath: "opacity")
            keyframes.values = [0.08, 0.08, 0.02, 0].map { NSNumber(value: $0) }
            keyframes.keyTimes = [0, 0.38, 0.68, 1].map { NSNumber(value: $0) }
            keyframes.timingFunctions = [Self.ease, Self.ease, Self.ease]
            keyframes.duration = 0.3 * slow
            layers.flash.add(keyframes, forKey: "flash")
        }
        panel.orderFrontRegardless()
        self.session = session
        // The real thumbnail stays out of sight until the card lands on it.
        AppStore.shared.landingIDs.insert(attachmentID)
        let started = Date()
        session.tasks.append(Task { await self.run(session, source: source, slow: slow, started: started) })
        session.tasks.append(Task {
            try? await Task.sleep(for: .seconds(Self.safetyTimeout * slow))
            if !Task.isCancelled, self.session === session { self.endSession() }
        })
    }

    /// The attachment is in the composer, so its thumbnail will be on screen shortly.
    func attachmentAdded(_ id: UUID) {
        guard let session, session.id == id else { return }
        session.attachmentAddedAt = Date()
    }

    /// Takes any overlay down at once and gives the real thumbnail back. Call it before grabbing
    /// the screen, so the last capture's card can't be in the next picture. True if there was one.
    @discardableResult
    func cancel() -> Bool {
        let hadSession = session != nil
        endSession()
        return hadSession
    }

    /// Tears the overlay down at once and gives the real thumbnail back.
    private func endSession() {
        guard let session else { return }
        self.session = nil
        session.tasks.forEach { $0.cancel() }
        AppStore.shared.landingIDs.remove(session.id)
        session.panel.orderOut(nil)
        session.panel.close()
    }

    #if DEBUG
    /// Draws the overlay as it is this instant, mid-animation included, into a PNG at `path`, for
    /// when the screen is locked and window grabs come back blank. With no overlay it writes a
    /// note saying so at `path` + ".txt". Rendering the presentation layer shows the animated values.
    func debugRenderOverlay(to path: String) {
        guard let session, let view = session.panel.contentView, let root = view.layer else {
            try? "no session".write(toFile: path + ".txt", atomically: true, encoding: .utf8)
            return
        }
        let scale = session.panel.backingScaleFactor
        // The view's size, since a hosted root layer's own bounds may never have been set.
        let width = max(1, Int((view.bounds.width * scale).rounded()))
        let height = max(1, Int((view.bounds.height * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        // The context's origin is bottom left, like an unflipped layer's, so nothing needs flipping.
        context.scaleBy(x: scale, y: scale)
        (root.presentation() ?? root).render(in: context)
        // Each layer's in-flight geometry as well, since render(in:) may draw sublayers at their final values.
        if let layers = session.layers {
            func describe(_ layer: CALayer) -> [String: Any] {
                let shown = layer.presentation() ?? layer
                return ["frame": NSStringFromRect(shown.frame), "radius": shown.cornerRadius, "opacity": shown.opacity, "shadow": shown.shadowOpacity]
            }
            let info: [String: Any] = ["panel": NSStringFromRect(session.panel.frame), "card": describe(layers.card), "clip": describe(layers.clip),
                                       "picture": describe(layers.picture), "flash": describe(layers.flash),
                                       "target": landingRect(for: session.id).map(NSStringFromRect) ?? "none"]
            if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: path + ".json"))
            }
        }
        guard let image = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }
    #endif

    // MARK: The flight

    private func run(_ session: Session, source: CGRect, slow: Double, started: Date) async {
        // Wait for the thumbnail to be on screen and to have stopped moving (Pingu may be coming
        // forward or un-minimising), for two seconds at the most once the attachment is added.
        var previous: CGRect?
        var destination: CGRect?
        while !Task.isCancelled {
            if let added = session.attachmentAddedAt {
                if let rect = landingRect(for: session.id) {
                    if previous == rect { destination = rect; break }
                    previous = rect
                } else {
                    previous = nil
                }
                if Date().timeIntervalSince(added) > Self.destinationWait { break }
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        guard !Task.isCancelled, self.session === session, let layers = session.layers else { return }
        let hold = Self.minimumHold * slow - Date().timeIntervalSince(started)
        if hold > 0 {
            try? await Task.sleep(for: .seconds(hold))
            guard !Task.isCancelled, self.session === session else { return }
        }

        // The overlay covers the source window's screen only, so a thumbnail on another screen
        // can't be flown to (displays with separate Spaces) any more than one that never showed.
        guard let destination, session.panel.frame.contains(CGPoint(x: destination.midX, y: destination.midY)) else {
            // The thumbnail never showed (Pingu hidden, on another screen, or the picture didn't fit): fade out where it is.
            AppStore.shared.landingIDs.remove(session.id)
            let fade = Self.basic("opacity", from: NSNumber(value: 1.0), to: NSNumber(value: 0.0), duration: 0.2 * slow)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layers.card.opacity = 0
            CATransaction.commit()
            layers.card.add(fade, forKey: "fade")
            try? await Task.sleep(for: .seconds(0.23 * slow))
            if !Task.isCancelled, self.session === session { endSession() }
            return
        }

        let distance = hypot(source.midX - destination.midX, source.midY - destination.midY)
        let duration = (0.68 - 0.4 * exp(-distance / 2000)) * slow
        fly(session, layers: layers, to: destination, duration: duration)
        try? await Task.sleep(for: .seconds(duration + 0.03))
        guard !Task.isCancelled, self.session === session else { return }
        // The composer can shift while the card is in the air (its text grows as the note goes in):
        // a short hop puts the card where the thumbnail is now.
        if let moved = landingRect(for: session.id), hypot(moved.midX - destination.midX, moved.midY - destination.midY) > 1,
           session.panel.frame.contains(moved) {
            let hop = 0.12 * slow
            fly(session, layers: layers, to: moved, duration: hop)
            try? await Task.sleep(for: .seconds(hop + 0.02))
            guard !Task.isCancelled, self.session === session else { return }
        }
        // The real thumbnail goes back under the card, and the card leaves once SwiftUI has drawn it.
        AppStore.shared.landingIDs.remove(session.id)
        try? await Task.sleep(for: .milliseconds(60))
        if !Task.isCancelled, self.session === session { endSession() }
    }

    /// Moves the card from where it is to `destination` (global Cocoa coordinates, on the overlay's
    /// screen), the picture staying aspect-filled as the card's shape changes, the corners rounding
    /// to the tile's and the shadow fading out.
    private func fly(_ session: Session, layers: CardLayers, to destination: CGRect, duration: TimeInterval) {
        let panel = session.panel
        let target = Self.local(destination, in: panel)
        let centre = CGPoint(x: target.midX, y: target.midY)
        let middle = CGPoint(x: target.width / 2, y: target.height / 2)

        morph(layers.card, size: target.size, position: centre, duration: duration)
        for layer in [layers.clip, layers.picture, layers.flash] {
            morph(layer, size: target.size, position: middle, duration: duration)
        }
        for layer in [layers.card, layers.clip] {
            let from = NSNumber(value: Double(layer.cornerRadius))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.cornerRadius = Self.tileRadius
            CATransaction.commit()
            layer.add(Self.basic("cornerRadius", from: from, to: NSNumber(value: Double(Self.tileRadius)), duration: duration), forKey: "radius")
        }
        let shadowFrom = NSNumber(value: layers.card.shadowOpacity)
        let pathFrom = layers.card.shadowPath
        let pathTo = Self.shadowPath(size: target.size, radius: Self.tileRadius)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layers.card.shadowOpacity = 0
        layers.card.shadowPath = pathTo
        CATransaction.commit()
        layers.card.add(Self.basic("shadowOpacity", from: shadowFrom, to: NSNumber(value: Float(0)), duration: duration), forKey: "shadow")
        // An explicit path spares Core Animation working the shadow out from the picture's alpha every frame.
        if let pathFrom {
            layers.card.add(Self.basic("shadowPath", from: pathFrom, to: pathTo, duration: duration), forKey: "shadowPath")
        }
    }

    /// Sets the layer's final size and position and animates there from the current ones.
    private func morph(_ layer: CALayer, size: CGSize, position: CGPoint, duration: TimeInterval) {
        let fromSize = layer.bounds.size
        let fromPosition = layer.position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.bounds = CGRect(origin: .zero, size: size)
        layer.position = position
        CATransaction.commit()
        layer.add(Self.basic("bounds.size", from: NSValue(size: fromSize), to: NSValue(size: size), duration: duration), forKey: "size")
        layer.add(Self.basic("position", from: NSValue(point: fromPosition), to: NSValue(point: position), duration: duration), forKey: "position")
    }

    private static func basic(_ keyPath: String, from: Any, to: Any, duration: TimeInterval) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = ease
        return animation
    }

    // MARK: Layers and the overlay window

    private static func makeCard(image: CGImage, frame: CGRect, cornerRadius: CGFloat) -> CardLayers {
        let size = frame.size
        let card = CALayer()
        card.bounds = CGRect(origin: .zero, size: size)
        card.position = CGPoint(x: frame.midX, y: frame.midY)
        card.cornerRadius = cornerRadius
        card.cornerCurve = .continuous
        card.backgroundColor = NSColor.white.cgColor
        // T3's 0 24px 70px rgba(0,0,0,.24); Core Animation's radius is half a CSS blur, and y points up.
        card.shadowColor = NSColor.black.cgColor
        card.shadowOpacity = 0.24
        card.shadowRadius = 35
        card.shadowOffset = CGSize(width: 0, height: -24)
        card.shadowPath = shadowPath(size: size, radius: cornerRadius)

        func child() -> CALayer {
            let layer = CALayer()
            layer.bounds = CGRect(origin: .zero, size: size)
            layer.position = CGPoint(x: size.width / 2, y: size.height / 2)
            return layer
        }
        let clip = child()
        clip.cornerRadius = cornerRadius
        clip.cornerCurve = .continuous
        clip.masksToBounds = true
        let picture = child()
        picture.contents = image
        picture.contentsGravity = .resizeAspectFill
        picture.minificationFilter = .trilinear
        let flash = child()
        flash.backgroundColor = NSColor.white.cgColor
        flash.opacity = 0
        clip.addSublayer(picture)
        clip.addSublayer(flash)
        card.addSublayer(clip)
        return CardLayers(card: card, clip: clip, picture: picture, flash: flash)
    }

    /// The card's outline for its shadow. A radius of at least 1 keeps every path the same shape
    /// (a square-cornered one has fewer elements), so the flight can animate from one to the next.
    private static func shadowPath(size: CGSize, radius: CGFloat) -> CGPath {
        let r = min(max(radius, 1), size.width / 2, size.height / 2)
        return CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: r, cornerHeight: r, transform: nil)
    }

    /// A transparent, click-through window above everything, that never takes focus.
    private static func makePanel(covering frame: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // Layer-hosting: the layer is set before wantsLayer, so AppKit leaves our layers alone.
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.layer = CALayer()
        view.wantsLayer = true
        panel.contentView = view
        panel.setFrame(frame, display: false)
        return panel
    }

    /// CGWindow rectangles have their origin at the top left of the main display and y pointing
    /// down; AppKit's have it at the bottom left, y pointing up.
    private static func cocoaRect(fromGlobal rect: CGRect) -> CGRect {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The frame of the screen the rectangle (global Cocoa coordinates) overlaps most.
    private static func screenFrame(containing rect: CGRect) -> CGRect {
        func overlap(_ screen: NSScreen) -> CGFloat {
            let shared = screen.frame.intersection(rect)
            return shared.isNull ? 0 : shared.width * shared.height
        }
        let best = NSScreen.screens.max { overlap($0) < overlap($1) }
        return (best ?? NSScreen.main ?? NSScreen.screens.first)?.frame ?? rect
    }

    private static func local(_ rect: CGRect, in panel: NSPanel) -> CGRect {
        rect.offsetBy(dx: -panel.frame.origin.x, dy: -panel.frame.origin.y)
    }

    // MARK: Where the thumbnail is

    /// Called by the composer's thumbnail views (see `CaptureLandingReporter`).
    func registerLanding(_ view: NSView, for id: UUID) {
        // Forget thumbnails whose view has gone. (A frame may arrive before its view, so only those go.)
        for (gone, _) in landingViews.filter({ $0.value.view == nil }) {
            landingViews[gone] = nil
            landingFrames[gone] = nil
        }
        landingViews[id] = WeakView(view: view)
    }

    /// Called by the composer's thumbnails as they move. The reporter view only says which window
    /// they're in: inside a button in a scroll view its own frame isn't the thumbnail's.
    func reportLanding(frame: CGRect, for id: UUID) {
        landingFrames[id] = frame
    }

    /// The visible part of the thumbnail in global Cocoa screen coordinates, if it's on screen right now.
    private func landingRect(for id: UUID) -> CGRect? {
        guard let view = landingViews[id]?.view, let window = view.window, window.isVisible, window.isOnActiveSpace,
              !window.isMiniaturized, !view.isHiddenOrHasHiddenAncestor else { return nil }
        guard let frame = landingFrames[id], frame.width > 0, frame.height > 0, let host = window.contentView else { return nil }
        // SwiftUI's window coordinates have their origin at the top left; an unflipped content view's at the bottom left.
        let inHost = host.isFlipped ? frame : CGRect(x: frame.minX, y: host.bounds.height - frame.maxY, width: frame.width, height: frame.height)
        let rect = window.convertToScreen(host.convert(inHost, to: nil))
        // A chip scrolled out of its row (or the window) has nowhere to land.
        guard window.frame.intersects(rect) else { return nil }
        return rect
    }
}

/// Sits behind a composer thumbnail and tells `CaptureFeedback` where it is, so a capture can land on it.
struct CaptureLandingReporter: NSViewRepresentable {
    let attachmentID: UUID

    func makeNSView(context: Context) -> CaptureLandingView {
        let view = CaptureLandingView()
        view.attachmentID = attachmentID
        return view
    }

    func updateNSView(_ view: CaptureLandingView, context: Context) {
        view.attachmentID = attachmentID
    }
}

final class CaptureLandingView: NSView {
    var attachmentID: UUID? { didSet { register() } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        register()
    }

    /// Never takes clicks from the thumbnail.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func register() {
        guard let attachmentID, window != nil else { return }
        CaptureFeedback.shared.registerLanding(self, for: attachmentID)
    }
}
