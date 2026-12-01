#if DEBUG
import AppKit
import ImageIO

/// Checks of the capture shortcut's pure parts, run through the `capturecheck` debug hook
/// (there's no test target). Returns one line per failure; empty means everything passed.
enum CaptureSelfCheck {
    static func run() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ name: String) { if !condition { failures.append(name) } }

        // Chord detector. Samples are (flags, seconds).
        let ls = ChordDetector.leftShift, rs = ChordDetector.rightShift
        let (lo, ro) = CaptureKeyPair.option.masks, (lc, rc) = CaptureKeyPair.control.masks
        func fires(_ samples: [(UInt64, TimeInterval)], pair: CaptureKeyPair = .option) -> [Int] {
            var detector = ChordDetector(pair: pair)
            return samples.indices.filter { detector.update(flags: samples[$0].0, now: samples[$0].1) }
        }
        let idle: [(UInt64, TimeInterval)] = (0..<12).map { (0, TimeInterval($0) * 0.05) }   // 0.0 ... 0.55 s: armed
        expect(fires(idle + [(lo | ro, 1.0)]) == [12], "both Options fire on the rising edge")
        expect(fires(idle + [(lo, 1.0), (lo | ro, 1.05)]) == [13], "fires when the second key lands, not before")
        expect(fires(idle + [(lo, 1.0), (ro, 1.05), (lo, 1.1)]).isEmpty, "never both at once: no fire")
        expect(fires(idle + [(lo | ro | ls, 1.0)]).isEmpty, "a Shift down: no fire (T3's chord)")
        expect(fires(idle + [(ls | rs | lo, 1.0)]).isEmpty, "Shift + Shift + Option: no fire")
        expect(fires(idle + [(lo | ro | rs, 1.0), (lo | ro, 1.05)]).isEmpty, "letting go of Shift with the pair held doesn't fire")
        expect(fires(idle + [(lo | ro, 1.0), (lo | ro, 1.05), (lo | ro, 3.0)]) == [12], "holding fires once")
        expect(fires(idle + [(lo | ro, 1.0), (lo, 1.05), (lo | ro, 1.1)]) == [12], "letting go of one key and pressing it again doesn't re-fire")
        expect(fires(idle + [(lo | ro, 1.0), (0, 1.05), (lo | ro, 1.2)]) == [12], "re-press inside the quiet period is ignored")
        expect(fires(idle + [(lo | ro, 1.0), (0, 1.05), (0, 1.3), (0, 1.6), (lo | ro, 1.7)]) == [12, 16], "re-press after release plus the quiet period fires again")
        expect(fires([(lo | ro, 0.0)]).isEmpty, "pair already held at start doesn't fire")
        expect(fires(idle + [(lo | ro | 0x100000, 1.0)]) == [12], "other modifiers (Command) don't matter")
        expect(fires(idle + [(lc | rc, 1.0)], pair: .control) == [12], "Control pair fires when chosen")
        expect(fires(idle + [(lo | ro, 1.0)], pair: .control).isEmpty, "Option pair doesn't fire when Control is chosen")
        expect(fires(idle + [(lc | rc, 1.0)]).isEmpty, "Control pair doesn't fire when Option is chosen")

        // Window choice. The list is front to back.
        func window(_ id: CGWindowID, _ pid: pid_t, layer: Int = 0, alpha: Double = 1, size: CGFloat = 800) -> WindowInfo {
            WindowInfo(id: id, pid: pid, ownerName: "app\(pid)", title: "w\(id)", layer: layer, alpha: alpha, bounds: CGRect(x: 0, y: 0, width: size, height: size))
        }
        let list = [window(1, 10, layer: 25), window(2, 99), window(3, 20), window(4, 10, alpha: 0), window(5, 10), window(6, 30, size: 20)]
        expect(WindowPicker.pick(from: list, frontPID: 10, ownPID: 99)?.id == 5, "front app's topmost normal window (skips overlays and invisible)")
        expect(WindowPicker.pick(from: list, frontPID: 99, ownPID: 99)?.id == 2, "Pingu in front: Pingu's own topmost window")
        expect(WindowPicker.pick(from: [window(7, 99, layer: 25), window(8, 99, size: 20), window(3, 20)], frontPID: 99, ownPID: 99)?.id == 3, "Pingu in front with only overlays or tiny windows: topmost of another app")
        expect(WindowPicker.pick(from: list.filter { $0.pid != 99 }, frontPID: 99, ownPID: 99)?.id == 3, "Pingu in front but minimised: topmost window of another app")
        expect(WindowPicker.pick(from: [window(8, 99), window(2, 99), window(3, 20)], frontPID: 99, ownPID: 99)?.id == 8, "Pingu in front with two windows: the upper one")
        expect(WindowPicker.pick(from: [window(2, 99), window(3, 10)], frontPID: 10, ownPID: 99)?.id == 3, "other app in front, Pingu's window above it: still that app's window")
        expect(WindowPicker.pick(from: list, frontPID: 77, ownPID: 99)?.id == 3, "front app without a window: topmost of another app, not Pingu's")
        expect(WindowPicker.pick(from: list, frontPID: nil, ownPID: 99)?.id == 3, "no front app: topmost of another app")
        expect(WindowPicker.pick(from: [window(2, 99)], frontPID: 99, ownPID: 99)?.id == 2, "only Pingu's window, Pingu in front: that window")
        expect(WindowPicker.pick(from: [window(3, 20), window(2, 99)], frontPID: 99, ownPID: 99)?.id == 3, "Pingu in front but another app's window above it (menu bar extra, Pingu buried): that window")
        expect(WindowPicker.pick(from: [window(3, 20), window(2, 99), window(8, 99)], frontPID: 99, ownPID: 99)?.id == 3, "Pingu in front, buried under another app with two windows: still the other app's")
        expect(WindowPicker.pick(from: [window(2, 99)], frontPID: 10, ownPID: 99) == nil, "only Pingu's window, another app in front: nothing, so the screen")
        expect(WindowPicker.pick(from: [], frontPID: nil, ownPID: 99) == nil, "no windows: nothing")

        // Compression.
        func canvas(_ width: Int, _ height: Int) -> CGImage? {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
            context?.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
            return context?.makeImage()
        }
        func decodedSize(_ data: Data) -> CGSize? {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
            return CGSize(width: w, height: h)
        }
        if let big = canvas(4000, 2500), let out = ImageCompressor.jpeg(from: big) {
            expect(out.size == CGSize(width: 2000, height: 1250) && decodedSize(out.data) == out.size, "4000x2500 shrinks to 2000x1250 and decodes")
            expect(out.data.starts(with: [0xFF, 0xD8]), "output is a JPEG")
        } else { failures.append("compress large image") }
        if let tall = canvas(1000, 4000), let out = ImageCompressor.jpeg(from: tall) {
            expect(out.size == CGSize(width: 500, height: 2000), "tall image: longest side is 2000")
        } else { failures.append("compress tall image") }
        if let small = canvas(640, 480), let out = ImageCompressor.jpeg(from: small) {
            expect(out.size == CGSize(width: 640, height: 480), "small image isn't enlarged")
        } else { failures.append("compress small image") }

        // Note and text file.
        var context = CaptureContext(appName: "Safari", windowTitle: "Pingu — notes", url: "https://example.com/a")
        expect(context.draftNote == "Screenshot of Safari: “Pingu — notes”\nhttps://example.com/a", "note with title and URL")
        context.windowTitle = "Safari"
        context.url = nil
        expect(context.draftNote == "Screenshot of Safari", "note drops a title that repeats the app name")
        expect(context.textFile(stamp: "12.54.19") == nil, "no text, no file")
        context.text = "Hello"
        expect(context.textFile(stamp: "12.54.19").map { String(decoding: $0.data, as: UTF8.self).contains("Hello") && $0.mime == "text/markdown" && $0.name == "Window text 12.54.19.md" } == true, "text becomes a Markdown file")
        return failures
    }
}
#endif
