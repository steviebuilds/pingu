import SwiftUI

/// The question cards under a bot reply (`meta.questions`), one per question, in the order the bot asked them.
/// `superseded` holds the ids asked again in a later message of the thread: those cards shrink to one line.
struct QuestionCardList: View {
    let questions: [Question]
    let threadID: String
    let superseded: Set<String>

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(questions) { question in
                if superseded.contains(question.id) {
                    QuestionSupersededLine(question: question)
                } else {
                    QuestionCardView(question: question, threadID: threadID)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct QuestionCardView: View {
    let question: Question
    let threadID: String
    @Environment(AppStore.self) private var store

    var body: some View {
        // A snooze that has run out is open again, as the server counts it.
        let open = question.isOpen()
        VStack(alignment: .leading, spacing: open ? 10 : 6) {
            QuestionCaption(question: question)
            Text(question.title)
                .font(ChatMetrics.bodyFont.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if open {
                openContent
            } else if question.state == .answered {
                Label {
                    Text(question.answer ?? "Answered")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "checkmark")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            } else if question.state == .closed {
                Label("Closed", systemImage: "xmark")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                snoozedContent
            }
        }
        .padding(QuestionCardMetrics.padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.cardEdge))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var openContent: some View {
        if let context = question.context {
            Text(context)
                .font(ChatMetrics.bodyFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        VStack(alignment: .leading, spacing: 8) {
            ForEach(question.orderedOptions, id: \.index) { option in
                VStack(alignment: .leading, spacing: 5) {
                    Button {
                        // Words first, then tap: an empty field answers with the option alone, as before.
                        QuestionAnswering.submit(question.id, option: option, in: threadID, store: store)
                    } label: {
                        Text(option.text)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(QuestionOptionStyle(prominent: option.recommended))
                    .accessibilityHint(option.recommended ? "Recommended. Answers \(question.id)" : "Answers \(question.id)")
                    if option.recommended {
                        recommendedNote(option.reason)
                    }
                }
            }
        }
        .padding(.top, 2)
        QuestionAnswerField(draft: QuestionAnswering.draft(question.id, in: threadID), qid: question.id, threadID: threadID)
        HStack(spacing: 8) {
            QuestionNotNowMenu(question: question, threadID: threadID)
            QuestionCloseButton(question: question, threadID: threadID)
        }
    }

    /// "Recommended · <reason>" under the recommended answer, in secondary text.
    private func recommendedNote(_ reason: String?) -> some View {
        Group {
            if let reason, !reason.isEmpty {
                Text("\(Text("Recommended").fontWeight(.semibold)) · \(reason)")
            } else {
                Text("Recommended").fontWeight(.semibold)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 2)
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private var snoozedContent: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label {
                Text(question.snoozeUntil.map { "Not now · back \(QuestionDue.label($0))" } ?? "Not now")
            } icon: {
                Image(systemName: "clock")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Bring back") {
                store.snoozeQuestion(question.id, until: nil, in: threadID)
            }
            .buttonStyle(.bordered)
            #if os(macOS)
            .controlSize(.small)
            #endif
            QuestionCloseButton(question: question, threadID: threadID)
                #if os(macOS)
                .controlSize(.small)
                #endif
        }
    }
}

private struct QuestionCloseButton: View {
    let question: Question
    let threadID: String
    @Environment(AppStore.self) private var store

    var body: some View {
        Button {
            store.closeQuestion(question.id, in: threadID)
        } label: {
            Label("Close", systemImage: "xmark")
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .accessibilityLabel("Close question")
        #if os(macOS)
        .help("Close question")
        #endif
    }
}

private struct QuestionCaption: View {
    let question: Question

    var body: some View {
        let head = ([question.id] + [question.businessName].compactMap { $0 }).joined(separator: " · ")
        Group {
            // An answered question's due time no longer matters, so it goes rather than staying amber.
            if question.state != .answered, question.state != .closed, let due = question.dueDate {
                let byToday = QuestionDue.isByToday(due.date)
                let label = QuestionDue.dueLabel(due.date, hasTime: due.hasTime)
                Text("\(head) · \(Text(label).foregroundStyle(byToday ? Color.cautionText : Color.secondary))")
            } else {
                Text(head)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(2)
    }
}

/// An older card whose question is asked again further down: one quiet line, so only the newest card answers.
private struct QuestionSupersededLine: View {
    let question: Question

    var body: some View {
        Label("\(question.id) · asked again below", systemImage: "arrow.down")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }
}

/// "Not now": later today, tomorrow or Monday, or a picked date. The question comes back then.
private struct QuestionNotNowMenu: View {
    let question: Question
    let threadID: String
    @Environment(AppStore.self) private var store
    @State private var pickingDate = false
    @State private var pickedDate = Date.now.addingTimeInterval(2 * 86_400)

    var body: some View {
        Menu {
            ForEach(SnoozeChoice.choices(now: .now), id: \.title) { choice in
                Button(choice.title) {
                    store.snoozeQuestion(question.id, until: choice.until, in: threadID)
                }
            }
            Divider()
            Button("Pick a date…") { pickingDate = true }
        } label: {
            Label("Not now", systemImage: "clock")
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .fixedSize()
        .popover(isPresented: $pickingDate) {
            VStack(alignment: .leading, spacing: 12) {
                DatePicker("Until", selection: $pickedDate, in: Date.now...(Date.now.addingTimeInterval(60 * 86_400)), displayedComponents: [.date, .hourAndMinute])
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                HStack {
                    Spacer()
                    Button("Cancel") { pickingDate = false }
                        .buttonStyle(.bordered)
                    Button("Not now") {
                        pickingDate = false
                        store.snoozeQuestion(question.id, until: pickedDate, in: threadID)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.accentFill)
                }
            }
            .padding(16)
            .frame(minWidth: 300)
            #if os(iOS)
            .presentationCompactAdaptation(.popover)
            #endif
        }
    }
}

@Observable
@MainActor
final class QuestionDraft {
    var text = ""
    var voice: PendingAttachment?
    /// The app's own voice note recorder, made on the first mic tap.
    var recorder: VoiceComposerModel?

    var hasWords: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isRecording: Bool { recorder?.isActive == true }
    var hasContent: Bool { hasWords || voice != nil || isRecording }
}

/// The card's one rule, "words first, then tap": an option tap sends the option with what is in the field (nothing,
/// words, a voice note or both); the send button (or Return in the field, on the Mac) sends the field alone as a
/// free answer.
@MainActor
enum QuestionAnswering {
    private static var drafts: [String: QuestionDraft] = [:]

    static func draft(_ qid: String, in threadID: String) -> QuestionDraft {
        let key = "\(threadID)|\(qid)"
        if let draft = drafts[key] { return draft }
        let draft = QuestionDraft()
        #if DEBUG
        if let seed = UserDefaults.standard.string(forKey: "PinguDebugQuestionText"), seed.hasPrefix(qid + "=") {
            draft.text = String(seed.dropFirst(qid.count + 1))
        }
        #endif
        drafts[key] = draft
        return draft
    }

    /// Another server: its cards are other cards, so nothing typed or recorded carries over, and no mic keeps running.
    static func discardAll() {
        for draft in drafts.values { draft.recorder?.teardown() }
        drafts = [:]
    }

    /// `option` nil is the send button. A recording still running is closed off first and goes along.
    static func submit(_ qid: String, option: QuestionOption?, in threadID: String, store: AppStore) {
        let draft = draft(qid, in: threadID)
        guard let recorder = draft.recorder, recorder.isActive else {
            send(draft, qid, option: option, in: threadID, store: store)
            return
        }
        guard recorder.mode != .sending else { return }
        Task {
            switch await recorder.takeClip() {
            case .clip(let clip):
                guard let note = PendingAttachment.voiceNote(clip) else {
                    store.showToast("Couldn't read the voice note back.")
                    return
                }
                draft.voice = note
                send(draft, qid, option: option, in: threadID, store: store)
            case .cancelled:
                break
            case .failed(let message):
                store.showToast(message)
            }
        }
    }

    private static func send(_ draft: QuestionDraft, _ qid: String, option: QuestionOption?, in threadID: String, store: AppStore) {
        guard option != nil || draft.hasWords || draft.voice != nil else { return }
        let text = draft.text
        let voice = draft.voice
        store.answerQuestion(qid, option: option, text: text, voice: voice, in: threadID) { answered in
            // On a failure the card comes back with the words and the note still in the field.
            guard answered else { return }
            if draft.text == text { draft.text = "" }
            if draft.voice?.id == voice?.id { draft.voice = nil }
        }
    }

    /// The mic: records hands free with the composer's recorder, on both platforms.
    static func record(_ draft: QuestionDraft, store: AppStore) {
        let recorder = draft.recorder ?? VoiceComposerModel()
        recorder.onStart = { [weak store] in store?.warmVoiceTranscriber() }
        draft.recorder = recorder
        recorder.clickToRecord()
    }

    /// Stop: the recording becomes the field's voice note chip.
    static func finishRecording(_ draft: QuestionDraft, store: AppStore) {
        guard let recorder = draft.recorder, recorder.isActive, recorder.mode != .sending else { return }
        Task {
            switch await recorder.takeClip() {
            case .clip(let clip):
                if let note = PendingAttachment.voiceNote(clip) { draft.voice = note } else { store.showToast("Couldn't read the voice note back.") }
            case .cancelled:
                break
            case .failed(let message):
                store.showToast(message)
            }
        }
    }
}

/// Under the options: "Or tell me what to do…", a mic and a send button, in one quiet line that grows with the text.
/// While it holds words or a voice note, a hint says how they go.
private struct QuestionAnswerField: View {
    @Bindable var draft: QuestionDraft
    let qid: String
    let threadID: String
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 4) {
                if let recorder = draft.recorder, recorder.isActive {
                    recordingRow(recorder)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        if let voice = draft.voice {
                            voiceChip(voice)
                        }
                        TextField("Or tell me what to do…", text: $draft.text, axis: .vertical)
                            .textFieldStyle(.plain)
                            .font(ChatMetrics.bodyFont)
                            .lineLimit(1...6)
                            .padding(.vertical, QuestionFieldMetrics.textVertical)
                            .accessibilityLabel("Your answer to \(qid)")
                            #if os(macOS)
                            // As in the composer, a Return that confirms an input method's word shouldn't send: the
                            // input method takes that Return, so insertNewline: and onSubmit don't run.
                            .onSubmit { returnPressed() }
                            .modifier(ShiftReturnAddsLine())
                            #endif
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    micButton
                }
                sendButton
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: QuestionFieldMetrics.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: QuestionFieldMetrics.radius, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
            if let notice = draft.recorder?.notice {
                Text(notice == .denied ? "Microphone access is off for Pingu in Settings." : "Couldn't start recording.")
                    .font(.caption)
                    .foregroundStyle(Color.cautionText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if draft.hasContent {
                Text("Tap an answer to send it with this, or send it on its own")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.2), value: draft.hasContent)
        // Gone from the screen (another thread, scrolled away, answered elsewhere): the mic doesn't keep running
        // unseen; what was recorded stays as the field's voice note.
        .onDisappear { QuestionAnswering.finishRecording(draft, store: store) }
    }

    private var micButton: some View {
        Button {
            QuestionAnswering.record(draft, store: store)
        } label: {
            Image(systemName: "mic")
                .font(.system(size: QuestionFieldMetrics.glyph, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: QuestionFieldMetrics.button, height: QuestionFieldMetrics.button)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .help("Answer with a voice note")
        #endif
        .accessibilityLabel("Record a voice note for \(qid)")
    }

    /// Something to send, and no voice note already on its way: the send button is on, and Return sends.
    private var canSend: Bool { draft.hasContent && draft.recorder?.mode != .sending }

    /// The send button, and Return in the field on the Mac: the field alone, as a free answer.
    private func send() {
        QuestionAnswering.submit(qid, option: nil, in: threadID, store: store)
    }

    #if os(macOS)
    /// Return in the field: sends unless the field is empty or a voice note is on its way. ⌥Return never gets here (the
    /// field editor adds the line itself), and `ShiftReturnAddsLine` takes ⇧Return first; a ⇧Return that still arrives
    /// (one that confirmed an input method's word) sends nothing, nor does a submit that isn't a Return or Enter press.
    private func returnPressed() {
        guard let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76,
              event.modifierFlags.isDisjoint(with: [.shift, .command, .control]), canSend else { return }
        send()
    }
    #endif

    private var sendButton: some View {
        let ready = canSend
        return Button(action: send) {
            Image(systemName: "arrow.up")
                .font(.system(size: QuestionFieldMetrics.glyph - 1, weight: .bold))
                .foregroundStyle(ready ? AnyShapeStyle(Color.white) : AnyShapeStyle(.tertiary))
                .frame(width: QuestionFieldMetrics.button, height: QuestionFieldMetrics.button)
                .background(Circle().fill(ready ? AnyShapeStyle(Color.accentFill) : AnyShapeStyle(.quaternary)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        #if os(macOS)
        .help("Send this as your answer")
        #endif
        .accessibilityLabel("Send as your answer to \(qid)")
    }

    /// Recording (or paused by an interruption): bin, dot, time, live waveform, and stop, which makes it a chip.
    private func recordingRow(_ recorder: VoiceComposerModel) -> some View {
        HStack(spacing: 8) {
            Button {
                recorder.cancel(animated: false)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: QuestionFieldMetrics.glyph - 1, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: QuestionFieldMetrics.button, height: QuestionFieldMetrics.button)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Discard voice note")
            if recorder.mode == .review {
                Image(systemName: "pause.fill").font(.caption).foregroundStyle(.secondary)
            } else {
                RecordingDot()
            }
            Text(voiceClock(recorder.recorder.elapsed))
                .font(.callout.monospacedDigit())
                .frame(minWidth: 34, alignment: .leading)
            WaveformView(levels: recorder.recorder.levels.map(Double.init), style: .live, barColor: .secondary.opacity(0.6))
                .frame(height: 20)
                .frame(minWidth: 24, maxWidth: .infinity)
                .clipped()
            if recorder.mode == .sending {
                ProgressView().controlSize(.small)
                    .frame(width: QuestionFieldMetrics.button, height: QuestionFieldMetrics.button)
            } else {
                Button {
                    QuestionAnswering.finishRecording(draft, store: store)
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: QuestionFieldMetrics.glyph - 3, weight: .bold))
                        .foregroundStyle(.red)
                        .frame(width: QuestionFieldMetrics.button, height: QuestionFieldMetrics.button)
                        .background(Color.red.opacity(0.14), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .help("Stop: keep the voice note with this answer")
                #endif
                .accessibilityLabel("Stop recording")
            }
        }
        .frame(maxWidth: .infinity, minHeight: QuestionFieldMetrics.button)
    }

    /// The recorded note, waiting to go with the answer; ✕ removes it.
    private func voiceChip(_ voice: PendingAttachment) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "waveform")
                .foregroundStyle(Color.brand)
            Text("Voice note · \(voiceClock(voice.voice?.durationSec ?? 0))")
                .monospacedDigit()
            Button {
                if let file = voice.localFile { try? FileManager.default.removeItem(at: file) }
                draft.voice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(.quaternary))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove voice note")
        }
        .font(.callout)
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .padding(.vertical, 4)
        .background(Color.brand.opacity(0.12), in: Capsule())
        .padding(.top, 4)
    }
}

#if os(macOS)
/// ⇧Return adds a line in the focused field, as ⌥Return does and as in the composer. AppKit's field editor takes ⇧Return
/// as Return (insertNewline:, which ends editing and fires onSubmit) and onKeyPress never sees it, so while the field has
/// focus a key monitor takes it first. With an input method mid-word the key goes on, so it only confirms the word.
private struct ShiftReturnAddsLine: ViewModifier {
    @FocusState private var focused: Bool
    @State private var monitor: Any?
    @State private var home = HostWindow()

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .background(WindowReader(host: home))
            .onChange(of: focused, initial: true) { _, now in now ? start() : stop() }
            .onDisappear { stop() }
    }

    private func start() {
        // Only ⇧Return in the field's own window, to the field first edited there: another window (the menu bar panel,
        // Settings, a sheet or alert) leaves this window's first responder as it was, so the field can still have focus
        // here while ⇧Return is meant for a field there. Both are found on the key press, not here: focus can arrive
        // before the field editor takes over.
        guard monitor == nil else { return }
        let home = home, edited = EditedField()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard event.keyCode == 36 || event.keyCode == 76, modifiers.contains(.shift),
                  modifiers.isDisjoint(with: [.command, .control]) else { return event }
            return MainActor.assumeIsolated {
                guard let window = home.window, event.window === window, let editor = window.firstResponder as? NSTextView,
                      editor.isFieldEditor, let field = editor.delegate as? NSTextField, !editor.hasMarkedText() else { return event }
                if edited.field == nil { edited.field = field }
                guard field === edited.field else { return event }
                editor.insertNewlineIgnoringFieldEditor(nil)
                return nil
            }
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// The field a focused card's ⇧Return adds lines to, from its first ⇧Return.
private final class EditedField {
    weak var field: NSTextField?
}
#endif

/// The radius is half the one-line height (button + 2 × 4), with circular corners, so one line is a clean capsule:
/// a continuous corner at that radius has no room for its curve and left a flat sliver at each end.
private enum QuestionFieldMetrics {
    #if os(macOS)
    static let radius: CGFloat = 16
    static let button: CGFloat = 24
    static let glyph: CGFloat = 13
    static let textVertical: CGFloat = 3
    #else
    static let radius: CGFloat = 19
    static let button: CGFloat = 30
    static let glyph: CGFloat = 16
    static let textVertical: CGFloat = 5
    #endif
}

/// A full-width answer button whose sentence wraps: the recommended one filled with Pingu's indigo, the others
/// on the quiet fill bordered buttons use. Drawn here rather than by `.borderedProminent`, whose Mac bezel keeps
/// to one line.
private struct QuestionOptionStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: QuestionCardMetrics.buttonRadius, style: .continuous)
        configuration.label
            .font(ChatMetrics.bodyFont.weight(prominent ? .semibold : .regular))
            .foregroundStyle(.primary)
            .padding(.horizontal, QuestionCardMetrics.buttonHorizontal)
            .padding(.vertical, QuestionCardMetrics.buttonVertical)
            .background {
                if prominent {
                    shape.fill(Color.brand.opacity(0.16))
                    shape.strokeBorder(Color.brand.opacity(0.7), lineWidth: 1)
                } else {
                    shape.fill(.quaternary)
                }
            }
            .overlay {
                if configuration.isPressed { shape.fill(Color.black.opacity(0.14)) }
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.5)
    }
}

private enum QuestionCardMetrics {
    #if os(macOS)
    static let padding: CGFloat = 14
    static let buttonRadius: CGFloat = 9
    static let buttonHorizontal: CGFloat = 12
    static let buttonVertical: CGFloat = 8
    #else
    static let padding: CGFloat = 14
    static let buttonRadius: CGFloat = 12
    static let buttonHorizontal: CGFloat = 14
    static let buttonVertical: CGFloat = 11
    #endif
}

/// The "Not now" menu's fixed times, in the device's time zone.
struct SnoozeChoice {
    let title: String
    let until: Date

    static func choices(now: Date, calendar: Calendar = .current) -> [SnoozeChoice] {
        var list: [SnoozeChoice] = []
        let today = calendar.startOfDay(for: now)
        if let evening = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: today), evening > now {
            list.append(SnoozeChoice(title: "Later today (18:00)", until: evening))
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: today),
           let morning = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) {
            list.append(SnoozeChoice(title: "Tomorrow (09:00)", until: morning))
        }
        if let monday = calendar.nextDate(after: now, matching: DateComponents(hour: 9, minute: 0, weekday: 2), matchingPolicy: .nextTime) {
            list.append(SnoozeChoice(title: "Monday (09:00)", until: monday))
        }
        return list
    }
}

/// Due and snooze times in the device's time zone: "17:00" today, "Fri 09:00" within a week, "12 Nov 09:00" after.
enum QuestionDue {
    static func label(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_GB")
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.dateFormat = "HH:mm"
        } else if abs(date.timeIntervalSince(now)) < 6 * 86_400 {
            formatter.dateFormat = "EEE HH:mm"
        } else {
            formatter.dateFormat = "d MMM HH:mm"
        }
        return formatter.string(from: date)
    }

    /// "Due today 17:00", "Due Fri 09:00", or for a date with no time "Due today" / "Due Fri 6 Nov".
    static func dueLabel(_ date: Date, hasTime: Bool, now: Date = .now, calendar: Calendar = .current) -> String {
        let today = calendar.isDate(date, inSameDayAs: now)
        guard hasTime else {
            if today { return "Due today" }
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.locale = Locale(identifier: "en_GB")
            formatter.dateFormat = "EEE d MMM"
            return "Due \(formatter.string(from: date))"
        }
        return today ? "Due today \(label(date, now: now, calendar: calendar))" : "Due \(label(date, now: now, calendar: calendar))"
    }

    /// Due by the end of today, overdue included.
    static func isByToday(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> Bool {
        guard let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else { return false }
        return date < end
    }
}

/// While a reply streams, a ```question block would show as raw JSON: this drops the question blocks (finished
/// or still open) from the text shown, and says whether there were any, so the reply can say "Writing a question…".
enum QuestionFence {
    static func streamingText(_ text: String) -> (text: String, writing: Bool) {
        guard text.contains("```question") else { return (text, false) }
        var kept: [Substring] = []
        var inside = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if inside {
                if trimmed.hasPrefix("```") { inside = false }
            } else if trimmed.hasPrefix("```question") {
                inside = true
            } else {
                kept.append(line)
            }
        }
        return (kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), true)
    }
}
