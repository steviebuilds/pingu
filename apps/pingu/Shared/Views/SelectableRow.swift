import SwiftUI

extension View {
    /// A list row that drives `List(selection:)`. macOS uses tags, which reflect
    /// programmatic selection reliably; iOS uses links so compact layouts push.
    @ViewBuilder
    func selectableRow<Value: Hashable>(_ value: Value) -> some View {
        #if os(macOS)
        self.tag(value)
        #else
        NavigationLink(value: value) { self }
        #endif
    }
}
