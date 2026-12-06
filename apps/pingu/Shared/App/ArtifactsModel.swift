import CryptoKit
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

@Observable
@MainActor
final class ArtifactsModel {
    private(set) var list: [Artifact] = []
    private(set) var loaded = false
    private(set) var error: String?
    private(set) var unsupported = false
    var selection: String?
    var chatShown = false
    @ObservationIgnored weak var openEditor: ArtifactEditorModel?
    @ObservationIgnored private var editors: [String: ArtifactEditorModel] = [:]
    var naming = false
    @ObservationIgnored var api: () -> APIClient = { AppStore.shared.api }
    @ObservationIgnored var server: () -> String = { AppStore.shared.serverURLString }
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    func artifact(_ id: String) -> Artifact? { list.first { $0.id == id } }

    func load() async {
        if let loadTask { return await loadTask.value }
        let api = self.api()
        let task = Task { @MainActor in
            do {
                let fetched = try await api.artifacts()
                list = fetched.sorted { $0.updatedAt > $1.updatedAt }
                error = nil
                unsupported = false
            } catch {
                if (error as? APIError)?.status == 404 { unsupported = true }
                self.error = AppStore.describe(error)
            }
            loaded = true
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    func editor(for id: String) -> ArtifactEditorModel {
        if let editor = editors[id], !editor.retired { return editor }
        let editor = ArtifactEditorModel(artifactID: id, api: api(), server: server())
        editors[id] = editor
        return editor
    }

    func releaseIfIdle(_ editor: ArtifactEditorModel) {
        guard !editor.visible, editor.idle || editor.phase == .gone, editors[editor.artifactID] === editor else { return }
        editors[editor.artifactID] = nil
    }

    func flushAll() async {
        for editor in Array(editors.values) {
            editor.persistLocal()
            await editor.flushNow()
        }
    }

    func persistAll() {
        for editor in editors.values { editor.persistLocal() }
    }

    var hasEditors: Bool { !editors.isEmpty }

    func flushAll(within seconds: Double) async {
        guard hasEditors else { return }
        persistAll()
        let (finished, finish) = AsyncStream<Void>.makeStream()
        Task { await self.flushAll(); finish.yield() }
        Task { try? await Task.sleep(for: .seconds(seconds)); finish.yield() }
        for await _ in finished { break }
    }

    func flushInBackground() {
        guard hasEditors else { return }
        #if os(iOS)
        var task = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(withName: "Artifact saves") { MainActor.assumeIsolated { end() } }
        Task {
            await flushAll(within: 20)
            end()
        }
        #else
        Task { await flushAll(within: 20) }
        #endif
    }

    func reset() {
        for editor in editors.values { editor.retire() }
        editors = [:]
        list = []
        loaded = false
        error = nil
        unsupported = false
        selection = nil
        chatShown = false
    }

    func apply(_ artifact: Artifact) {
        if artifact.archived {
            list.removeAll { $0.id == artifact.id }
        } else if let index = list.firstIndex(where: { $0.id == artifact.id }) {
            guard list[index].version <= artifact.version else { return }
            list[index] = artifact
        } else {
            list.append(artifact)
        }
        list.sort { $0.updatedAt > $1.updatedAt }
        editors[artifact.id]?.serverChanged(artifact)
    }

    func remove(_ id: String) {
        if let editor = editors[id] {
            editor.markGone(deleted: true)
            releaseIfIdle(editor)
        }
        list.removeAll { $0.id == id }
        if selection == id { selection = nil }
    }

    func create(title: String) async -> Artifact? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            let detail = try await api().createArtifact(ArtifactCreateBody(title: trimmed, bot: PinguDefaults.chiefOfStaff, content: ""))
            apply(detail.artifact)
            selection = detail.artifact.id
            return detail.artifact
        } catch {
            AppStore.shared.showToast("Couldn't create the artifact: \(AppStore.describe(error))")
            return nil
        }
    }
}

extension ArtifactsModel {
    func chatStarted(_ artifactID: String, threadID: String) {
        guard let index = list.firstIndex(where: { $0.id == artifactID }), list[index].chatThreadId == nil else { return }
        list[index].chatThreadId = threadID
    }
}

enum ArtifactLocalCopies {
    struct Copy: Codable {
        var baseVersion: Int
        var baseContent: String
        var content: String
        var savedAt: Date
    }

    #if DEBUG
    private static let prefix = "pingu-test-artifact-edits-"
    #else
    private static let prefix = "pingu-artifact-edits-"
    #endif

    private static func fileURL(server: String) -> URL? {
        let hash = SHA256.hash(data: Data(ThreadCache.key(server).utf8))
        let id = hash.prefix(8).map { String(format: "%02x", $0) }.joined()
        return ThreadCache.folderFile("\(prefix)\(id).json")
    }

    private static func readAll(_ url: URL) -> [String: Copy] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: Copy].self, from: data)) ?? [:]
    }

    static func read(server: String, id: String) -> Copy? {
        guard let url = fileURL(server: server) else { return nil }
        return readAll(url)[id]
    }

    static func write(_ copy: Copy?, server: String, id: String) {
        guard let url = fileURL(server: server) else { return }
        var all = readAll(url)
        guard all[id] != nil || copy != nil else { return }
        all[id] = copy
        if all.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

enum ArtifactMerge {
    private static let maxCells = 16_000_000

    static func merge3(base: String, ours: String, theirs: String) -> String? {
        if ours == theirs { return ours }
        if ours == base { return theirs }
        if theirs == base { return ours }
        var ids: [Substring: Int] = [:]
        func lines(_ text: String) -> [Int] {
            text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { scalars in
                let line = Substring(scalars)
                if let id = ids[line] { return id }
                let id = ids.count
                ids[line] = id
                return id
            }
        }
        let b = lines(base), o = lines(ours), t = lines(theirs)
        var names = [Substring](repeating: "", count: ids.count)
        for (line, id) in ids { names[id] = line }
        guard let toOurs = match(b, o), let toTheirs = match(b, t) else { return nil }
        var out: [Int] = []
        var pb = 0, po = 0, pt = 0
        for i in 0...b.count {
            let anchored = i == b.count || (toOurs[i] >= 0 && toTheirs[i] >= 0)
            guard anchored else { continue }
            let no = i == b.count ? o.count : toOurs[i]
            let nt = i == b.count ? t.count : toTheirs[i]
            let cb = b[pb..<i], co = o[po..<no], ct = t[pt..<nt]
            if co.elementsEqual(cb) {
                out.append(contentsOf: ct)
            } else if ct.elementsEqual(cb) || co.elementsEqual(ct) {
                out.append(contentsOf: co)
            } else {
                return nil
            }
            if i < b.count { out.append(b[i]) }
            pb = i + 1; po = no + 1; pt = nt + 1
        }
        return out.map { String(names[$0]) }.joined(separator: "\n")
    }

    private static func match(_ a: [Int], _ b: [Int]) -> [Int]? {
        var match = [Int](repeating: -1, count: a.count)
        var start = 0
        while start < a.count, start < b.count, a[start] == b[start] {
            match[start] = start
            start += 1
        }
        var endA = a.count, endB = b.count
        while endA > start, endB > start, a[endA - 1] == b[endB - 1] {
            endA -= 1
            endB -= 1
            match[endA] = endB
        }
        let n = endA - start, m = endB - start
        if n == 0 || m == 0 { return match }
        if (n + 1) * (m + 1) > maxCells { return nil }
        let width = m + 1
        var table = [UInt32](repeating: 0, count: (n + 1) * width)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i * width + j] = a[start + i] == b[start + j]
                    ? table[(i + 1) * width + j + 1] + 1
                    : max(table[(i + 1) * width + j], table[i * width + j + 1])
            }
        }
        var i = 0, j = 0
        while i < n, j < m {
            if a[start + i] == b[start + j] {
                match[start + i] = start + j
                i += 1
                j += 1
            } else if table[(i + 1) * width + j] >= table[i * width + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return match
    }
}
