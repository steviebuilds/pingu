import Foundation

@main
struct UploadCursorTests {
    static func main() {
        var results: [(String, Bool)] = []
        func check(_ name: String, _ ok: Bool) { results.append((name, ok)) }

        let mib: Int64 = 1024 * 1024
        let start = Date(timeIntervalSince1970: 1_000_000)
        var cursor = UploadCursor(size: 20 * mib, chunkBytes: 8 * mib)
        check("plans 8 MiB chunks", cursor.remaining == [0..<8 * mib, 8 * mib..<16 * mib, 16 * mib..<20 * mib])
        check("first chunk", cursor.next == 0..<8 * mib)
        check("200 is accepted", cursor.answer(status: 200, received: 8 * mib, chunk: 0..<8 * mib, at: start) == .accepted)
        check("advances after 200", cursor.next == 8 * mib..<16 * mib)
        check("fraction", abs(cursor.fraction - 0.4) < 0.0001)

        check("409 claim without progress retries",
              cursor.answer(status: 409, received: 8 * mib, chunk: 8 * mib..<16 * mib, at: start) == .retry)
        check("claim retry backs off 1 s", cursor.failures == 1 && cursor.backoff == 1 && cursor.next == 8 * mib..<16 * mib)
        check("409 with an advanced offset resumes",
              cursor.answer(status: 409, received: 12 * mib, chunk: 8 * mib..<16 * mib, at: start) == .resume)
        check("resume clears failures", cursor.next == 12 * mib..<20 * mib && cursor.failures == 0 && cursor.failingSince == nil)

        cursor.failed(at: start)
        cursor.failed(at: start)
        check("backoff doubles", cursor.backoff == 2)
        cursor.sync(received: 13 * mib)
        check("progress after a drop clears failures", cursor.failures == 0 && cursor.next == 13 * mib..<20 * mib)
        cursor.sync(received: 99 * mib)
        check("server offset is clamped to the size", cursor.isComplete && cursor.next == nil)

        var claimed = UploadCursor(size: mib)
        var answers: [UploadCursor.Answer] = []
        for second in 0..<10 {
            answers.append(claimed.answer(status: 409, received: 0, chunk: 0..<mib, at: start + Double(second)))
        }
        check("a 30 s claim doesn't use up the budget in seconds",
              answers.allSatisfy { $0 == .retry } && !claimed.exhausted(at: start + 30))
        check("budget runs out after two minutes of failures", claimed.exhausted(at: start + UploadCursor.retryBudget))

        var offline = UploadCursor(size: mib)
        offline.failed(at: start)
        offline.failed(at: start + 1)
        check("a long gap with few failures isn't exhausted", !offline.exhausted(at: start + 3600))
        for _ in 0..<UploadCursor.minFailures { offline.failed(at: start + 3600) }
        check("enough failures past the budget give up", offline.exhausted(at: start + 3600))
        check("backoff caps at 8 s", offline.backoff == 8)

        var transient = UploadCursor(size: 2 * mib, chunkBytes: mib)
        check("5xx, 408 and 429 retry", transient.answer(status: 503, received: nil, chunk: 0..<mib, at: start) == .retry
              && transient.answer(status: 429, received: nil, chunk: 0..<mib, at: start) == .retry
              && transient.answer(status: 408, received: nil, chunk: 0..<mib, at: start) == .retry
              && transient.failures == 3)
        check("200 after retries clears the budget", transient.answer(status: 200, received: nil, chunk: 0..<mib, at: start) == .accepted
              && transient.failures == 0 && transient.failingSince == nil && transient.next == mib..<2 * mib)
        check("other 4xx are fatal", transient.answer(status: 422, received: nil, chunk: mib..<2 * mib, at: start) == .fatal
              && transient.answer(status: 413, received: nil, chunk: mib..<2 * mib, at: start) == .fatal
              && transient.answer(status: 404, received: nil, chunk: mib..<2 * mib, at: start) == .fatal)

        check("default chunk is 8 MiB", UploadCursor(size: 1, chunkBytes: nil).chunkBytes == 8 * mib)
        check("zero chunk falls back", UploadCursor(size: 1, chunkBytes: 0).chunkBytes == 8 * mib)
        check("empty file is complete", UploadCursor(size: 0).isComplete && UploadCursor(size: 0).fraction == 1)

        let encoded = (try? JSONEncoder().encode(AttachmentPayload(uploadID: "u1", name: "clip.mp4", mime: "video/mp4",
                                                                    video: VideoPayload(original: false, durationSec: 20, width: 1280, height: 720))))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        check("upload item has no base64", encoded["dataBase64"] == nil && encoded["uploadId"] as? String == "u1"
              && (encoded["video"] as? [String: Any])?["original"] as? Bool == false)

        var failed = 0
        for (name, ok) in results {
            if !ok { failed += 1 }
            print("\(ok ? "PASS" : "FAIL") \(name)")
        }
        if failed > 0 { print("\(failed) failed"); exit(1) }
        print("all passed")
    }
}
