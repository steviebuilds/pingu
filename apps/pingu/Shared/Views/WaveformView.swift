import SwiftUI

/// Rounded bars for a voice note's loudness. `.fit` stretches the whole note across the width and tints the
/// played part; `.live` shows the latest ticks of a recording scrolling in from the right.
/// Give it `onSeek` to make it scrubbable: a tap or drag reports a position (0...1) and whether the finger is up.
struct WaveformView: View {
    enum Style { case fit, live }

    var levels: [Double]
    var style: Style = .fit
    /// The played fraction (0...1) for `.fit`.
    var progress: Double = 0
    var barColor: Color = .secondary.opacity(0.5)
    var playedColor: Color = .brand
    var barWidth: CGFloat = 3
    var gap: CGFloat = 2
    var onSeek: ((Double, Bool) -> Void)?

    @State private var width: CGFloat = 1

    var body: some View {
        Canvas { context, size in
            let pitch = barWidth + gap
            let count = max(1, Int((size.width + gap) / pitch))
            let minHeight: CGFloat = 3
            let used: Int
            let first: Int
            switch style {
            case .fit:
                used = count
                first = 0
            case .live:
                used = min(count, levels.count)
                first = levels.count - used
            }
            let startX: CGFloat = style == .live ? size.width - CGFloat(used) * pitch + gap : (size.width - (CGFloat(count) * pitch - gap)) / 2
            for slot in 0..<used {
                let value: Double
                switch style {
                case .fit: value = fitValue(slot: slot, count: count)
                case .live: value = levels[first + slot]
                }
                let height = max(minHeight, CGFloat(min(max(value, 0), 1)) * size.height)
                let rect = CGRect(x: startX + CGFloat(slot) * pitch, y: (size.height - height) / 2, width: barWidth, height: height)
                let played = style == .fit && (Double(slot) + 0.5) / Double(count) <= progress
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(played ? playedColor : barColor))
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max($0, 1) }
        .contentShape(Rectangle())
        .gesture(seekGesture, isEnabled: onSeek != nil)
        .accessibilityHidden(onSeek == nil)
        .accessibilityLabel("Waveform")
    }

    /// The level for a slot: a slice's blend when there are more levels than slots, else the nearest level.
    private func fitValue(slot: Int, count: Int) -> Double {
        guard !levels.isEmpty else { return 0.08 }
        if levels.count > count {
            let start = slot * levels.count / count
            let end = max(start + 1, (slot + 1) * levels.count / count)
            let slice = levels[start..<min(end, levels.count)]
            return ((slice.reduce(0, +) / Double(slice.count)) + (slice.max() ?? 0)) / 2
        }
        return levels[min(levels.count - 1, slot * levels.count / count)]
    }

    private var seekGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { onSeek?(min(max($0.location.x / width, 0), 1), false) }
            .onEnded { onSeek?(min(max($0.location.x / width, 0), 1), true) }
    }
}

/// 0:07, or 1:02:03 past an hour.
func voiceClock(_ seconds: TimeInterval) -> String {
    let total = Int(max(0, seconds).rounded(.down))
    let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
    return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
}
