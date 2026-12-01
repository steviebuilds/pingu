import SwiftUI

extension View {
    func toolbarBand() -> some View {
        overlay(alignment: .top) {
            Color.clear
                .frame(height: 0)
                .background(.background, ignoresSafeAreaEdges: .top)
                .allowsHitTesting(false)
        }
    }
}
