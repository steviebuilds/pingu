import SwiftUI

extension View {
    func toolbarBand(_ surface: Color = .chatSurface) -> some View {
        overlay(alignment: .top) {
            Color.clear
                .frame(height: 0)
                .background(surface, ignoresSafeAreaEdges: .top)
                .allowsHitTesting(false)
        }
    }
}

struct WindowSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> SurfaceProbe { SurfaceProbe() }
    func updateNSView(_ view: SurfaceProbe, context: Context) {}

    final class SurfaceProbe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.backgroundColor = NSColor(named: "SidebarSurface")
        }
    }
}
