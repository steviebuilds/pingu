import SwiftUI

// The composer's voice note UI: the mic button (hold on iPhone, click on the Mac), and the bar that takes
// the place of the text field and controls while a note is being recorded, locked, reviewed or binned.
// The rules live in VoiceComposerModel; these views draw it and forward touches.

/// The bar that replaces the composer's leading controls while a voice note is in progress.
/// The send / mic button at its trailing end belongs to the composer, so it keeps its identity (and its touch) throughout.
struct VoiceBar: View {
    let model: VoiceComposerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch model.mode {
            case .idle: Color.clear.frame(height: VoiceMetrics.side)
            case .holding: holdingBar
            case .locked: lockedBar
            case .review: ReviewBar(model: model)
            case .cancelling: BinCancelView(model: model)
            case .sending: Color.clear.frame(height: VoiceMetrics.side)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: VoiceMetrics.side)
        .voiceFrame("bar")
    }

    /// The finger is down: dot, time, a live waveform and "Slide to cancel", which follows the finger and fades.
    private var holdingBar: some View {
        HStack(spacing: 8) {
            RecordingDot()
            Text(voiceClock(model.recorder.elapsed))
                .font(.callout.monospacedDigit())
                .frame(minWidth: 34, alignment: .leading)
            // A waveform of its own width, then a gap, then the hint: they never touch.
            WaveformView(levels: model.recorder.levels.map(Double.init), style: .live, barColor: .secondary.opacity(0.6))
                .frame(height: 24)
                .frame(minWidth: 24, maxWidth: 84)
                .clipped()
            Spacer(minLength: 14)
            HStack(spacing: 3) {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
                Text("Slide to cancel")
                    .lineLimit(1)
                    .fixedSize()
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .offset(x: model.drag.width * 0.6)
            .opacity(max(0, 1 - model.cancelProgress * 1.5))
            // The mic circle is enlarged to the right of the bar while held.
            .padding(.trailing, 28)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: model.cancelProgress)
    }

    /// Recording hands free: bin, dot, time, waveform, pause.
    private var lockedBar: some View {
        HStack(spacing: 8) {
            BinButton(model: model)
            RecordingDot()
            Text(voiceClock(model.recorder.elapsed))
                .font(.callout.monospacedDigit())
                .frame(minWidth: 34, alignment: .leading)
            WaveformView(levels: model.recorder.levels.map(Double.init), style: .live, barColor: .secondary.opacity(0.6))
                .frame(height: 24)
                .frame(minWidth: 24)
            Button {
                model.pause()
            } label: {
                Image(systemName: "pause.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.red)
                    .frame(width: VoiceMetrics.side, height: VoiceMetrics.side)
                    .background(Color.red.opacity(0.14), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            #if os(macOS)
            .keyboardShortcut(.space, modifiers: [])
            .help("Pause (Space)")
            #endif
            .accessibilityLabel("Pause recording")
            .voiceFrame("pause")
        }
    }
}

#if DEBUG
/// Debug hook `voiceframes`: where each voice control sits in the window.
@MainActor
enum VoiceDebugFrames {
    static var entries: [String: (owner: UUID, rect: CGRect)] = [:]
    static var frames: [String: CGRect] { entries.mapValues(\.rect) }
}

private struct VoiceFrameReporter: ViewModifier {
    let name: String
    /// Identifies this view, so a copy of it that goes away later doesn't clear the frame a newer one reported.
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { VoiceDebugFrames.entries[name] = (owner, $0) }
            .onDisappear { if VoiceDebugFrames.entries[name]?.owner == owner { VoiceDebugFrames.entries[name] = nil } }
    }
}

extension View {
    func voiceFrame(_ name: String) -> some View { modifier(VoiceFrameReporter(name: name)) }
}
#else
extension View {
    func voiceFrame(_ name: String) -> some View { self }
}
#endif

enum VoiceMetrics {
    #if os(iOS)
    static let side: CGFloat = 32
    #else
    static let side: CGFloat = 28
    #endif
}

/// A pulsing red dot while recording; still with Reduce Motion.
struct RecordingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Circle()
                .fill(Color.red)
                .frame(width: 10, height: 10)
                .opacity(reduceMotion ? 1 : 0.55 + 0.45 * (0.5 + 0.5 * sin(t * 2 * .pi / 1.2)))
        }
        .frame(width: 10, height: 10)
        .accessibilityHidden(true)
    }
}

/// Throws the note away (a bin icon).
struct BinButton: View {
    let model: VoiceComposerModel

    var body: some View {
        Button {
            #if os(iOS)
            model.cancel(animated: true)
            #else
            model.cancel(animated: false)
            #endif
        } label: {
            Image(systemName: "trash")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: VoiceMetrics.side, height: VoiceMetrics.side)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .keyboardShortcut(.cancelAction)
        .help("Discard (Esc)")
        #endif
        .accessibilityLabel("Discard voice note")
        .voiceFrame("bin")
    }
}

/// Paused: play and scrub the note, resume recording onto it, bin it. The send button is the composer's.
struct ReviewBar: View {
    let model: VoiceComposerModel
    @State private var scrub: Double?
    private let player = VoicePlayer.shared

    private var id: String { VoiceComposerModel.reviewPlayerID }
    private var duration: TimeInterval { max(model.recorder.elapsed, 0.1) }

    var body: some View {
        HStack(spacing: 8) {
            BinButton(model: model)
            playButton
            if model.recorder.joinFailed {
                // Joining the pieces failed: the note is kept, and nothing is sent until it works.
                Text("Couldn't prepare the note")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Button("Retry") { model.recorder.retryJoin() }
                    .font(.callout.weight(.semibold))
                    .buttonStyle(.borderless)
            } else {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !player.isPlaying(id) && scrub == nil)) { _ in
                let time = player.time(for: id)
                let fraction = scrub ?? min(1, time / duration)
                HStack(spacing: 8) {
                    WaveformView(levels: model.recorder.levels.map(Double.init), style: .fit, progress: fraction,
                                 barColor: .secondary.opacity(0.45), playedColor: Color.brand, onSeek: seek)
                        .frame(height: 24)
                        .frame(minWidth: 40)
                        .voiceFrame("waveform")
                    Text(voiceClock(player.currentID == id ? (scrub.map { $0 * duration } ?? time) : duration))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 34, alignment: .trailing)
                }
            }
            }
            Button {
                model.resumeRecording()
            } label: {
                Image(systemName: "mic.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.red)
                    .frame(width: VoiceMetrics.side, height: VoiceMetrics.side)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            #if os(macOS)
            .help("Record more")
            #endif
            .accessibilityLabel("Record more")
            .voiceFrame("resume-mic")
        }
    }

    private var playButton: some View {
        Button {
            player.toggle(id: id, file: file)
        } label: {
            Group {
                if model.recorder.preparing || player.isLoading(id) {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: player.isPlaying(id) ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                }
            }
            .frame(width: VoiceMetrics.side, height: VoiceMetrics.side)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.brand)
        .disabled(model.recorder.preparing || model.recorder.reviewFile == nil)
        #if os(macOS)
        .keyboardShortcut(.space, modifiers: [])
        #endif
        .accessibilityLabel(player.isPlaying(id) ? "Pause" : "Play")
        .voiceFrame("play")
    }

    private func file() async -> URL? { model.recorder.reviewFile }

    private func seek(_ fraction: Double, _ final: Bool) {
        scrub = final ? nil : fraction
        if final || player.currentID == id {
            player.seek(id: id, fraction: fraction, file: file)
        }
    }
}

/// The send button at the end of the bar while a note is locked or in review.
struct VoiceSendButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            #if os(iOS)
            Image(systemName: "arrow.up")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: VoiceMetrics.side, height: VoiceMetrics.side)
                .background(Color.accentFill, in: Circle())
            #else
            Image(systemName: "arrow.up")
                .roundGlyph(macSize: 13, weight: .bold)
            #endif
        }
        #if os(macOS)
        .buttonStyle(CircleButtonStyle())
        .keyboardShortcut(.defaultAction)
        .help("Send (Return)")
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityLabel("Send voice note")
        .voiceFrame("send")
    }
}

// MARK: iPhone microphone button

#if os(iOS)
/// The composer's mic: hold to record, release to send, slide left to cancel, slide up to lock.
/// One drag gesture in global coordinates, so it keeps tracking while the composer moves under the finger.
struct VoiceMicButton: View {
    let model: VoiceComposerModel
    var enabled = true
    let onSend: () -> Void

    @GestureState private var touching = false
    @State private var began = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let holding = model.mode == .holding
        Image(systemName: "mic.fill")
            .font(.system(size: 15, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: VoiceMetrics.side, height: VoiceMetrics.side)
            .background(Color.accentFill.opacity(enabled ? 1 : 0.4), in: Circle())
            .overlay { if holding { Circle().strokeBorder(Color.accentFill.opacity(0.3), lineWidth: 6).scaleEffect(1.25) } }
            .scaleEffect(holding ? 1.7 : 1)
            .offset(holding ? model.drag : .zero)
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: holding)
            .overlay(alignment: .top) {
                if model.lockPillShown, holding { LockPill(progress: model.lockProgress).offset(y: -112) }
            }
            .overlay(alignment: .topTrailing) {
                if model.tooltipShown { VoiceTooltip().offset(y: -46) }
            }
            .contentShape(Circle())
            .gesture(touch)
            .onChange(of: touching) { _, now in
                // The system took the touch away without lifting the finger: keep the audio and review it.
                if !now, began {
                    began = false
                    if model.mode == .holding { model.holdLost() }
                }
            }
            .accessibilityLabel("Record voice note")
            .accessibilityHint("Press and hold to record, release to send. Double tap to record hands free.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.clickToRecord() }
    }

    private var touch: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($touching) { _, state, _ in state = true }
            .onChanged { value in
                guard enabled else { return }
                if !began {
                    began = true
                    model.pressBegan()
                }
                model.pressMoved(value.translation)
            }
            .onEnded { _ in
                guard began else { return }
                began = false
                if model.pressEnded() { onSend() }
            }
    }
}

/// The lock that appears above the mic after half a second: slide up into it to record hands free.
struct LockPill: View {
    let progress: Double

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "lock.fill")
                .font(.system(size: 15, weight: .semibold))
            Image(systemName: "chevron.up")
                .font(.system(size: 11, weight: .bold))
                .opacity(1 - progress)
        }
        .foregroundStyle(.secondary)
        .frame(width: 38, height: 68)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
        .scaleEffect(1 + 0.12 * progress)
        .transition(.opacity.combined(with: .offset(y: 12)))
        .accessibilityHidden(true)
    }
}
#endif

// MARK: Mac microphone button

#if os(macOS)
struct VoiceMicClickButton: View {
    let model: VoiceComposerModel

    var body: some View {
        Button {
            model.clickToRecord()
        } label: {
            if model.mode == .idle {
                Image(systemName: "mic")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 30)
                    .quietControl()
                    .background(Circle().fill(Color.quietFill))
            } else {
                Image(systemName: "mic.fill")
                    .roundGlyph(macSize: 13, weight: .bold)
                    .foregroundStyle(.white)
                    .background(Circle().fill(Color.accentFill))
            }
        }
        .buttonStyle(.plain)
        .help("Record a voice note")
        .accessibilityLabel("Record voice note")
        .overlay(alignment: .topTrailing) {
            if model.tooltipShown { VoiceTooltip().offset(y: -40) }
        }
    }
}
#endif

/// "Hold to record, release to send": what a too-short press shows above the mic.
struct VoiceTooltip: View {
    var body: some View {
        Text("Hold to record, release to send")
            .font(.footnote)
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.black.opacity(0.82), in: Capsule())
            .transition(.opacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// "Microphone access is off", with a button to the system settings.
struct VoiceDeniedNotice: View {
    let model: VoiceComposerModel

    var body: some View {
        let denied = model.notice != .startFailed
        HStack(spacing: 8) {
            Image(systemName: denied ? "mic.slash.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(denied ? .red : .orange)
            Text(denied ? "Microphone access is off" : "Couldn't start recording")
                .font(.subheadline)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 4)
            if denied {
                Button("Open Settings") {
                    MicPermission.openSettings()
                    model.dismissNotice()
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
            }
            Button {
                model.dismissNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}

// MARK: Bin animation

/// WhatsApp's cancel: the red mic rises, tips over and drops into a bin whose lid opens and closes, then it all fades.
/// With Reduce Motion it is a bin that fades out.
struct BinCancelView: View {
    let model: VoiceComposerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation) { context in
            let p = progress(at: context.date)
            HStack(spacing: 0) {
                if reduceMotion {
                    Image(systemName: "trash")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: VoiceMetrics.side, height: VoiceMetrics.side)
                        .opacity(1 - p)
                } else {
                    animation(p)
                }
                Spacer(minLength: 0)
            }
        }
        .accessibilityLabel("Voice note discarded")
    }

    private func progress(at date: Date) -> Double {
        #if DEBUG
        if let frozen = model.frozenCancelProgress { return frozen }
        #endif
        guard let started = model.cancelStarted else { return 1 }
        return min(1, max(0, date.timeIntervalSince(started) / VoiceComposerModel.cancelDuration))
    }

    private func ease(_ x: Double) -> Double { let t = min(max(x, 0), 1); return t * t * (3 - 2 * t) }

    private func animation(_ p: Double) -> some View {
        // 0...0.4: the mic rises and tips over; 0.4...0.65: it drops in as the lid opens; 0.65...0.85: the lid closes.
        let rise = ease(p / 0.4)
        let fall = ease((p - 0.4) / 0.25)
        let lid = ease(p / 0.45) * (1 - ease((p - 0.65) / 0.2))
        let fade = 1 - ease((p - 0.88) / 0.12)
        let micY = -34 * rise + 34 * fall
        return ZStack {
            VoiceBin(open: lid)
                .offset(y: 2)
            Image(systemName: "mic.fill")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.red)
                .rotationEffect(.degrees(-190 * rise))
                .scaleEffect(1 - 0.5 * fall)
                .offset(y: micY - 2)
                .opacity(fall > 0.95 ? 0 : 1)
        }
        .frame(width: 34, height: 52)
        .opacity(fade)
        .frame(height: VoiceMetrics.side)
        .padding(.leading, 2)
    }
}

/// A small bin drawn with a lid that swings open from its left edge.
private struct VoiceBin: View {
    /// 0 closed ... 1 open.
    let open: Double

    var body: some View {
        ZStack(alignment: .topLeading) {
            BinBody()
                .fill(Color.secondary)
                .frame(width: 15, height: 17)
                .offset(x: 3, y: 7)
            Capsule()
                .fill(Color.secondary)
                .frame(width: 20, height: 3)
                .rotationEffect(.degrees(-62 * open), anchor: .leading)
                .offset(x: 0, y: 4)
        }
        .frame(width: 21, height: 24)
    }
}

private struct BinBody: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let inset = rect.width * 0.12
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.maxY - 2))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - inset - 2, y: rect.maxY), control: CGPoint(x: rect.maxX - inset, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + inset + 2, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX + inset, y: rect.maxY - 2), control: CGPoint(x: rect.minX + inset, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
