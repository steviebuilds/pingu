import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@Observable
@MainActor
final class ArtifactEditorModel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
        case gone
    }

    let artifactID: String
    let api: APIClient
    let server: String
    private(set) var phase: Phase = .loading
    private(set) var conflict: ArtifactDetail?
    private(set) var saving = false
    private(set) var dirty = false
    private(set) var lastError: String?
    private(set) var contentShown = false
    @ObservationIgnored private(set) var baseVersion = 0
    @ObservationIgnored private var baseContent = ""
    @ObservationIgnored private var editorContent: String?
    @ObservationIgnored private var saveTimer: Task<Void, Never>?
    @ObservationIgnored private var saveAgain = false
    @ObservationIgnored private(set) weak var webView: WKWebView?
    @ObservationIgnored private var editorReady = false
    @ObservationIgnored private var editorLoaded = false
    @ObservationIgnored private var editorSeq = 0
    @ObservationIgnored private var incoming: (detail: ArtifactDetail, sent: String?)?
    @ObservationIgnored private var pushing = false
    @ObservationIgnored private var detachReport = false
    @ObservationIgnored private var reloading = false
    @ObservationIgnored private(set) var retired = false
    @ObservationIgnored var visible = false
    #if DEBUG
    @ObservationIgnored private(set) var debugEvents: [String] = []
    #endif

    static let saveDelay: Duration = .milliseconds(800)

    init(artifactID: String, api: APIClient, server: String) {
        self.artifactID = artifactID
        self.api = api
        self.server = server
    }

    private var artifacts: ArtifactsModel { AppStore.shared.artifacts }

    var idle: Bool {
        !saving && !pushing && !detachReport && incoming == nil && conflict == nil && (editorContent ?? baseContent) == baseContent
    }

    func note(_ line: String) {
        #if DEBUG
        debugEvents.append("\(Date().timeIntervalSince1970) \(line)")
        DebugLog.note("artifact: \(line)", ["id": artifactID])
        #endif
    }

    func load() async {
        guard phase != .gone, !retired else { return }
        do {
            let detail = try await api.artifact(artifactID)
            guard !retired else { return }
            if editorContent == nil, let local = ArtifactLocalCopies.read(server: server, id: artifactID) {
                baseVersion = local.baseVersion
                baseContent = local.baseContent
                editorContent = local.content
                note("restored local copy base=\(local.baseVersion) \(local.content.utf8.count)b")
                phase = .ready
                updateDirty()
                if detail.artifact.version > baseVersion {
                    integrate(detail, sent: nil)
                } else {
                    scheduleSave()
                }
            } else if editorContent == nil {
                baseVersion = detail.artifact.version
                baseContent = detail.content
                editorContent = detail.content
                phase = .ready
                updateDirty()
            } else {
                phase = .ready
                if detail.artifact.version > baseVersion { integrate(detail, sent: nil) }
            }
            loadEditor()
            artifacts.apply(detail.artifact)
        } catch {
            if (error as? APIError)?.status == 404 {
                markGone()
            } else if editorContent != nil {
                phase = .ready
                loadEditor()
            } else {
                phase = .failed(AppStore.describe(error))
            }
        }
    }


    func attach(_ webView: WKWebView) {
        self.webView = webView
    }

    func detach(_ webView: WKWebView) {
        guard self.webView === webView || self.webView == nil else { return }
        let loaded = editorLoaded && self.webView === webView
        self.webView = nil
        editorReady = false
        editorLoaded = false
        pushing = false
        if loaded { reportDetached(webView) }
    }

    private func reportDetached(_ webView: WKWebView) {
        detachReport = true
        webView.evaluateJavaScript("window.pinguEditor.report()") { value, _ in
            MainActor.assumeIsolated {
                withExtendedLifetime(webView) {}
                self.detachReport = false
                let dict = value as? [String: Any]
                if let markdown = dict?["markdown"] as? String, let seq = dict?["seq"] as? Int {
                    self.adoptDetached(markdown, seq: seq)
                }
                self.artifacts.releaseIfIdle(self)
            }
        }
    }

    private func adoptDetached(_ markdown: String, seq: Int) {
        guard webView == nil, seq > editorSeq, phase == .ready else { return }
        editorSeq = seq
        editorContent = markdown
        updateDirty()
        note("detached report \(markdown.utf8.count)b seq=\(seq) dirty=\(dirty)")
        persistLocal()
        guard !retired else { return }
        if incoming != nil {
            pumpIncoming()
        } else {
            Task { await save() }
        }
    }

    func editorReady(in webView: WKWebView) {
        self.webView = webView
        editorReady = true
        editorLoaded = false
        editorSeq = 0
        pushing = false
        note("ready")
        loadEditor()
    }

    func editorTerminated(_ webView: WKWebView) {
        guard self.webView === webView else { return }
        note("content process ended, reloading")
        editorReady = false
        editorLoaded = false
        pushing = false
        contentShown = false
        webView.reload()
    }

    private func loadEditor() {
        guard editorReady, !editorLoaded, !pushing, phase == .ready, let webView else { return }
        let text = editorContent ?? baseContent
        note("setContent v\(baseVersion) \(text.utf8.count)b")
        pushing = true
        webView.evaluateJavaScript(Self.setContentJS(text, version: baseVersion, preserveCursor: false, expectSeq: nil)) { [weak self] value, _ in
            MainActor.assumeIsolated {
                guard let self, self.webView === webView else { return }
                self.pushing = false
                guard let reply = value as? [String: Any], reply["ok"] as? Bool == true else {
                    self.note("setContent failed")
                    return
                }
                self.editorLoaded = true
                self.editorSeq = reply["seq"] as? Int ?? 0
                if !self.contentShown { self.contentShown = true }
                self.pumpIncoming()
                self.scheduleSave()
            }
        }
    }

    func editorChanged(_ markdown: String, seq: Int) {
        report(markdown, seq: seq)
    }

    private func report(_ markdown: String, seq: Int) {
        guard editorLoaded, seq > editorSeq else { return }
        editorSeq = seq
        editorContent = markdown
        updateDirty()
        note("changed \(markdown.utf8.count)b seq=\(seq) dirty=\(dirty)")
        if incoming != nil {
            pumpIncoming()
        } else {
            scheduleSave()
        }
    }

    private func updateDirty() {
        let value = (editorContent ?? baseContent) != baseContent
        if dirty != value { dirty = value }
    }

    func flush() {
        Task { await flushNow() }
    }

    func flushNow() async {
        if editorLoaded, let webView {
            let reply: (String, Int)? = await withCheckedContinuation { continuation in
                webView.evaluateJavaScript("window.pinguEditor.report()") { value, _ in
                    let dict = value as? [String: Any]
                    if let markdown = dict?["markdown"] as? String, let seq = dict?["seq"] as? Int {
                        continuation.resume(returning: (markdown, seq))
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let (markdown, seq) = reply {
                if editorLoaded { report(markdown, seq: seq) } else { adoptDetached(markdown, seq: seq) }
            }
        }
        persistLocal()
        await save()
        artifacts.releaseIfIdle(self)
    }


    private func scheduleSave() {
        saveTimer?.cancel()
        guard dirty, conflict == nil, incoming == nil, !retired, phase == .ready else { return }
        saveTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled, let self else { return }
            self.saveTimer = nil
            await self.save()
        }
    }

    func save() async {
        guard !retired, phase == .ready, conflict == nil, incoming == nil, !pushing,
              let content = editorContent, content != baseContent else { return }
        if saving {
            saveAgain = true
            return
        }
        saveTimer?.cancel()
        saving = true
        let base = baseVersion
        persistLocal()
        note("put base=\(base) \(content.utf8.count)b")
        let result: APIClient.ArtifactSave
        do {
            result = try await api.saveArtifact(artifactID, content: content, baseVersion: base)
        } catch {
            saving = false
            note("save failed \(AppStore.describe(error))")
            guard !retired else { return }
            let status = (error as? APIError)?.status ?? 0
            if status == 404 {
                markGone()
                return
            }
            lastError = AppStore.describe(error)
            updateDirty()
            if !(400..<500).contains(status) || status == 408 || status == 429 { retryLater() }
            return
        }
        saving = false
        switch result {
        case .saved(let detail):
            note("saved v\(detail.artifact.version) merged=\(detail.merged == true)")
            lastError = nil
            if retired {
                if detail.merged != true, detail.content == content, editorContent == content { ArtifactLocalCopies.write(nil, server: server, id: artifactID) }
                return
            }
            if detail.merged == true {
                integrate(detail, sent: content)
            } else if detail.artifact.version >= baseVersion {
                baseVersion = detail.artifact.version
                baseContent = detail.content
            }
            artifacts.apply(detail.artifact)
        case .conflict(let current):
            note("conflict server v\(current.artifact.version)")
            guard !retired else { return }
            conflict = current
            persistLocal()
            artifacts.apply(current.artifact)
        }
        updateDirty()
        afterSave()
    }

    private func afterSave() {
        if idle {
            ArtifactLocalCopies.write(nil, server: server, id: artifactID)
            artifacts.releaseIfIdle(self)
        }
        guard conflict == nil, incoming == nil, !pushing else { return }
        if let latest = artifacts.artifact(artifactID), latest.version > baseVersion {
            serverChanged(latest)
        } else if saveAgain || dirty {
            saveAgain = false
            scheduleSave()
        }
    }

    private func retryLater() {
        saveTimer?.cancel()
        saveTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            self.saveTimer = nil
            await self.save()
        }
    }

    func markGone(deleted: Bool = false) {
        note("gone")
        saveTimer?.cancel()
        incoming = nil
        phase = .gone
        if deleted { ArtifactLocalCopies.write(nil, server: server, id: artifactID) }
    }

    func retire() {
        guard !retired else { return }
        persistLocal()
        retired = true
        saveTimer?.cancel()
        incoming = nil
    }


    func serverChanged(_ artifact: Artifact) {
        guard !retired, phase == .ready, artifact.version > baseVersion, !saving, !pushing, incoming == nil, !reloading else { return }
        note("server v\(artifact.version)")
        Task { await reload() }
    }

    private func reload() async {
        reloading = true
        let detail = try? await api.artifact(artifactID)
        reloading = false
        guard let detail, !retired, !saving, detail.artifact.version > baseVersion else { return }
        if conflict != nil {
            conflict = detail
            return
        }
        integrate(detail, sent: nil)
    }

    private func integrate(_ detail: ArtifactDetail, sent: String?) {
        guard !retired, detail.artifact.version > baseVersion || sent != nil else { return }
        if let pending = incoming, detail.artifact.version < pending.detail.artifact.version || (detail.artifact.version == pending.detail.artifact.version && sent == nil) { return }
        incoming = (detail, sent)
        saveTimer?.cancel()
        pumpIncoming()
    }

    private func pumpIncoming() {
        guard !pushing, let (detail, sent) = incoming else { return }
        guard detail.artifact.version > baseVersion || sent != nil else {
            incoming = nil
            return
        }
        let ancestor = sent ?? baseContent
        let ours = editorContent ?? baseContent
        let result: String
        if ours == ancestor {
            result = detail.content
        } else if let merged = ArtifactMerge.merge3(base: ancestor, ours: ours, theirs: detail.content) {
            result = merged
            note("merged locally v\(detail.artifact.version) \(merged.utf8.count)b")
        } else {
            note("conflict locally v\(detail.artifact.version)")
            incoming = nil
            conflict = detail
            persistLocal()
            return
        }
        guard editorLoaded, let webView else {
            incoming = nil
            accept(detail, text: result)
            return
        }
        pushing = true
        let expect = editorSeq
        note("setContent v\(detail.artifact.version) \(result.utf8.count)b expect=\(expect)")
        webView.evaluateJavaScript(Self.setContentJS(result, version: detail.artifact.version, preserveCursor: true, expectSeq: expect)) { [weak self] value, _ in
            MainActor.assumeIsolated {
                guard let self, self.webView === webView else { return }
                self.pushing = false
                let reply = value as? [String: Any]
                if reply?["ok"] as? Bool == true {
                    self.editorSeq = reply?["seq"] as? Int ?? self.editorSeq
                    if self.incoming?.detail.artifact.version == detail.artifact.version, self.incoming?.sent == sent { self.incoming = nil }
                    self.accept(detail, text: reply?["markdown"] as? String ?? result)
                    self.pumpIncoming()
                } else if let markdown = reply?["markdown"] as? String, let seq = reply?["seq"] as? Int {
                    self.note("refused: typing not yet reported (seq \(seq))")
                    self.report(markdown, seq: seq)
                    self.pumpIncoming()
                } else {
                    self.note("setContent failed")
                }
            }
        }
    }

    private func accept(_ detail: ArtifactDetail, text: String) {
        baseVersion = detail.artifact.version
        baseContent = detail.content
        editorContent = text
        updateDirty()
        if !contentShown, editorLoaded { contentShown = true }
        if dirty {
            scheduleSave()
        } else if idle {
            ArtifactLocalCopies.write(nil, server: server, id: artifactID)
            artifacts.releaseIfIdle(self)
        }
        if let latest = artifacts.artifact(artifactID), latest.version > baseVersion { serverChanged(latest) }
    }


    func useTheirs() {
        guard let current = conflict else { return }
        conflict = nil
        note("use theirs v\(current.artifact.version)")
        baseVersion = current.artifact.version
        baseContent = current.content
        editorContent = current.content
        updateDirty()
        ArtifactLocalCopies.write(nil, server: server, id: artifactID)
        artifacts.apply(current.artifact)
        guard editorLoaded, let webView else { return }
        pushing = true
        webView.evaluateJavaScript(Self.setContentJS(current.content, version: current.artifact.version, preserveCursor: true, expectSeq: nil)) { [weak self] value, _ in
            MainActor.assumeIsolated {
                guard let self, self.webView === webView else { return }
                self.pushing = false
                if let seq = (value as? [String: Any])?["seq"] as? Int { self.editorSeq = seq }
                self.pumpIncoming()
            }
        }
    }

    func keepMine() {
        guard let current = conflict else { return }
        conflict = nil
        baseVersion = current.artifact.version
        baseContent = current.content
        updateDirty()
        note("keep mine over v\(current.artifact.version)")
        Task { await save() }
    }


    func persistLocal() {
        let content = editorContent ?? baseContent
        guard phase == .ready, content != baseContent || conflict != nil else { return }
        ArtifactLocalCopies.write(ArtifactLocalCopies.Copy(baseVersion: baseVersion, baseContent: baseContent, content: content, savedAt: Date()),
                                  server: server, id: artifactID)
    }

    #if DEBUG
    func debugInsert(_ text: String) {
        if text.hasPrefix("slow:") {
            let characters = Array(text.dropFirst(5))
            Task { [weak self] in
                for character in characters {
                    self?.webView?.evaluateJavaScript("window.pinguEditor.debugInsert(\(Self.jsString(String(character))))", completionHandler: nil)
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
            return
        }
        webView?.evaluateJavaScript("window.pinguEditor.debugInsert(\(Self.jsString(text)))")
    }

    func debugKillContentProcess() {
        guard let webView, webView.responds(to: NSSelectorFromString("_webProcessIdentifier")),
              let pid = (webView.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value, pid > 0 else { return }
        note("debug: kill content process \(pid)")
        kill(pid, SIGKILL)
    }

    func debugState() -> [String: Any] {
        [
            "id": artifactID, "phase": "\(phase)", "baseVersion": baseVersion, "dirty": dirty, "saving": saving,
            "conflict": conflict.map { $0.artifact.version } as Any, "editorReady": editorReady, "editorLoaded": editorLoaded,
            "editorSeq": editorSeq, "pushing": pushing, "incoming": incoming.map { $0.detail.artifact.version } as Any,
            "editorBytes": editorContent?.utf8.count ?? -1, "editorTail": String((editorContent ?? "").suffix(240)),
            "lastError": lastError as Any, "server": server,
            "localCopy": ArtifactLocalCopies.read(server: server, id: artifactID).map { "base=\($0.baseVersion) \($0.content.utf8.count)b" } as Any,
            "events": Array(debugEvents.suffix(80)),
        ]
    }
    #endif

    static func setContentJS(_ text: String, version: Int, preserveCursor: Bool, expectSeq: Int?) -> String {
        let expect = expectSeq.map { ", expectSeq: \($0)" } ?? ""
        return "window.pinguEditor.setContent(\(jsString(text)), \(version), {preserveCursor: \(preserveCursor)\(expect)})"
    }

    static func jsString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]), var json = String(data: data, encoding: .utf8) else { return "\"\"" }
        json = String(json.dropFirst().dropLast())
        return json.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}


@MainActor
final class ArtifactEditorBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    weak var model: ArtifactEditorModel?

    init(model: ArtifactEditorModel) {
        self.model = model
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            if let webView = message.webView { model?.editorReady(in: webView) }
        case "changed":
            if let markdown = body["markdown"] as? String, let seq = body["seq"] as? Int { model?.editorChanged(markdown, seq: seq) }
        default:
            break
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        model?.editorTerminated(webView)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url else { return .allow }
        #if DEBUG
        if DebugLog.enabled {
            DebugLog.note("openURL", ["url": url.absoluteString])
            return .cancel
        }
        #endif
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        await UIApplication.shared.open(url)
        #endif
        return .cancel
    }
}

@MainActor
struct ArtifactEditorWebView {
    let model: ArtifactEditorModel

    func makeCoordinator() -> ArtifactEditorBridge { ArtifactEditorBridge(model: model) }

    private func makeWebView(_ coordinator: ArtifactEditorBridge) -> WKWebView {
        let controller = WKUserContentController()
        controller.add(coordinator, name: "pinguEditor")
        #if os(macOS)
        let platform = "mac"
        #else
        let platform = "ios"
        #endif
        let setup = "document.documentElement.dataset.platform = '\(platform)';"
        controller.addUserScript(WKUserScript(source: setup, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        #if DEBUG
        webView.isInspectable = true
        #endif
        #if os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        #else
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.keyboardDismissMode = .interactive
        #endif
        model.attach(webView)
        if let url = Bundle.main.url(forResource: "PinguEditor", withExtension: "html") {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return webView
    }

    fileprivate static func dismantle(_ webView: WKWebView, coordinator: ArtifactEditorBridge) {
        coordinator.model?.detach(webView)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "pinguEditor")
    }
}

#if os(macOS)
extension ArtifactEditorWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateNSView(_ webView: WKWebView, context: Context) {}
    static func dismantleNSView(_ webView: WKWebView, coordinator: ArtifactEditorBridge) { dismantle(webView, coordinator: coordinator) }
}
#else
extension ArtifactEditorWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateUIView(_ webView: WKWebView, context: Context) {}
    static func dismantleUIView(_ webView: WKWebView, coordinator: ArtifactEditorBridge) { dismantle(webView, coordinator: coordinator) }
}
#endif
