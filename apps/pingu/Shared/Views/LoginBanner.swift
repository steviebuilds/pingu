import SwiftUI

extension View {
    /// A dead or expiring Claude login stops the bots, so its banner sits above whichever list the column shows.
    /// Applied inside `columnTitle`: the Mac's toolbar band, drawn over the content's top, would cover it otherwise.
    func loginBanners() -> some View {
        safeAreaInset(edge: .top, spacing: 0) { LoginBanners() }
    }
}

/// Claude accounts whose login is dead or expiring soon (server 1.27.0): one compact banner each, dead ones first, at
/// the top of the thread list. Nothing shows on older servers, which list no logins.
struct LoginBanners: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let logins = shown
        VStack(spacing: 6) {
            ForEach(logins) { login in
                LoginBanner(login: login)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, logins.isEmpty ? 0 : 6)
        .padding(.bottom, logins.isEmpty ? 0 : 4)
    }

    private var shown: [ClaudeLogin] {
        let logins = store.claudeLogins
        #if os(iOS)
        let entering = logins.filter { store.loginsStartedHere.contains($0.account) && $0.flow?.state == .waitingCode }
        if !entering.isEmpty { return entering }
        #endif
        return logins
    }
}

struct LoginBanner: View {
    let login: ClaudeLogin
    @Environment(AppStore.self) private var store
    @FocusState private var codeFocused: Bool
    /// Copy was just pressed: the button says Copied for a moment.
    @State private var copied = false

    private enum Phase { case idle, starting, code, verifying }

    private var account: String { login.account }
    private var dead: Bool { login.kind == .dead }
    private var request: LoginRequest? { store.loginRequests[account] }

    /// This device's request in flight wins; otherwise the server's flow says where the sign-in is.
    private var phase: Phase {
        switch request {
        case .starting: return .starting
        case .verifying: return .verifying
        case .cancelling: return .idle
        case nil: break
        }
        switch login.flow?.state {
        case .starting: return .starting
        case .waitingCode: return .code
        case .verifying: return .verifying
        case .failed, nil: return .idle
        }
    }

    private var errorText: String? {
        if let error = store.loginErrors[account] { return error }
        guard request == nil, login.flow?.state == .failed else { return nil }
        return login.flow?.error ?? "The sign-in didn't work. Try again."
    }

    private var code: String { store.loginCodes[account] ?? "" }

    private var codeBinding: Binding<String> {
        Binding(get: { store.loginCodes[account] ?? "" }, set: { store.loginCodes[account] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: dead ? "exclamationmark.triangle.fill" : "clock.badge.exclamationmark")
                    .font(.callout)
                    .foregroundStyle(dead ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .frame(width: 18)
                    .accessibilityHidden(true)
                headline
            }
            controls
                .padding(.leading, 26)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .glassEffect(dead ? .regular.tint(.orange.opacity(0.2)) : .regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onChange(of: phase) { _, phase in
            // The keyboard goes to the field when it appears on the device that pressed Re-sign-in; not again each
            // time the banner is drawn afresh (another list in the sidebar).
            if phase == .code, store.loginsStartedHere.contains(account) { codeFocused = true }
        }
    }

    // MARK: Text

    @ViewBuilder
    private var headline: some View {
        if let threadID = login.alertThreadId {
            Button {
                store.openThread(threadID)
            } label: {
                lines.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #if os(macOS)
            .help("Open the alert thread")
            #endif
            .accessibilityHint("Opens the alert thread")
            .loginProbe("\(account) title")
        } else {
            lines
        }
    }

    private var lines: some View {
        VStack(alignment: .leading, spacing: 2) {
            if dead {
                Text(title(now: .now))
                    .font(.callout.weight(.semibold))
            } else {
                // "expires in 5 hours" moves on while the banner is up.
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(title(now: context.date))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(Color.cautionText)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func title(now: Date) -> String {
        let who = login.email.map { "\(account) (\($0))" } ?? account
        if dead { return "Claude login expired: \(who)" }
        return "Claude login for \(who) \(LoginExpiry.phrase(login.expiresAt, now: now))"
    }

    // MARK: Controls

    @ViewBuilder
    private var controls: some View {
        if login.method == .token {
            renewRow
        } else {
            signInControls
        }
    }

    @ViewBuilder
    private var signInControls: some View {
        switch phase {
        case .idle:
            HStack {
                Spacer(minLength: 0)
                Button("Re-sign-in") { store.startLogin(account) }
                    .modifier(LoginButtonStyle(prominent: dead))
                    .loginProbe("\(account) Re-sign-in")
            }
        case .starting:
            HStack(spacing: 8) {
                status("Opening the sign-in page…")
                Spacer(minLength: 0)
                Button("Cancel") { store.cancelLogin(account) }
                    .modifier(LoginButtonStyle(prominent: false))
                    .loginProbe("\(account) Cancel starting")
            }
        case .verifying:
            status("Checking the code…")
        case .code:
            codeRow
        }
    }

    @ViewBuilder
    private var renewRow: some View {
        if let command = login.renewCommand(host: store.serverName) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Renew on \(store.serverName):")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(command)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                HStack {
                    Spacer(minLength: 0)
                    Button(copied ? "Copied" : "Copy") {
                        store.copyRenewCommand(command, account: account)
                        copied = true
                    }
                    .modifier(LoginButtonStyle(prominent: dead))
                    .accessibilityLabel("Copy the renew command")
                    .loginProbe("\(account) Copy")
                }
            }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        } else {
            Text("Renew on \(store.serverName) with claude setup-token.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func status(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// "Paste the code from the sign-in page. Open it again": the link opens the page through the store, as Re-sign-in
    /// did, so test builds note it rather than open it.
    private var codePrompt: some View {
        var text = AttributedString("Paste the code from the sign-in page.")
        if let url = login.flow?.url {
            var link = AttributedString("Open it again")
            link.link = url
            text += AttributedString(" ") + link
        }
        return Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .environment(\.openURL, OpenURLAction { url in
                store.openSignInPage(url, account: account)
                return .handled
            })
    }

    private var codeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The instruction sits above the field: as its placeholder it was cut off in a narrow column.
            codePrompt
            HStack(spacing: 6) {
                TextField("Code", text: codeBinding)
                    .accessibilityLabel("Code from the sign-in page")
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .focused($codeFocused)
                    .onSubmit { store.submitLoginCode(account) }
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .submitLabel(.done)
                    #else
                    .autocorrectionDisabled()
                    #endif
                #if os(iOS)
                // One tap from the page's Copy Code, and that tap is Done too: no long press, no "Allow Paste" prompt.
                PasteButton(payloadType: String.self) { strings in
                    let code = (strings.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !code.isEmpty else { return }
                    store.loginCodes[account] = code
                    store.submitLoginCode(account)
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                #endif
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel") { store.cancelLogin(account) }
                    .modifier(LoginButtonStyle(prominent: false))
                    .loginProbe("\(account) Cancel")
                Button("Done") { store.submitLoginCode(account) }
                    .modifier(LoginButtonStyle(prominent: true))
                    .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .loginProbe("\(account) Done")
            }
        }
    }
}

#if DEBUG
/// Test-only: where each banner control is in the window (top-left origin), so the Mac's `login click` hook can
/// click it as a mouse would. SwiftUI's buttons there aren't reachable through accessibility while nothing reads it.
@MainActor
enum LoginProbe {
    static var frames: [String: CGRect] = [:]
}
#endif

private extension View {
    func loginProbe(_ key: String) -> some View {
        #if DEBUG
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { LoginProbe.frames[key] = $0 }
            .onDisappear { LoginProbe.frames[key] = nil }
        #else
        self
        #endif
    }
}

/// The banner's buttons: small glass ones, the main action prominent.
private struct LoginButtonStyle: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        if prominent {
            content.buttonStyle(.glassProminent).controlSize(.small)
        } else {
            content.buttonStyle(.glass).controlSize(.small)
        }
    }
}

/// "expires in 3 days (Sat 15 Nov)", or in hours once it is a day or less away, in the device's time zone.
enum LoginExpiry {
    static func phrase(_ expiresAt: Date?, now: Date, calendar: Calendar = .current) -> String {
        guard let expiresAt else { return "expires soon" }
        let seconds = expiresAt.timeIntervalSince(now)
        if seconds <= 0 { return "has expired" }
        if seconds <= 24 * 3600 {
            let minutes = Int((seconds / 60).rounded(.up))
            if minutes < 60 { return "expires in \(minutes) minute\(minutes == 1 ? "" : "s")" }
            let hours = Int((seconds / 3600).rounded(.up))
            return "expires in \(hours) hour\(hours == 1 ? "" : "s")"
        }
        let days = max(1, calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: expiresAt)).day ?? 1)
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated)
        style.timeZone = calendar.timeZone
        let date = expiresAt.formatted(style)
        return days == 1 ? "expires tomorrow (\(date))" : "expires in \(days) days (\(date))"
    }
}
