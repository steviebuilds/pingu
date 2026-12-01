import AppKit
import SwiftUI

/// What the sidebar learns from the window: where the traffic lights end (its minimum width),
/// how tall the title bar is, and whether it is currently narrow.
@Observable
@MainActor
final class SidebarMetrics {
    static let shared = SidebarMetrics()
    /// Used until the window buttons can be measured.
    static let fallbackMinWidth: CGFloat = 88
    private static let padding: CGFloat = 16

    /// Just wide enough for the three window buttons plus padding.
    private(set) var minWidth = fallbackMinWidth
    /// Height of the title bar; the sidebar's own content starts below it.
    private(set) var titlebarHeight: CGFloat = 52
    /// Distance from the window's top edge to the middle of the traffic lights: the title-bar line the chevron sits on.
    private(set) var lineY: CGFloat = 26
    /// Which way the chevron and ⌃⌘S will go. Stored apart from the width, so views only re-read it
    /// when the side changes, and fed the animation's target while the divider is moving.
    private(set) var isNarrow = SidebarWidth.launchWidth < SidebarLayout.breakpoint
    /// The sidebar's live width, so the chevron (drawn above both columns) can follow its edge.
    private(set) var width: CGFloat = SidebarWidth.launchWidth
    /// How far the chevron has flown from the sidebar (0) to the thread list's toolbar (1). Stored on its own, not
    /// derived from the width, so it rests exactly at an end (over its live click target) wherever the sidebar is
    /// left, and a drag within one side redraws nothing that depends on it. The toggle animation drives it with
    /// its own progress; a drag across the breakpoint glides it.
    private(set) var collapse: CGFloat = SidebarWidth.launchWidth < SidebarLayout.breakpoint ? 1 : 0
    @ObservationIgnored private var driven = false
    @ObservationIgnored private var glideTimer: Timer?
    /// In full screen the toolbar (and with it the thread list's title) is hidden until the menu bar is revealed, so
    /// the chevron has no toolbar slot to fly to and stays in the sidebar.
    private(set) var isFullScreen = false

    /// How far the chevron is from the sidebar, for everything that places or hides it: `collapse`, except in full screen.
    var flight: CGFloat { isFullScreen ? 0 : collapse }

    init() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isFullScreen = true }
        }
        center.addObserver(forName: NSWindow.willExitFullScreenNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isFullScreen = false }
        }
    }

    /// Set from the split view as the divider moves.
    func track(width live: CGFloat) {
        if live != width { width = live }
    }

    func setWidth(_ width: CGFloat) {
        let narrow = width < SidebarLayout.breakpoint
        guard narrow != isNarrow else { return }
        isNarrow = narrow
        Self.syncMenuTitle()
        if !driven { glide(to: narrow ? 1 : 0) }
    }

    /// The toggle animation is about to move the divider and will set `collapse` itself.
    func beginDrive() {
        driven = true
        glideTimer?.invalidate()
    }

    /// The toggle animation is moving the divider: `collapse` follows its eased progress from `start` to the end.
    func drive(from start: CGFloat, progress: CGFloat) {
        let end: CGFloat = isNarrow ? 1 : 0
        setCollapse(start + (end - start) * progress)
    }

    /// The animation is over (or was handed to the user's drag): settle on the end the width is heading for.
    func endDrive() {
        driven = false
        glide(to: isNarrow ? 1 : 0)
    }

    /// No animation (Reduce Motion): straight to the rest position.
    func snapCollapse() {
        driven = false
        glideTimer?.invalidate()
        setCollapse(isNarrow ? 1 : 0)
    }

    private func setCollapse(_ value: CGFloat) {
        if value != collapse { collapse = value }
    }

    private func glide(to target: CGFloat, duration: TimeInterval = 0.2) {
        glideTimer?.invalidate()
        let start = collapse
        guard start != target else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return setCollapse(target) }
        let began = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                let t = min(1, (CACurrentMediaTime() - began) / duration)
                self.setCollapse(start + (target - start) * (1 - pow(1 - t, 3)))
                if t >= 1 { timer.invalidate() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        glideTimer = timer
    }

    /// SwiftUI only refreshes a menu item's title when the menu is next built, so set it here too.
    private static func syncMenuTitle() {
        let menu = NSApp.mainMenu?.items.first { $0.title == "View" }?.submenu
        let item = menu?.items.first { $0.keyEquivalent == "s" && $0.keyEquivalentModifierMask == [.command, .control] }
        item?.title = shared.isNarrow ? "Expand Sidebar" : "Collapse Sidebar"
    }

    /// Reads the real button positions. Skipped in full screen, where the buttons leave the window.
    func measure(window: NSWindow?, sidebar: NSView) {
        // The notifications may not fire for a window restored straight into full screen, so read the real state too.
        if let window, window.styleMask.contains(.fullScreen) != isFullScreen { isFullScreen.toggle() }
        guard let window, !window.styleMask.contains(.fullScreen),
              let zoom = window.standardWindowButton(.zoomButton), !zoom.isHidden else { return }
        let buttons = zoom.convert(zoom.bounds, to: nil)
        let edge = sidebar.convert(sidebar.bounds, to: nil).minX
        let width = (buttons.maxX - edge + Self.padding).rounded(.up)
        if (64...140).contains(width), width != minWidth { minWidth = width }
        let bar = window.frame.height - window.contentLayoutRect.height
        if (28...90).contains(bar), bar != titlebarHeight { titlebarHeight = bar }
        if let close = window.standardWindowButton(.closeButton), !close.isHidden {
            let centre = window.frame.height - close.convert(close.bounds, to: nil).midY
            if (10...45).contains(centre), abs(centre - lineY) > 0.01 { lineY = centre }
        }
    }
}

/// The sidebar's width is the split view's divider position. This owns it: limits, restoring the
/// last width at launch, remembering it once a drag ends, and the animated chevron shortcut.
@MainActor
enum SidebarWidth {
    static let maxWidth: CGFloat = 330
    /// Where the chevron opens to when no wider width has been chosen yet.
    static let comfortableWidth: CGFloat = 240

    private enum Keys {
        static let width = "sidebarWidth"
        static let wide = "sidebarWideWidth"
        static let legacyCollapsed = "sidebarCollapsed"
    }

    /// The width saved on this Mac, read fresh each time (a reopened window needs the latest).
    private static var savedWidth: CGFloat {
        guard let stored = UserDefaults.standard.object(forKey: Keys.width) as? Double else { return comfortableWidth }
        return min(max(stored, SidebarMetrics.fallbackMinWidth), maxWidth)
    }

    /// The column's ideal width, fixed at launch. Moving the divider later is `restore()`'s job.
    static let launchWidth: CGFloat = {
        let defaults = UserDefaults.standard
        // The old rail toggle, carried over once so a collapsed rail stays narrow.
        if defaults.object(forKey: Keys.width) == nil, defaults.bool(forKey: Keys.legacyCollapsed) {
            defaults.set(Double(SidebarMetrics.fallbackMinWidth), forKey: Keys.width)
        }
        defaults.removeObject(forKey: Keys.legacyCollapsed)
        return savedWidth
    }()

    private static weak var splitView: NSSplitView?
    private static var observer: NSObjectProtocol?
    private static weak var observedItem: NSSplitViewItem?
    private static var limitObservers: [NSKeyValueObservation] = []
    private static var saveWork: DispatchWorkItem?
    private static var animation: DividerAnimation?
    /// True while launch is still re-applying the saved width; nothing is saved meanwhile.
    private static var restoring = false
    /// Above zero while a column is being folded or unfolded (`preservingWidth`): nothing is saved meanwhile.
    private static var suspended = 0

    private static var sidebar: NSView? { splitView?.arrangedSubviews.first }
    private static var sidebarItem: NSSplitViewItem? { splitController?.splitViewItems.first }
    /// SwiftUI's controller for the window's columns (sidebar, thread list, detail).
    static var splitController: NSSplitViewController? { splitView?.delegate as? NSSplitViewController }
    /// The thread list column's visible width. On macOS 26 its view starts under the floating sidebar, so the width
    /// is measured from the sidebar's edge.
    static var listWidth: CGFloat? {
        guard let splitView, splitView.arrangedSubviews.count > 2, let sidebar else { return nil }
        return splitView.arrangedSubviews[1].frame.maxX - sidebar.frame.maxX
    }
    static var current: CGFloat { sidebar?.frame.width ?? savedWidth }
    /// Where the thread list starts: the sidebar's edge plus the divider.
    static var dividerThickness: CGFloat { splitView?.dividerThickness ?? 1 }
    #if DEBUG
    /// The debug hook that steps the toggle by hand says which end it is heading for, as the animation does.
    static var debugHeading: CGFloat?
    static var hostSplitView: NSSplitView? { splitView }
    static var debugItem: NSSplitViewItem? { sidebarItem }
    #endif

    private static var wideWidth: CGFloat {
        let stored = UserDefaults.standard.double(forKey: Keys.wide)
        return stored >= SidebarLayout.breakpoint + 40 ? min(stored, maxWidth) : comfortableWidth
    }

    static func attach(_ view: NSSplitView) {
        guard splitView !== view else { return }
        splitView = view
        observer.map(NotificationCenter.default.removeObserver)
        observer = NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: view, queue: .main) { _ in
            MainActor.assumeIsolated { widthChanged() }
        }
        animation?.stop()
        restoring = true
        restore()
        // At launch the split view restores its own saved width after the first layout; apply again.
        for delay in [0.2, 0.6, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { restore() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            restoring = false
            widthChanged()
        }
        ContentColumn.attach()
    }

    private static func restore() {
        measure()
        applyLimits()
        setWidth(savedWidth)
    }

    /// Reads the window buttons and title bar again: after leaving full screen, or any resize.
    static func remeasure() { measure() }

    private static func measure() {
        guard let sidebar else { return }
        SidebarMetrics.shared.measure(window: sidebar.window, sidebar: sidebar)
    }

    /// The minimum follows the measured window buttons; `canCollapse` stays off so a drag stops there.
    static func applyLimits() {
        guard let item = sidebarItem else { return }
        if item.canCollapse { item.canCollapse = false }
        if item.minimumThickness != SidebarMetrics.shared.minWidth { item.minimumThickness = SidebarMetrics.shared.minWidth }
        if item.maximumThickness != maxWidth { item.maximumThickness = maxWidth }
        guard observedItem !== item else { return }
        observedItem = item
        // SwiftUI puts its own limits back whenever it updates the column; undo that. A reopened
        // window brings a new item, which is observed afresh.
        limitObservers = [
            item.observe(\.minimumThickness) { _, _ in MainActor.assumeIsolated { applyLimits() } },
            item.observe(\.maximumThickness) { _, _ in MainActor.assumeIsolated { applyLimits() } },
            item.observe(\.canCollapse) { _, _ in MainActor.assumeIsolated { applyLimits() } },
        ]
    }

    /// Runs a change to the columns beside the sidebar (`ContentColumn`) and puts the sidebar back to the width it
    /// had, saving nothing for any width the layout passes through on the way.
    static func preservingWidth(_ change: () -> Void) {
        let before = current
        suspended += 1
        defer { suspended -= 1 }
        change()
        splitView?.layoutSubtreeIfNeeded()
        if animation == nil, before > 40, abs(current - before) >= 1 { setWidth(before) }
    }

    /// Moves the divider between the thread list and the detail column so the list is `width` wide.
    /// Lays the split view out first, so a column shown or hidden just before is measured where it now is.
    static func setListWidth(_ width: CGFloat) {
        splitView?.layoutSubtreeIfNeeded()
        guard let splitView, splitView.arrangedSubviews.count > 2, let sidebar, let now = listWidth,
              abs(now - width) >= 1 else { return }
        splitView.setPosition((sidebar.frame.maxX + width).rounded(), ofDividerAt: 1)
        splitView.layoutSubtreeIfNeeded()
    }

    /// Moves the divider straight there (the debug hook, launch restore).
    static func setWidth(_ width: CGFloat, layout: Bool = true) {
        guard let splitView else { return }
        let target = min(max(width, SidebarMetrics.shared.minWidth), maxWidth).rounded()
        guard abs(current - target) >= 1 else { return }
        splitView.setPosition(target, ofDividerAt: 0)
        if layout { splitView.layoutSubtreeIfNeeded() }
    }

    /// The chevron, ⌃⌘S and the View menu: from wherever the sidebar is heading to the other end,
    /// so a second press while it moves turns it round.
    /// A click on the chevron itself passes `fromChevron`, which guards its spot against the second click of a double-click.
    static func toggle(fromChevron: Bool = false) {
        if fromChevron { TitlebarChevron.shared.shield() }
        animate(to: SidebarMetrics.shared.isNarrow ? wideWidth : SidebarMetrics.shared.minWidth)
    }

    /// Eases the divider itself, so the sidebar's contents follow the same continuous layout.
    static func animate(to target: CGFloat, duration: TimeInterval = 0.25, completion: (() -> Void)? = nil) {
        animation?.stop()
        RailHoverLabel.shared.hide()
        let start = current
        let end = min(max(target, SidebarMetrics.shared.minWidth), maxWidth)
        let from = SidebarMetrics.shared.collapse
        SidebarMetrics.shared.beginDrive()
        SidebarMetrics.shared.setWidth(end)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, abs(end - start) >= 1, let splitView else {
            setWidth(end)
            SidebarMetrics.shared.snapCollapse()
            saveSoon(immediately: true)
            completion?()
            return
        }
        animation = DividerAnimation(on: splitView, from: start, to: end, duration: duration, collapseFrom: from) { finished in
            animation = nil
            if !finished {
                // Interrupted (another animation, a drag, or any click) it may rest short of its target, so the side
                // follows where the divider really is. A drag saves itself; a click mid-way would not.
                SidebarMetrics.shared.setWidth(current)
                saveSoon(immediately: false)
            }
            SidebarMetrics.shared.endDrive()
            guard finished else { return }
            saveSoon(immediately: true)
            completion?()
        }
    }

    private static var debugHeadingWidth: CGFloat? {
        #if DEBUG
        return debugHeading
        #else
        return nil
        #endif
    }

    private static func widthChanged() {
        guard let sidebar, sidebar.frame.width > 40 else { return }
        SidebarMetrics.shared.track(width: sidebar.frame.width)
        // While the divider animates, the side is the one it is heading for.
        SidebarMetrics.shared.setWidth(animation?.end ?? debugHeadingWidth ?? sidebar.frame.width)
        guard !restoring, animation == nil, suspended == 0 else { return }
        saveSoon(immediately: false)
    }

    /// Saves once a drag has gone quiet (or an animation has ended), not on every frame.
    private static func saveSoon(immediately: Bool) {
        saveWork?.cancel()
        guard !restoring else { return }
        let work = DispatchWorkItem {
            guard let width = sidebar?.frame.width, width > 40 else { return }
            let defaults = UserDefaults.standard
            defaults.set(Double(width), forKey: Keys.width)
            if width >= SidebarLayout.breakpoint + 40 { defaults.set(Double(width), forKey: Keys.wide) }
        }
        saveWork = work
        if immediately { work.perform() } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work) }
    }
}

/// One ease-out of the divider, ticked by the display so it stays in step with drawing.
@MainActor
private final class DividerAnimation: NSObject {
    let end: CGFloat
    private let start: CGFloat
    private let duration: TimeInterval
    private let collapseFrom: CGFloat
    private let began = CACurrentMediaTime()
    private var link: CADisplayLink?
    private var finish: ((Bool) -> Void)?

    init(on view: NSView, from start: CGFloat, to end: CGFloat, duration: TimeInterval, collapseFrom: CGFloat, finish: @escaping (Bool) -> Void) {
        self.start = start
        self.end = end
        self.duration = duration
        self.collapseFrom = collapseFrom
        self.finish = finish
        super.init()
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        // Grabbing the divider hands control to the user. A press on the chevron itself (the second click of a
        // double-click) doesn't: the animation finishes the toggle it began.
        if TitlebarChevron.shared.shouldYieldToDrag() { return conclude(finished: false) }
        let progress = min(1, (CACurrentMediaTime() - began) / duration)
        let eased = 1 - pow(1 - progress, 3)
        SidebarWidth.setWidth(start + (end - start) * eased, layout: false)
        // The chevron's flight spans the whole animation, on the same curve as the divider.
        SidebarMetrics.shared.drive(from: collapseFrom, progress: eased)
        if progress >= 1 { conclude(finished: true) }
    }

    func stop() { conclude(finished: false) }

    private func conclude(finished: Bool) {
        link?.invalidate()
        link = nil
        let done = self.finish
        self.finish = nil
        done?(finished)
    }
}

/// Finds the split view that hosts the sidebar column.
struct SplitViewLocator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            var ancestor = view?.superview
            while let current = ancestor {
                if let split = current as? NSSplitView, split.arrangedSubviews.count >= 2 {
                    SidebarWidth.attach(split)
                    return
                }
                ancestor = current.superview
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
