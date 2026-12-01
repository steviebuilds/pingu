import AppKit
import SwiftUI

/// Floating label for the sidebar while it is narrow: appears beside an icon after a short delay, never clipped by
/// the rail and never takes focus. Lives in a borderless child window of the main window.
@MainActor
final class RailHoverLabel {
    static let shared = RailHoverLabel()
    /// Rail item anchors by title, for the debug hooks.
    static var anchors: [String: AnchorBox] = [:]
    var debugPanel: NSPanel? { panel }

    private var panel: NSPanel?
    private var hosting: NSHostingView<RailHoverLabelView>?
    private var pending: DispatchWorkItem?

    func show(title: String, detail: String?, anchor: NSView?, delay: TimeInterval = 0.15) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self, weak anchor] in
            guard let self, let anchor else { return }
            self.present(title: title, detail: detail, anchor: anchor)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func hide() {
        pending?.cancel()
        pending = nil
        guard let panel, panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func present(title: String, detail: String?, anchor: NSView) {
        guard let window = anchor.window, window.isVisible else { return }
        let content = RailHoverLabelView(title: title, detail: detail)
        let hosting: NSHostingView<RailHoverLabelView>
        if let existing = self.hosting {
            existing.rootView = content
            hosting = existing
        } else {
            hosting = NSHostingView(rootView: content)
            self.hosting = hosting
        }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if panel.contentView !== hosting { panel.contentView = hosting }
        let size = hosting.fittingSize
        let anchorRect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        // Clear of the rail's glass edge.
        let origin = NSPoint(x: anchorRect.maxX + 14, y: (anchorRect.midY - size.height / 2).rounded())
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        return panel
    }
}

struct RailHoverLabelView: View {
    let title: String
    let detail: String?

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.callout.weight(.semibold))
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
        .fixedSize()
    }
}

/// Hands the rail item's NSView to the hover label so it can position itself beside it.
final class AnchorBox {
    weak var view: NSView?
}

struct AnchorView: NSViewRepresentable {
    let box: AnchorBox
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.view = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { box.view = nsView }
}
