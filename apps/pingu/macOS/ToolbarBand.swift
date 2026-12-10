import SwiftUI

extension View {
    func toolbarBand(_ surface: Color = .chatSurface) -> some View {
        scrollEdgeEffectHidden(true, for: .top)
        .overlay(alignment: .top) {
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
            DispatchQueue.main.async { [weak self] in self?.flatten() }
        }

        override func layout() {
            super.layout()
            flatten()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            DispatchQueue.main.async { [weak self] in self?.flatten() }
        }

        private func flatten() {
            var ancestor = superview
            while let current = ancestor, !String(describing: type(of: current)).contains("GlassEffectView") {
                ancestor = current.superview
            }
            guard let glass = ancestor, let wrapper = glass.superview else { return }
            for sibling in wrapper.subviews where sibling !== glass && String(describing: type(of: sibling)).contains("Alleyway") {
                if !sibling.isHidden { sibling.isHidden = true }
            }
            guard let layer = glass.layer else { return }
            layer.shadowOpacity = 0
            let content = Set(glass.subviews.compactMap { $0.layer.map(ObjectIdentifier.init) })
            for sublayer in layer.sublayers ?? [] where !content.contains(ObjectIdentifier(sublayer)) && !sublayer.isHidden {
                sublayer.isHidden = true
            }
        }
    }
}
