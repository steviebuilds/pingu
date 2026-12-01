import AppKit
import SwiftUI

/// The chevron's click target, wherever it is on the title-bar line: a small AppKit view added to the window's title-bar
/// container, so it sits above the toolbar and title bar. SwiftUI content drawn there can't be clicked (the title
/// bar takes the event first), and a double-click on the bare title bar zooms the window. This view consumes
/// every mouse event that lands on it: a click toggles the sidebar, a double-click toggles it once and no
/// more, and a drag goes nowhere (it can't move the window). The glyph itself is still drawn once, by
/// `SidebarChevronGlyph`; this view is invisible and follows it.
@MainActor
final class TitlebarChevron {
    static let shared = TitlebarChevron()
    static let size: CGFloat = 30

    private weak var window: NSWindow?
    private var hit: ChevronHitView?
    private var guardView: ChevronShieldView?
    private var guardWork: DispatchWorkItem?
    private var guardMonitor: Any?
    /// Where the glyph is and whether the target is wanted, as last said by SwiftUI, so the target can be put back
    /// when the window changes under it (full screen, resizing) without SwiftUI's say-so.
    private var lastCentre = CGPoint.zero
    private var lastActive = false
    private var windowObservers: [NSObjectProtocol] = []
    /// A press that began on the target or the shield is in progress (see `shouldYieldToDrag`).
    fileprivate var absorbingPress = false

    /// The container above the toolbar: the ancestor of the traffic lights that is the title-bar container.
    private func container(of window: NSWindow) -> NSView? {
        let close = window.standardWindowButton(.closeButton)
        var ancestor = close?.superview
        while let view = ancestor {
            if String(describing: type(of: view)) == "NSTitlebarContainerView" { return view }
            ancestor = view.superview
        }
        return close?.superview?.superview
    }

    /// Moves the live target under the glyph (centre in window points from the top-left), or takes it away (full screen).
    func update(window: NSWindow, centre: CGPoint, active: Bool) {
        lastCentre = centre
        lastActive = active
        track(window)
        apply()
    }

    /// Puts the target back where it belongs. The window's title bar changes without SwiftUI changing anything
    /// (entering and leaving full screen moves the container to another window and back, resizing changes its height).
    func resync() { apply() }

    /// The anchor's window went away. Only hide the target if it is still the one this window owns: a reopened window has
    /// already taken it over.
    func detach(_ gone: NSWindow?) {
        guard let gone, window === gone else { return }
        hideTarget()
    }

    private func track(_ window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        let names: [Notification.Name] = [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification, NSWindow.didResizeNotification]
        windowObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in
                MainActor.assumeIsolated {
                    // The title bar's metrics (traffic lights, height) are only readable outside full screen.
                    SidebarWidth.remeasure()
                    TitlebarChevron.shared.resync()
                }
            }
        }
    }

    private func hideTarget() {
        // Only when it was showing: in full screen the SwiftUI button owns the hover highlight.
        if let hit, !hit.isHidden {
            hit.isHidden = true
            setHovering(false)
        }
    }

    private func apply() {
        guard let window, lastActive, !window.styleMask.contains(.fullScreen), let parent = container(of: window) else {
            hideTarget()
            return
        }
        let view: ChevronHitView
        if let hit, hit.superview === parent { view = hit } else {
            hit?.removeFromSuperview()
            view = ChevronHitView()
            parent.addSubview(view, positioned: .above, relativeTo: nil)
            hit = view
        }
        // Stay on top of whatever the system adds to the container later.
        if let top = parent.subviews.last, top !== view, top !== guardView {
            parent.addSubview(view, positioned: .above, relativeTo: nil)
            if let guardView, guardView.superview === parent { parent.addSubview(guardView, positioned: .above, relativeTo: nil) }
        }
        view.isHidden = false
        view.refreshLabels()
        let frame = Self.frame(around: lastCentre, window: window, in: parent)
        if view.frame != frame { view.frame = frame }
        // The target flew under (or away from) a stationary pointer: no enter or exit event says so.
        setHovering(frame.contains(parent.convert(window.mouseLocationOutsideOfEventStream, from: nil)))
    }

    fileprivate func setHovering(_ hovering: Bool) {
        // Called from SwiftUI's update pass, where the state can't be changed.
        DispatchQueue.main.async {
            if SidebarChevronState.shared.hovering != hovering { SidebarChevronState.shared.hovering = hovering }
        }
    }

    /// Covers the chevron's spot for the length of a double-click, wherever the chevron flies to: the second click
    /// of a double-click would otherwise land on the bare title bar and zoom the window. A single click goes
    /// through it.
    func shield() {
        guard let window else { return }
        guard !window.styleMask.contains(.fullScreen), let parent = container(of: window) else {
            // Full screen has no title bar to zoom, but the second click still mustn't stop the animation half-way.
            absorbSecondClick()
            return
        }
        let centre = SidebarChevronGlyph.centre(SidebarMetrics.shared)
        guardView?.removeFromSuperview()
        let view = ChevronShieldView()
        view.frame = Self.frame(around: centre, window: window, in: parent).insetBy(dx: -6, dy: -6)
        view.autoresizingMask = [.minYMargin]
        parent.addSubview(view, positioned: .above, relativeTo: nil)
        guardView = view
        guardWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak view] in
            view?.removeFromSuperview()
            if self?.guardView === view { self?.guardView = nil }
        }
        guardWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval + 0.15, execute: work)
    }

    /// Marks the second click of a double-click as a chevron press for the length of a double-click.
    private func absorbSecondClick() {
        guardMonitor.map(NSEvent.removeMonitor)
        guardMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            let down = event.type == .leftMouseDown, double = event.clickCount >= 2
            MainActor.assumeIsolated {
                if down, double { self?.absorbingPress = true }
                if !down { self?.absorbingPress = false }
            }
            return event
        }
        guardWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.guardMonitor.map(NSEvent.removeMonitor)
            self.guardMonitor = nil
        }
        guardWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval + 0.15, execute: work)
    }

    /// Whether the toggle animation should give way to the user: the left button is down and the press did not begin on
    /// the chevron. A press on the chevron or its shield (the second click of a double-click) is not a drag of the
    /// divider, so the animation carries on through it.
    func shouldYieldToDrag() -> Bool {
        guard NSEvent.pressedMouseButtons & 1 != 0 else {
            absorbingPress = false
            return false
        }
        return !absorbingPress
    }

    private static func frame(around centre: CGPoint, window: NSWindow, in parent: NSView) -> NSRect {
        let base = NSRect(x: centre.x - size / 2, y: window.frame.height - centre.y - size / 2, width: size, height: size)
        return parent.convert(base, from: nil)
    }

    #if DEBUG
    var debugDescription: String {
        guard let window, let parent = container(of: window) else { return "none" }
        let chain = sequence(first: window.standardWindowButton(.closeButton)?.superview, next: { $0?.superview }).compactMap { $0 }.map { String(describing: type(of: $0)) }
        let hitInfo = hit.map { "\(NSStringFromRect($0.frame)) hidden=\($0.isHidden) last=\(parent.subviews.last === $0)" } ?? "none"
        return "parent=\(type(of: parent)) chain=\(chain.joined(separator: ">")) hit=\(hitInfo)"
    }
    #endif
}

/// The live target. Swallows everything: nothing it receives reaches the title bar.
private final class ChevronHitView: NSView {
    private var pressedOnce = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Keep its distance from the top of the container if the container's height changes.
        autoresizingMask = [.minYMargin]
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityEnabled(true)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        refreshLabels()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// The same answer `toggle()` acts on, so the label never disagrees with the click.
    func refreshLabels() {
        let narrow = SidebarMetrics.shared.isNarrow
        let help = narrow ? "Expand sidebar (⌃⌘S)" : "Collapse sidebar (⌃⌘S)"
        if toolTip != help { toolTip = help }
        let label = narrow ? "Expand Sidebar" : "Collapse Sidebar"
        if accessibilityLabel() != label { setAccessibilityLabel(label) }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseEntered(with event: NSEvent) { TitlebarChevron.shared.setHovering(true) }
    override func mouseExited(with event: NSEvent) { TitlebarChevron.shared.setHovering(false) }

    override func mouseDown(with event: NSEvent) {
        TitlebarChevron.shared.absorbingPress = true
        // The first click of a double-click toggles on release; the second is swallowed.
        pressedOnce = event.clickCount == 1
    }

    override func mouseDragged(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        defer {
            pressedOnce = false
            TitlebarChevron.shared.absorbingPress = false
        }
        guard pressedOnce, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        SidebarWidth.toggle(fromChevron: true)
    }

    override func accessibilityPerformPress() -> Bool {
        SidebarWidth.toggle()
        return true
    }
}

/// Sits where the chevron was clicked for a moment. It takes the second click of a double-click (and its drag) and
/// nothing else, so an intentional second press a beat later still reaches the chevron.
private final class ChevronShieldView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent,
              [.leftMouseDown, .leftMouseUp, .leftMouseDragged].contains(event.type), event.clickCount >= 2 else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) { TitlebarChevron.shared.absorbingPress = true }
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { TitlebarChevron.shared.absorbingPress = false }
}

/// Keeps the live target under the glyph. It is an empty view in the SwiftUI tree; the target itself lives in the
/// title bar.
struct TitlebarChevronHost: NSViewRepresentable {
    let centre: CGPoint
    let active: Bool

    final class Anchor: NSView {
        var centre = CGPoint.zero
        var active = false
        private weak var lastWindow: NSWindow?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            sync()
        }
        func sync() {
            if let window {
                lastWindow = window
                TitlebarChevron.shared.update(window: window, centre: centre, active: active)
            } else {
                TitlebarChevron.shared.detach(lastWindow)
            }
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        view.centre = centre
        view.active = active
        view.sync()
    }
}
