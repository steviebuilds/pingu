import AppKit
import ApplicationServices
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: Choosing the window

/// One entry of the on-screen window list (CGWindowListCopyWindowInfo), which is ordered front to back.
struct WindowInfo: Equatable, Sendable {
    var id: CGWindowID
    var pid: pid_t
    var ownerName: String
    var title: String
    var layer: Int
    var alpha: Double
    var bounds: CGRect

    /// Windows on screen now, frontmost first. Titles are only filled in once Screen Recording is allowed.
    static func onScreen() -> [WindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
            return WindowInfo(
                id: id,
                pid: pid,
                ownerName: entry[kCGWindowOwnerName as String] as? String ?? "",
                title: entry[kCGWindowName as String] as? String ?? "",
                layer: entry[kCGWindowLayer as String] as? Int ?? 0,
                alpha: entry[kCGWindowAlpha as String] as? Double ?? 1,
                bounds: bounds
            )
        }
    }
}

enum WindowPicker {
    static func pick(from windows: [WindowInfo], frontPID: pid_t?, ownPID: pid_t) -> WindowInfo? {
        // Layer 0 is where app windows live; menus, the Dock and overlays sit above it.
        let candidates = windows.filter { $0.layer == 0 && $0.alpha > 0.01 && $0.bounds.width >= 50 && $0.bounds.height >= 50 }
        if let frontPID {
            if frontPID == ownPID {
                if let top = candidates.first, top.pid == ownPID { return top }
            } else if let front = candidates.first(where: { $0.pid == frontPID }) {
                return front
            }
        }
        return candidates.first { $0.pid != ownPID }
    }
}

// MARK: Grabbing the pixels

enum CaptureError: LocalizedError {
    case windowGone
    case notCapturable
    case noDisplay
    case encodeFailed

    /// Whole sentences, shown as they are.
    var errorDescription: String? {
        switch self {
        case .windowGone: "That window closed before it could be captured."
        case .notCapturable: "That window can't be captured."
        case .noDisplay: "No display was found."
        case .encodeFailed: "The picture couldn't be encoded."
        }
    }
}

/// Captures with ScreenCaptureKit: no temporary file, works for windows hidden behind others, and
/// errors reach the caller (`screencapture` just writes a blank picture when permission is missing).
enum ScreenGrabber {
    enum Target {
        case window(CGWindowID)
        case display(CGDirectDisplayID)
    }

    static func image(of target: Target) async throws -> CGImage {
        let filter: SCContentFilter
        switch target {
        case .window(let id):
            var content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            if !content.windows.contains(where: { $0.windowID == id }) {
                content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            }
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                // Still open but not offered for capture: a protected window.
                throw WindowInfo.onScreen().contains(where: { $0.id == id }) ? CaptureError.notCapturable : CaptureError.windowGone
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
        case .display(let id):
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else { throw CaptureError.noDisplay }
            filter = SCContentFilter(display: display, excludingWindows: [])
        }
        let info = SCShareableContent.info(for: filter)
        let scale = CGFloat(info.pointPixelScale)
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int((info.contentRect.width * scale).rounded()))
        configuration.height = max(1, Int((info.contentRect.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    /// The display under the mouse, for when there's no window to capture.
    static func displayUnderMouse() -> CGDirectDisplayID? {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        return (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

// MARK: Shrinking

enum ImageCompressor {
    /// Scales so the longest side is at most `maxPixel` and encodes a JPEG. The picture is
    /// flattened onto white first (JPEG has no transparency, and window corners are rounded).
    static func jpeg(from image: CGImage, maxPixel: Int = 2000, quality: Double = 0.8) -> (data: Data, size: CGSize)? {
        let longest = CGFloat(max(image.width, image.height))
        let scale = min(1, CGFloat(maxPixel) / longest)
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(rect)
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        guard let flattened = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, flattened, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (out as Data, CGSize(width: width, height: height))
    }
}

// MARK: Context

/// What the draft says about the capture, plus the window's text when Accessibility allows reading it.
struct CaptureContext: Sendable {
    static let textLimit = 4000

    var appName: String
    var windowTitle: String
    var url: String?
    var text: String?
    var textTruncated = false

    var draftNote: String {
        var title = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if title == appName { title = "" }
        var note = "Screenshot of \(appName)" + (title.isEmpty ? "" : ": “\(title)”")
        if let url { note += "\n\(url)" }
        return note
    }

    /// The visible text as a small Markdown file, kept out of the draft so the composer stays short.
    /// `stamp` is the capture time, the same one as in the picture's name.
    func textFile(stamp: String) -> PendingAttachment? {
        guard let text, !text.isEmpty else { return nil }
        let heading = windowTitle.isEmpty ? appName : "\(appName): \(windowTitle)"
        var body = "# \(heading)\n\n"
        if let url { body += "\(url)\n\n" }
        body += "Visible text from the window, read through Accessibility" + (textTruncated ? " (cut short)" : "") + ".\n\n"
        body += text + "\n"
        return PendingAttachment(name: "Window text \(stamp).md", mime: "text/markdown", data: Data(body.utf8))
    }
}

/// Reads a window's text and page address through the Accessibility API. Only used when
/// Pingu has been allowed under Privacy & Security › Accessibility; otherwise it's skipped.
enum AccessibilityReader {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    struct Result: Sendable {
        var title: String?
        var url: String?
        var text: String?
        var truncated = false
    }

    private static let maxNodes = 3000
    private static let maxDepth = 40
    private static let timeBudget: TimeInterval = 2.5
    /// Roles whose own value or title is worth keeping. Everything else is only walked through.
    private static let valueRoles: Set<String> = ["AXStaticText", "AXTextField", "AXTextArea"]
    private static let titleRoles: Set<String> = ["AXButton", "AXLink", "AXTab", "AXRadioButton", "AXMenuButton", "AXPopUpButton"]
    private static let skippedRoles: Set<String> = ["AXMenuBar", "AXMenu", "AXScrollBar", "AXImage"]

    /// Blocking, so call it off the main actor. It gives up after a couple of seconds.
    static func read(window: WindowInfo, limit: Int = CaptureContext.textLimit) -> Result {
        guard isTrusted else { return Result() }
        // The default is about 6 s per call, and the app element's own setting doesn't reach its children.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let element = matchingWindow(in: app, to: window) else { return Result() }
        var walker = Walker(limit: limit, deadline: Date().addingTimeInterval(timeBudget))
        walker.visit(element, depth: 0)
        var url = string(element, "AXDocument")
        if url?.hasPrefix("http") != true { url = walker.webURL }
        return Result(
            title: string(element, kAXTitleAttribute),
            url: url?.hasPrefix("http") == true ? url : nil,
            text: walker.lines.isEmpty ? nil : walker.lines.joined(separator: "\n"),
            truncated: walker.truncated
        )
    }

    private struct Walker {
        let limit: Int
        let deadline: Date
        var lines: [String] = []
        var seen: Set<String> = []
        var characters = 0
        var nodes = 0
        var truncated = false
        var webURL: String?

        var done: Bool { truncated || nodes >= AccessibilityReader.maxNodes || Date() > deadline }

        mutating func visit(_ element: AXUIElement, depth: Int) {
            guard !done, depth <= AccessibilityReader.maxDepth else { return }
            nodes += 1
            let role = AccessibilityReader.string(element, kAXRoleAttribute) ?? ""
            if AccessibilityReader.skippedRoles.contains(role) { return }
            if role == "AXWebArea", webURL == nil { webURL = AccessibilityReader.string(element, "AXURL") }
            if AccessibilityReader.valueRoles.contains(role) {
                // Never read password fields.
                if AccessibilityReader.string(element, kAXSubroleAttribute) != "AXSecureTextField" {
                    if role == "AXTextArea" {
                        // A long document or terminal: what's on screen, or failing that the end of it (where the action is).
                        if let visible = AccessibilityReader.visibleText(of: element) {
                            add(visible)
                        } else {
                            add(AccessibilityReader.string(element, kAXValueAttribute), keepEnd: true)
                        }
                    } else {
                        add(AccessibilityReader.string(element, kAXValueAttribute) ?? AccessibilityReader.string(element, kAXTitleAttribute))
                    }
                }
                return
            }
            if AccessibilityReader.titleRoles.contains(role) {
                add(AccessibilityReader.string(element, kAXTitleAttribute), maxLength: 120)
            }
            guard let children = AccessibilityReader.attribute(element, kAXChildrenAttribute) as? [AXUIElement] else { return }
            for child in children {
                visit(child, depth: depth + 1)
                if done { break }
            }
        }

        private mutating func add(_ value: String?, maxLength: Int = .max, keepEnd: Bool = false) {
            guard var line = value?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty, line.count <= maxLength,
                  seen.insert(line).inserted else { return }
            let room = limit - characters
            if line.count > room {
                line = String(keepEnd ? line.suffix(max(0, room)) : line.prefix(max(0, room)))
                truncated = true
            }
            guard !line.isEmpty else { return }
            lines.append(line)
            characters += line.count + 1
            if characters >= limit { truncated = true }
        }
    }

    /// The Accessibility window that is the captured one: same frame (they use the same top-left
    /// screen coordinates), else same title, else the only window.
    private static func matchingWindow(in app: AXUIElement, to window: WindowInfo) -> AXUIElement? {
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty else { return nil }
        let byFrame = windows.first { candidate in
            guard let frame = frame(of: candidate) else { return false }
            return abs(frame.minX - window.bounds.minX) <= 3 && abs(frame.minY - window.bounds.minY) <= 3
                && abs(frame.width - window.bounds.width) <= 3 && abs(frame.height - window.bounds.height) <= 3
        }
        if let byFrame { return byFrame }
        if !window.title.isEmpty, let byTitle = windows.first(where: { string($0, kAXTitleAttribute) == window.title }) { return byTitle }
        return windows.count == 1 ? windows[0] : nil
    }

    /// The part of a text area that's scrolled into view, if it says.
    fileprivate static func visibleText(of element: AXUIElement) -> String? {
        guard let range = attribute(element, kAXVisibleCharacterRangeAttribute), CFGetTypeID(range) == AXValueGetTypeID() else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, range, &out) == .success else { return nil }
        return out as? String
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              let extent = attribute(element, kAXSizeAttribute), CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    fileprivate static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    fileprivate static func string(_ element: AXUIElement, _ name: String) -> String? {
        guard let value = attribute(element, name) else { return nil }
        if let string = value as? String { return string }
        if let url = value as? URL { return url.absoluteString }
        return nil
    }
}

/// Lets one of two racing tasks resume a continuation, and the other do nothing.
final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}
