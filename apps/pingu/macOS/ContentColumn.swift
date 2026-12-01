import AppKit
import SwiftUI

/// On the Mac the Questions page uses the whole window right of the sidebar. It stays in the thread list's column
/// (the split view's item 1, where the iPhone has it too), and while it is selected that column takes the detail
/// column's space: the detail column (item 2) is collapsed through AppKit and the list column's maximum is lifted.
/// Leaving Questions opens the detail column again and puts the list back at the width it had.
@MainActor
enum ContentColumn {
    /// ThreadListView's `navigationSplitViewColumnWidth` for the list column, which SwiftUI keeps putting back.
    static let listMin: CGFloat = 260
    static let listIdeal: CGFloat = 320
    static let listMax: CGFloat = 460
    /// The list column's maximum while it fills the window: any width. ThreadListView asks SwiftUI for it while
    /// Questions is selected, so SwiftUI and AppKit agree on it.
    static let wideMax: CGFloat = 100_000

    /// Whether the list column should fill the space right of the sidebar: true exactly while Questions is selected.
    private(set) static var wide = false
    /// The list column's width before Questions widened it, put back on leaving.
    private static var listWidth: CGFloat?
    /// The list column's holding priority before it was folded, put back on unfolding.
    private static var listHolding: NSLayoutConstraint.Priority?
    private static weak var observedList: NSSplitViewItem?
    private static weak var observedDetail: NSSplitViewItem?
    private static var observers: [NSKeyValueObservation] = []
    /// True while `apply()` changes the columns itself, so the observers ignore those changes.
    private static var applying = false
    private static var reapplied: [CFAbsoluteTime] = []
    private static var trailing = false
    #if DEBUG
    private(set) static var reapplyCount = 0
    private(set) static var foldCount = 0
    #endif

    /// Called from RootView whenever the sidebar selection changes.
    static func set(wide: Bool) {
        guard wide != self.wide else { return apply() }
        if wide { rememberListWidth() }
        self.wide = wide
        apply()
    }

    /// The split view was found (launch, or a reopened window): bring the columns to the wanted state, and again as
    /// launch layout settles.
    static func attach() {
        if wide { rememberListWidth() }
        apply()
        guard wide else { return }
        for delay in [0.2, 0.6, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { apply() }
        }
    }

    /// Only while the detail column is shown: a folded list is as wide as the page, not as the list was.
    private static func rememberListWidth() {
        guard let items = SidebarWidth.splitController?.splitViewItems, items.count == 3, !items[2].isCollapsed,
              let width = SidebarWidth.listWidth, width >= listMin else { return }
        listWidth = width
    }

    private static func apply() {
        guard let items = SidebarWidth.splitController?.splitViewItems, items.count == 3 else { return }
        let sidebar = items[0], list = items[1], detail = items[2]
        observe(list: list, detail: detail)
        applying = true
        defer {
            applying = false
            // SwiftUI may have put its state back during our own layout, when the observers were ignoring it.
            if wide, !detail.isCollapsed || list.maximumThickness != wideMax { reapplyIfNeeded() }
        }
        if wide {
            guard !detail.isCollapsed || list.maximumThickness != wideMax else { return }
            #if DEBUG
            foldCount += 1
            #endif
            SidebarWidth.preservingWidth {
                // The freed space goes to the list, and a window resize afterwards moves the list's edge, not the
                // sidebar's: the list holds less firmly than the sidebar while it fills the window.
                detail.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
                if listHolding == nil { listHolding = list.holdingPriority }
                list.holdingPriority = min(detail.holdingPriority, sidebar.holdingPriority - 1)
                // The list may grow before the detail column goes, so the freed space has somewhere to go.
                list.maximumThickness = wideMax
                detail.isCollapsed = true
            }
        } else {
            // SwiftUI may already have shown the detail column and put the maximum back (it can update before
            // RootView's onChange); the holding priority and the list's width still need putting back.
            guard listHolding != nil || detail.isCollapsed || list.maximumThickness == wideMax else { return }
            SidebarWidth.preservingWidth {
                // The detail column comes back first, so the list's own maximum fits again before it is put back.
                detail.isCollapsed = false
                list.maximumThickness = listMax
                if let listHolding { list.holdingPriority = listHolding }
                listHolding = nil
                // `setListWidth` lays the split view out first, so it measures the unfolded columns.
                SidebarWidth.setListWidth(min(max(listWidth ?? listIdeal, listMin), listMax))
            }
        }
    }

    /// SwiftUI puts its own state back whenever it updates the columns (the list's maximum, the detail column shown).
    private static func observe(list: NSSplitViewItem, detail: NSSplitViewItem) {
        guard observedList !== list || observedDetail !== detail else { return }
        observedList = list
        observedDetail = detail
        listHolding = nil
        observers = [
            list.observe(\.maximumThickness) { _, _ in MainActor.assumeIsolated { reapplyIfNeeded() } },
            detail.observe(\.isCollapsed) { _, _ in MainActor.assumeIsolated { reapplyIfNeeded() } },
        ]
    }

    /// Something else changed the columns while Questions is selected: undo it. At most six times a second, so a
    /// fight can't spin; past that, once more when the second is up, so the page never stays half undone.
    private static func reapplyIfNeeded() {
        guard !applying, wide, let list = observedList, let detail = observedDetail,
              !detail.isCollapsed || list.maximumThickness != wideMax else { return }
        let now = CFAbsoluteTimeGetCurrent()
        reapplied.removeAll { now - $0 > 1 }
        guard reapplied.count < 6 else {
            guard !trailing, let first = reapplied.first else { return }
            trailing = true
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, first + 1 - now)) {
                trailing = false
                apply()
            }
            return
        }
        reapplied.append(now)
        #if DEBUG
        reapplyCount += 1
        #endif
        // Out of the observer's call, so the change being made finishes first.
        DispatchQueue.main.async { apply() }
    }

    #if DEBUG
    static var debugInfo: [String: Any] {
        ["wide": wide, "rememberedListWidth": listWidth ?? -1, "reapplyCount": reapplyCount, "foldCount": foldCount,
         "listHolding": listHolding.map { Double($0.rawValue) } ?? -1]
    }
    #endif
}
