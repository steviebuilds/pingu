import AVFoundation
import CoreTransferable
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

#if DEBUG
extension Notification.Name {
    static let pinguDebugAttachVideo = Notification.Name("PinguDebugAttachVideo")
}
#endif

struct PendingVideo: Hashable, Sendable {
    var file: URL
    var durationSec: Double = 0
    var width = 0
    var height = 0
    var size: Int64 = 0
    var poster: Data?
    var compress = true
}

struct UploadProgress: Equatable, Sendable {
    var compressing = false
    var fraction = 0.0
}

struct PreparedVideo: Sendable {
    var file: URL
    var name: String
    var mime: String
    var sha256: String
    var video: VideoPayload
    var size: Int64
}

struct VideoUpload: Sendable {
    var prepared: PreparedVideo
    var compress: Bool
    var uploadID: String?

    func reusable(for video: PendingVideo) -> Bool {
        compress == video.compress && FileManager.default.fileExists(atPath: prepared.file.path)
    }
}

struct VideoCompressFailed: LocalizedError {
    var name: String

    var errorDescription: String? { "Couldn't compress \(name). Turn Compress off to send the original." }
}

enum VideoImport {
    static let maxBytes: Int64 = 4 * 1024 * 1024 * 1024

    static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("PinguVideos", isDirectory: true)
    }

    static func isVideo(_ type: UTType?) -> Bool { type?.conforms(to: .movie) == true }

    static func mime(for file: URL) -> String {
        UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "video/quicktime"
    }

    static func copyIn(_ url: URL, name: String? = nil) -> URL? {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = folder.appendingPathComponent(AttachmentPreview.fileName(name: name ?? url.lastPathComponent, mime: mime(for: url)))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: file)
            return file
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
    }

    static func importSync(_ url: URL) -> PendingAttachment? {
        guard let copy = copyIn(url) else { return nil }
        return pending(copy, video: PendingVideo(file: copy, size: fileSize(copy)))
    }

    static func attachment(for file: URL) async -> PendingAttachment {
        pending(file, video: await describe(file))
    }

    static func described(_ attachments: [PendingAttachment]) async -> [PendingAttachment] {
        var out: [PendingAttachment] = []
        for attachment in attachments {
            guard let video = attachment.video, video.durationSec == 0, video.poster == nil else {
                out.append(attachment)
                continue
            }
            var filled = attachment
            var described = await describe(video.file)
            described.compress = video.compress
            filled.video = described
            out.append(filled)
        }
        return out
    }

    private static func pending(_ file: URL, video: PendingVideo) -> PendingAttachment {
        .video(video, name: file.lastPathComponent, mime: mime(for: file))
    }

    static func fileSize(_ file: URL) -> Int64 {
        Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    static func describe(_ file: URL) async -> PendingVideo {
        var video = PendingVideo(file: file, size: fileSize(file))
        let asset = AVURLAsset(url: file)
        if let duration = try? await asset.load(.duration), duration.isNumeric { video.durationSec = duration.seconds }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let shown = CGRect(origin: .zero, size: natural).applying(transform)
            video.width = Int(abs(shown.width).rounded())
            video.height = Int(abs(shown.height).rounded())
        }
        video.poster = await frame(asset, at: video.durationSec)
        return video
    }

    static func frame(_ asset: AVAsset, at duration: Double, maxPixel: CGFloat = 480) async -> Data? {
        guard let image = await frameImage(asset, at: duration, maxPixel: maxPixel) else { return nil }
        return ImageNormalizer.encode(image, as: .jpeg, quality: 0.75)
    }

    static func frameImage(_ asset: AVAsset, at duration: Double, maxPixel: CGFloat) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let time = CMTime(seconds: min(1, max(0, duration / 2)), preferredTimescale: 600)
        return try? await generator.image(at: time).image
    }

    static func remove(_ video: PendingVideo) {
        let folder = video.file.deletingLastPathComponent()
        guard folder.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    static func sweep() {
        try? FileManager.default.removeItem(at: root)
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk = try autoreleasepool { try handle.read(upToCount: 4 * 1024 * 1024) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func hash(_ file: URL) async throws -> String {
        let work = Task.detached(priority: .userInitiated) { try sha256(of: file) }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    static func prepare(_ video: PendingVideo, name: String, mime: String, progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedVideo {
        if video.compress {
            let base = (name as NSString).deletingPathExtension.isEmpty ? "video" : (name as NSString).deletingPathExtension
            let output = video.file.deletingLastPathComponent().appendingPathComponent("\(base)-\(UUID().uuidString.prefix(6)).mp4")
            let shown: VideoCompressor.Output
            do {
                shown = try await VideoCompressor.compress(video.file, to: output, progress: progress)
            } catch {
                try? FileManager.default.removeItem(at: output)
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                VideoLog.note("video.compress.failed", ["error": "\(error)"])
                throw VideoCompressFailed(name: name)
            }
            let size = fileSize(output)
            guard size > 0 else {
                try? FileManager.default.removeItem(at: output)
                VideoLog.note("video.compress.failed", ["error": "empty output"])
                throw VideoCompressFailed(name: name)
            }
            if size < video.size {
                do {
                    let digest = try await hash(output)
                    VideoLog.note("video.compressed", ["bytes": "\(size)", "from": "\(video.size)", "path": shown.path])
                    return PreparedVideo(file: output, name: base + ".mp4", mime: "video/mp4", sha256: digest,
                                         video: VideoPayload(original: false, durationSec: video.durationSec, width: shown.width, height: shown.height),
                                         size: size)
                } catch {
                    try? FileManager.default.removeItem(at: output)
                    throw error
                }
            }
            try? FileManager.default.removeItem(at: output)
            VideoLog.note("video.compress.bigger", ["bytes": "\(size)", "from": "\(video.size)"])
        }
        try Task.checkCancellation()
        let digest = try await hash(video.file)
        return PreparedVideo(file: video.file, name: name, mime: mime, sha256: digest,
                             video: VideoPayload(original: true, durationSec: video.durationSec, width: video.width, height: video.height),
                             size: video.size)
    }
}

struct PickedMovie: Transferable {
    let file: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            guard let copy = VideoImport.copyIn(received.file) else { throw CocoaError(.fileWriteUnknown) }
            return PickedMovie(file: copy)
        }
    }
}

enum VideoCompressor {
    static let maxPixel = 1280
    static let bitRate = 2_500_000

    struct Output: Sendable {
        var width: Int
        var height: Int
        var path: String
    }

    static func fitted(_ size: CGSize, maxPixel: Int = maxPixel) -> (width: Int, height: Int) {
        let long = max(size.width, size.height)
        guard long > 0 else { return (0, 0) }
        let scale = min(1, CGFloat(maxPixel) / long)
        func even(_ value: CGFloat) -> Int { max(2, Int((value * scale / 2).rounded()) * 2) }
        return (even(size.width), even(size.height))
    }

    static func compress(_ source: URL, to output: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> Output {
        try? FileManager.default.removeItem(at: output)
        do {
            return try await transcode(source, to: output, progress: progress)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            VideoLog.note("video.reader.failed", ["error": "\(error)"])
            try? FileManager.default.removeItem(at: output)
            try Task.checkCancellation()
            return try await export(source, to: output)
        }
    }

    private static func transcode(_ source: URL, to output: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> Output {
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        let (natural, transform, rate) = try await videoTrack.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let target = fitted(natural)

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        videoOut.alwaysCopiesSampleData = false
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: target.width,
            AVVideoHeightKey: target.height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoExpectedSourceFrameRateKey: rate > 0 ? Int(rate.rounded()) : 30,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ] as [String: Any],
        ])
        videoIn.transform = transform
        videoIn.expectsMediaDataInRealTime = false
        guard reader.canAdd(videoOut), writer.canAdd(videoIn) else { throw CocoaError(.featureUnsupported) }
        reader.add(videoOut)
        writer.add(videoIn)

        var audio: (AVAssetReaderTrackOutput, AVAssetWriterInput)?
        if let audioTrack {
            let format = try await audioTrack.load(.formatDescriptions).first
            let stream = format.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            let channels = Int(stream?.mChannelsPerFrame ?? 2)
            guard channels <= 2 else { throw CocoaError(.featureUnsupported) }
            let sampleRate = min(48_000, max(8_000, stream?.mSampleRate ?? 44_100))
            let audioOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: max(1, channels),
                AVSampleRateKey: sampleRate,
                AVEncoderBitRateKey: channels > 1 ? 128_000 : 64_000,
            ])
            audioIn.expectsMediaDataInRealTime = false
            if reader.canAdd(audioOut), writer.canAdd(audioIn) {
                reader.add(audioOut)
                writer.add(audioIn)
                audio = (audioOut, audioIn)
            }
        }

        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        writer.startSession(atSourceTime: .zero)

        let queue = DispatchQueue(label: "pingu.video.compress")
        let pumps = Pumps()
        let halt: @Sendable () -> Void = {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
        }
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await pump(0, videoOut, into: videoIn, reader: reader, pumps: pumps, queue: queue, duration: duration, progress: progress) }
                if let audio {
                    group.addTask { await pump(1, audio.0, into: audio.1, reader: reader, pumps: pumps, queue: queue, duration: 0, progress: nil) }
                }
            }
        } onCancel: {
            pumps.stopAll()
            queue.async(execute: halt)
        }

        if Task.isCancelled || pumps.stopped || reader.status == .cancelled || reader.status == .failed {
            let failure = await withCheckedContinuation { (continuation: CheckedContinuation<Error?, Never>) in
                queue.async {
                    let failure = writer.status == .failed ? writer.error : reader.error
                    halt()
                    continuation.resume(returning: failure)
                }
            }
            if Task.isCancelled { throw CancellationError() }
            throw failure ?? CocoaError(.fileWriteUnknown)
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        progress(1)
        let shown = CGRect(x: 0, y: 0, width: target.width, height: target.height).applying(transform)
        return Output(width: Int(abs(shown.width).rounded()), height: Int(abs(shown.height).rounded()), path: "reader")
    }

    private static func pump(_ index: Int, _ output: AVAssetReaderOutput, into input: AVAssetWriterInput, reader: AVAssetReader, pumps: Pumps,
                             queue: DispatchQueue, duration: Double, progress: (@Sendable (Double) -> Void)?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            guard pumps.park(index, continuation) else { return }
            let reported = Reported()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData, !pumps.stopped {
                    guard let buffer = output.copyNextSampleBuffer() else {
                        if reader.status == .failed {
                            pumps.stopAll()
                        } else {
                            input.markAsFinished()
                            pumps.finish(index)
                        }
                        return
                    }
                    if let progress, duration > 0 {
                        let fraction = min(0.99, CMSampleBufferGetPresentationTimeStamp(buffer).seconds / duration)
                        if fraction - reported.value >= 0.01 {
                            reported.value = fraction
                            progress(fraction)
                        }
                    }
                    if !input.append(buffer) {
                        pumps.stopAll()
                        return
                    }
                }
            }
        }
    }

    private static func export(_ source: URL, to output: URL) async throws -> Output {
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1280x720) else {
            throw CocoaError(.featureUnsupported)
        }
        session.shouldOptimizeForNetworkUse = true
        try await session.export(to: output, as: .mp4)
        let exported = AVURLAsset(url: output)
        var shown = CGSize.zero
        if let track = try? await exported.loadTracks(withMediaType: .video).first,
           let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            shown = CGRect(origin: .zero, size: natural).applying(transform).size
        }
        return Output(width: Int(abs(shown.width).rounded()), height: Int(abs(shown.height).rounded()), path: "export")
    }

    private final class Reported: @unchecked Sendable {
        var value = 0.0
    }

    private final class Pumps: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
        private var isStopped = false

        var stopped: Bool { lock.withLock { isStopped } }

        func park(_ index: Int, _ continuation: CheckedContinuation<Void, Never>) -> Bool {
            let parked = lock.withLock {
                if !isStopped { waiting[index] = continuation }
                return !isStopped
            }
            if !parked { continuation.resume() }
            return parked
        }

        func finish(_ index: Int) {
            lock.withLock { waiting.removeValue(forKey: index) }?.resume()
        }

        func stopAll() {
            let parked: [CheckedContinuation<Void, Never>] = lock.withLock {
                isStopped = true
                let parked = Array(waiting.values)
                waiting = [:]
                return parked
            }
            for continuation in parked { continuation.resume() }
        }
    }
}

enum UploadKeepAlive {
    @MainActor
    static func run<T>(_ work: () async throws -> T) async rethrows -> T {
        #if os(iOS)
        let box = TaskBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: "Pingu upload") {
            UIApplication.shared.endBackgroundTask(box.id)
            box.id = .invalid
        }
        defer {
            if box.id != .invalid { UIApplication.shared.endBackgroundTask(box.id) }
        }
        #endif
        return try await work()
    }

    static func whenActive() async {
        #if os(iOS)
        let background = await MainActor.run { UIApplication.shared.applicationState == .background }
        guard background else { return }
        VideoLog.note("upload.waiting", [:])
        for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) { return }
        #endif
    }

    #if os(iOS)
    private final class TaskBox: @unchecked Sendable {
        var id: UIBackgroundTaskIdentifier = .invalid
    }
    #endif
}

extension Double {
    var videoDuration: String {
        let total = Int(self.rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds) : String(format: "%d:%02d", minutes, seconds)
    }
}

enum VideoLog {
    static func note(_ event: String, _ fields: [String: String]) {
        #if DEBUG
        DebugLog.note(event, fields)
        #endif
    }
}
