import AppKit
import SwiftUI

/// The thread list's title on the Mac, drawn by hand in the toolbar. The system title can't be offset, and this
/// one has to slide right to make room for the sidebar's chevron as the sidebar narrows. `navigationTitle` still
/// sets the window's title and the Window menu entry; the system's own drawing of it is switched off.
struct MacColumnTitle: ViewModifier {
    let title: String
    var surface: Color = .listSurface

    func body(content: Content) -> some View {
        content
            .toolbarBand(surface)
            .navigationTitle(title)
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    ColumnTitleView(title: title)
                }
                .sharedBackgroundVisibility(.hidden)
            }
    }
}

private struct ColumnTitleView: View {
    let title: String
    private let metrics = SidebarMetrics.shared
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let collapse = metrics.flight
        // The toolbar item is one constant size: the chevron's slot is always reserved, and the title is moved
        // within it with an offset. A frame that changed during the flight would be re-laid out by the toolbar a
        // frame late and squeeze the text ("Inb…"). Wide (collapse 0) the title sits where the system title did;
        // narrow (collapse 1) it sits one slot further right.
        HStack(spacing: 0) {
            // Room for the chevron, which is drawn above (`SidebarChevronGlyph`) and clicked through a view in the
            // title bar (`TitlebarChevron`); this only keeps the title out of its way.
            Color.clear
                .frame(width: SidebarChevronGlyph.slotWidth, height: 28)
                #if DEBUG
                .background(FrameProbe())
                #endif
            Text(title)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(Color.primary.opacity(appearsActive ? 0.82 : 0.4))
                .lineLimit(1)
                .frame(maxWidth: 220, alignment: .leading)
                .offset(x: -SidebarChevronGlyph.slotWidth * (1 - collapse))
                .accessibilityAddTraits(.isHeader)
        }
        // The toolbar puts a leading item a few points in from the column's edge; this brings the title
        // (and the chevron's slot) to where the system title sat.
        .padding(.leading, 16)
    }
}

#if DEBUG
/// The title slot's real view, so the debug hooks can read where the toolbar put it.
enum ChevronProbe { static weak var slot: NSView? }

private struct FrameProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        ChevronProbe.slot = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { ChevronProbe.slot = view }
}
#endif
