// Draws the orange "TEST" band on the app icon for Debug builds (AppIconTest). Run on a Mac:
//   swift Tools/test-icon.swift <in.png> <out.png> <mac|ios>, then sips -z for the smaller Mac sizes.
import AppKit
let args = CommandLine.arguments
guard let src = NSImage(contentsOfFile: args[1]), let rep = src.representations.first else { exit(1) }
let w = CGFloat(rep.pixelsWide), h = CGFloat(rep.pixelsHigh)
let mac = args[3] == "mac"
let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w), pixelsHigh: Int(h), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
src.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
// macOS icons sit inside a ~80% squircle; iOS icons fill the canvas (the system masks them).
let inset = mac ? w * 0.1 : 0
let band = NSRect(x: inset, y: mac ? h * 0.1 : 0, width: w - 2 * inset, height: h * 0.24)
let shape = NSBezierPath(roundedRect: NSRect(x: inset, y: band.minY, width: band.width, height: h - 2 * band.minY), xRadius: w * (mac ? 0.18 : 0), yRadius: w * (mac ? 0.18 : 0))
NSGraphicsContext.current?.saveGraphicsState()
shape.addClip()
NSColor(srgbRed: 0.98, green: 0.45, blue: 0.05, alpha: 1).setFill()
band.fill()
let font = NSFont.systemFont(ofSize: band.height * 0.62, weight: .heavy)
let text = NSAttributedString(string: "TEST", attributes: [.font: font, .foregroundColor: NSColor.white, .kern: band.height * 0.06])
let size = text.size()
text.draw(at: NSPoint(x: band.midX - size.width / 2, y: band.midY - size.height / 2 + band.height * 0.02))
NSGraphicsContext.current?.restoreGraphicsState()
NSGraphicsContext.restoreGraphicsState()
try! out.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
