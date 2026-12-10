import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@Observable
@MainActor
final class BoardPageModel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    let url: URL?
    private(set) var phase: Phase = .loading
    private(set) var loadedOnce = false
    @ObservationIgnored private var failedThisLoad = false
    @ObservationIgnored private var finishedURL: String?
    @ObservationIgnored weak var webView: WKWebView?

    init(url: URL?) {
        self.url = url
        if url == nil { phase = .failed("This board has no address to open.") }
    }

    func reload() {
        guard let url else { return }
        phase = .loading
        webView?.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    func started() {
        failedThisLoad = false
        if !loadedOnce { phase = .loading }
    }

    func finished(_ url: URL?) {
        finishedURL = url?.absoluteString
        guard !failedThisLoad, let scheme = url?.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            if !failedThisLoad, !loadedOnce { phase = .failed("The board didn't load.") }
            return
        }
        loadedOnce = true
        phase = .ready
    }

    func failed(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        failedThisLoad = true
        phase = .failed(Self.describe(nsError))
    }

    func answered(_ status: Int) {
        failedThisLoad = true
        phase = .failed("The board answered with HTTP \(status).")
    }

    func debugState() -> [String: Any] {
        var state: [String: Any] = ["url": url?.absoluteString ?? "", "loadedOnce": loadedOnce, "finishedURL": finishedURL ?? ""]
        switch phase {
        case .loading: state["phase"] = "loading"
        case .ready: state["phase"] = "ready"
        case .failed(let message): state["phase"] = "failed"; state["message"] = message
        }
        return state
    }

    static func describe(_ error: NSError) -> String {
        switch error.code {
        case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet, NSURLErrorDNSLookupFailed:
            return "Boards load over your tailnet. Check that this device is connected to Tailscale and the board is running."
        default:
            return error.localizedDescription
        }
    }
}

final class BoardNavigation: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var model: BoardPageModel?
    private let origin: (scheme: String?, host: String?, port: Int?)

    init(model: BoardPageModel) {
        self.model = model
        origin = (model.url?.scheme?.lowercased(), model.url?.host?.lowercased(), model.url?.port)
    }

    private func sameOrigin(_ url: URL) -> Bool {
        url.scheme?.lowercased() == origin.scheme && url.host?.lowercased() == origin.host && url.port == origin.port
    }

    @MainActor
    static func openOutside(_ url: URL) {
        guard ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
        #if DEBUG
        if DebugLog.enabled {
            DebugLog.note("openURL", ["url": url.absoluteString])
            return
        }
        #endif
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "about" || scheme == "blob" || scheme == "data" { return action.targetFrame == nil ? .cancel : .allow }
        if sameOrigin(url) && action.targetFrame != nil { return .allow }
        if action.targetFrame?.isMainFrame == false && ["http", "https"].contains(scheme) { return .allow }
        await MainActor.run { Self.openOutside(url) }
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            let status = http.statusCode
            await MainActor.run { model?.answered(status) }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        MainActor.assumeIsolated { model?.started() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { model?.finished(webView.url) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { model?.failed(error) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { model?.failed(error) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated { model?.reload() }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { MainActor.assumeIsolated { Self.openOutside(url) } }
        return nil
    }
}

struct BoardWebView {
    let model: BoardPageModel

    func makeCoordinator() -> BoardNavigation { BoardNavigation(model: model) }

    @MainActor
    private func makeWebView(_ coordinator: BoardNavigation) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = false
        #if os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        #else
        webView.underPageBackgroundColor = NSColor(named: "ChatSurface")
        #endif
        #if DEBUG
        webView.isInspectable = true
        #endif
        model.webView = webView
        if let url = model.url { webView.load(URLRequest(url: url)) }
        return webView
    }
}

#if os(macOS)
extension BoardWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateNSView(_ webView: WKWebView, context: Context) {}
    static func dismantleNSView(_ webView: WKWebView, coordinator: BoardNavigation) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }
}
#else
extension BoardWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateUIView(_ webView: WKWebView, context: Context) {}
    static func dismantleUIView(_ webView: WKWebView, coordinator: BoardNavigation) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }
}
#endif

@MainActor
enum BoardPages {
    static var open: [String: BoardPageModel] = [:]
}

struct BoardPane: View {
    let artifact: Artifact
    @State private var model: BoardPageModel

    init(artifact: Artifact) {
        self.artifact = artifact
        let model = BoardPageModel(url: artifact.viewUrl.flatMap { URL(string: $0) }.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil })
        _model = State(initialValue: model)
    }

    var body: some View {
        ZStack {
            if model.url != nil {
                BoardWebView(model: model)
                    .opacity(model.loadedOnce && !isFailed ? 1 : 0)
                    .ignoresSafeArea(.container, edges: .bottom)
            }
            switch model.phase {
            case .loading:
                if !model.loadedOnce {
                    ProgressView("Loading board…")
                        .controlSize(.regular)
                }
            case .failed(let message):
                #if os(macOS)
                QuietEmptyState(title: "Can't load \(artifact.displayTitle)", systemImage: "rectangle.3.group", message: message) {
                    if let url = model.url {
                        Button("Reload") { model.reload() }
                            .buttonStyle(QuietButtonStyle())
                            .foregroundStyle(Color.brand)
                        Button("Open in Browser") { BoardNavigation.openOutside(url) }
                            .buttonStyle(QuietButtonStyle())
                            .foregroundStyle(.secondary)
                    }
                }
                #else
                ContentUnavailableView {
                    Label("Can't load \(artifact.displayTitle)", systemImage: "rectangle.3.group")
                } description: {
                    Text(message)
                } actions: {
                    if model.url != nil {
                        Button("Reload") { model.reload() }
                            .buttonStyle(.borderedProminent)
                        if let url = model.url {
                            Button("Open in Browser") { BoardNavigation.openOutside(url) }
                        }
                    }
                }
                #endif
            case .ready:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.chatSurface.ignoresSafeArea())
        #if os(iOS)
        .background(BackSwipeGuard())
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.reload()
                } label: {
                    Label("Reload", systemImage: "arrow.clockwise")
                }
                #if os(macOS)
                .buttonStyle(PlainIconButtonStyle())
                #endif
                .help("Reload the board")
                .disabled(model.url == nil)
            }
            #if os(macOS)
            .sharedBackgroundVisibility(.hidden)
            #endif
        }
        .onAppear { BoardPages.open[artifact.id] = model }
        .onDisappear { if BoardPages.open[artifact.id] === model { BoardPages.open[artifact.id] = nil } }
    }

    private var isFailed: Bool {
        if case .failed = model.phase { return true }
        return false
    }

}

#if os(iOS)
/// Turns off the navigation controller's back swipes while a board is on screen, so a drag on the board pans it
/// instead of popping the screen (iOS 26 pops from anywhere in the content). Puts them back as they were when the
/// board leaves the window. The back button is unaffected.
struct BackSwipeGuard: UIViewRepresentable {
    func makeUIView(context: Context) -> GuardView { GuardView() }
    func updateUIView(_ view: GuardView, context: Context) {}

    final class GuardView: UIView {
        private weak var navigation: UINavigationController?
        private var saved: (content: Bool, edge: Bool)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                DispatchQueue.main.async { [weak self] in self?.hold() }
            } else {
                release()
            }
        }

        private func hold() {
            guard window != nil, saved == nil, let navigation = enclosingNavigation() else { return }
            self.navigation = navigation
            saved = (navigation.interactiveContentPopGestureRecognizer?.isEnabled ?? true,
                     navigation.interactivePopGestureRecognizer?.isEnabled ?? true)
            navigation.interactiveContentPopGestureRecognizer?.isEnabled = false
            navigation.interactivePopGestureRecognizer?.isEnabled = false
            #if DEBUG
            DebugLog.note("board.backswipe", ["held": true, "stack": navigation.viewControllers.count])
            #endif
        }

        private func release() {
            guard let saved, let navigation else { return }
            navigation.interactiveContentPopGestureRecognizer?.isEnabled = saved.content
            navigation.interactivePopGestureRecognizer?.isEnabled = saved.edge
            self.saved = nil
            #if DEBUG
            DebugLog.note("board.backswipe", ["held": false, "content": saved.content, "edge": saved.edge])
            #endif
        }

        private func enclosingNavigation() -> UINavigationController? {
            var responder: UIResponder? = self
            while let current = responder {
                if let controller = current as? UIViewController, let navigation = controller.navigationController { return navigation }
                responder = current.next
            }
            return nil
        }
    }
}
#endif
