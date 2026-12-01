import SwiftUI

extension Color {
    /// Pingu's indigo from the asset catalogue. On the Mac `Color.accentColor` is the *system* accent unless
    /// it is Multicolor, so with Yellow or Graphite chosen it turns pale and white text on it can't be read.
    /// Loading the asset by name always gives the indigo, so everything Pingu draws itself (bubbles, badges,
    /// links, its own buttons) uses this; system controls (selection, toggles, focus rings) keep the accent.
    static let brand = Color("AccentColor")

    /// A fill that carries white text (message bubble, count badges). The brand colour is tuned to read
    /// as text on the background, so on dark it is too light for white text; this pulls it down.
    /// White on it: about 10:1 in light mode and 5:1 in dark, whatever the system accent.
    static let accentFill = brand.mix(with: .black, by: 0.14)

    /// Orange and green as *text*. The system ones are too pale on a light background; these are
    /// darker in light mode and the system tones in dark mode. Dots and icons can keep `.orange` / `.green`.
    static let cautionText = Color("CautionText")
    static let positiveText = Color("PositiveText")

    /// The open report card's surface (bot reports, batches, scheduled runs): a faint indigo tint with a
    /// visible edge on the white chat in light mode, a lifted grey in dark.
    static let cardSurface = Color("CardSurface")
    static let cardEdge = Color("CardEdge")
}
