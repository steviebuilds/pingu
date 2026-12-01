import SwiftUI

/// A voice note in a message: play / pause, a waveform that shows the played part and can be tapped or dragged to seek,
/// the time, and under it the transcript (or "Transcribing…" / "Transcript unavailable").
struct VoiceNoteBubble: View {
    let message: ChatMessage
    let note: MessageAttachmentRef

    @Environment(AppStore.self) private var store
    @State private var expanded = debugVoiceExpanded
    @State private var scrub: Double?
    /// The waveform computed from the audio, for a note that came without one.
    @State private var fileLevels: [Double]?
    private let player = VoicePlayer.shared

    private var voice: VoiceMeta { note.voice ?? VoiceMeta() }
    private var playerID: String { note.url ?? note.localFile?.path ?? "\(message.id)/\(note.name)" }
    private var levels: [Double] {
        if let levels = voice.levels, !levels.isEmpty { return levels }
        return fileLevels ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                playButton
                TimelineView(.animation(minimumInterval: 1 / 30, paused: !player.isPlaying(playerID) && scrub == nil)) { _ in
                    let total = max(voice.durationSec ?? player.duration(for: playerID) ?? 0, 0)
                    let time = player.time(for: playerID)
                    let fraction = scrub ?? (total > 0 ? min(1, time / total) : 0)
                    HStack(spacing: 10) {
                        WaveformView(levels: levels, style: .fit, progress: fraction,
                                     barColor: .white.opacity(0.45), playedColor: .white, onSeek: seek)
                            .frame(height: 28)
                            .frame(maxWidth: .infinity)
                        Text(voiceClock(clockValue(total: total, time: time)))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(minWidth: 34, alignment: .trailing)
                    }
                }
            }
            transcript
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 320, alignment: .leading)
        .background(
            LinearGradient(
                colors: [Color.accentFill.mix(with: .white, by: 0.06), Color.accentFill],
                startPoint: .top,
                endPoint: .bottom
            ),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .task(id: playerID) { await computeLevels() }
        .accessibilityElement(children: .contain)
    }

    /// The full length at rest, the elapsed time once it is playing or part-way.
    private func clockValue(total: TimeInterval, time: TimeInterval) -> TimeInterval {
        if let scrub { return scrub * total }
        return player.currentID == playerID ? time : total
    }

    private var playButton: some View {
        Button {
            player.toggle(id: playerID, file: file)
        } label: {
            Group {
                if player.isLoading(playerID) {
                    ProgressView().controlSize(.small).tint(Color.accentFill)
                } else {
                    Image(systemName: player.isPlaying(playerID) ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Color.accentFill)
                }
            }
            .frame(width: 36, height: 36)
            .background(.white, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player.isPlaying(playerID) ? "Pause voice note" : "Play voice note")
    }

    @ViewBuilder
    private var transcript: some View {
        if voice.isTranscribing {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small).tint(.white)
                Text("Transcribing…")
            }
            .font(.callout)
            .foregroundStyle(.white.opacity(0.92))
        } else if voice.isFailed {
            Label("Transcript unavailable", systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.92))
        } else if let text = voice.cleanTranscript {
            TranscriptText(text: text, expanded: $expanded)
        }
    }

    private func file() async -> URL? {
        await store.voiceFile(for: note, threadID: message.threadId)
    }

    private func seek(_ fraction: Double, _ final: Bool) {
        scrub = final ? nil : fraction
        if final || player.currentID == playerID {
            player.seek(id: playerID, fraction: fraction, file: file)
        }
    }

    private func computeLevels() async {
        guard voice.levels?.isEmpty != false, fileLevels == nil else { return }
        let local = note.localFile.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? AppStore.attachmentPath(note, threadID: message.threadId).flatMap { VoiceCache.existing(remote: $0) }
        guard let local else { return }
        fileLevels = await Task.detached { Waveform.extract(from: local) }.value
    }
}

/// The transcript: four lines, with "Show more" when there is more, in a quiet style under the audio.
private struct TranscriptText: View {
    let text: String
    @Binding var expanded: Bool
    @State private var fullHeight: CGFloat = 0
    @State private var shownHeight: CGFloat = 0
    private let lines = 4

    private var truncated: Bool { fullHeight > shownHeight + 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text)
                .font(.callout)
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(expanded ? nil : lines)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if !expanded { shownHeight = $0 } }
                .background(alignment: .topLeading) {
                    // The same text with no line limit, to know whether the limit cuts anything off.
                    Text(text)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                        .accessibilityHidden(true)
                }
            if truncated || expanded {
                Button(expanded ? "Show less" : "Show more") {
                    withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .buttonStyle(.plain)
            }
        }
    }
}

#if DEBUG
/// Screenshots: `-PinguDebugVoiceExpand YES` opens long transcripts.
private let debugVoiceExpanded = UserDefaults.standard.bool(forKey: "PinguDebugVoiceExpand")
#else
private let debugVoiceExpanded = false
#endif
