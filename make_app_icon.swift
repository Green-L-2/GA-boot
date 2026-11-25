import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/iconbuild/GProxy.iconset"
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

let size: CGFloat = 1024
let canvas = NSImage(size: NSSize(width: size, height: size))
canvas.lockFocus()
NSGraphicsContext.current?.imageInterpolation = .high

let backgroundPath = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: size, height: size), xRadius: 220, yRadius: 220)
let backgroundGradient = NSGradient(
    starting: NSColor(calibratedRed: 0.045, green: 0.085, blue: 0.072, alpha: 1),
    ending: NSColor(calibratedRed: 0.025, green: 0.19, blue: 0.135, alpha: 1)
)
backgroundGradient?.draw(in: backgroundPath, angle: -55)

let context = NSGraphicsContext.current!.cgContext
context.setLineCap(.round)
let orbit = NSBezierPath(ovalIn: NSRect(x: 154, y: 154, width: 716, height: 716))
orbit.lineWidth = 14
NSColor(calibratedRed: 0.28, green: 0.95, blue: 0.67, alpha: 0.16).setStroke()
orbit.stroke()

let orbitAccent = NSBezierPath()
orbitAccent.appendArc(withCenter: CGPoint(x: 512, y: 512), radius: 358, startAngle: 32, endAngle: 146)
orbitAccent.lineWidth = 18
NSColor(calibratedRed: 0.16, green: 0.88, blue: 0.57, alpha: 0.95).setStroke()
orbitAccent.stroke()

let innerBorder = NSBezierPath(roundedRect: NSRect(x: 10, y: 10, width: 1004, height: 1004), xRadius: 212, yRadius: 212)
innerBorder.lineWidth = 3
NSColor.white.withAlphaComponent(0.10).setStroke()
innerBorder.stroke()

let letter = "G" as NSString
let font = NSFont.systemFont(ofSize: 724, weight: .bold)
let attributes: [NSAttributedString.Key: Any] = [
    .font: font,
    .foregroundColor: NSColor(calibratedWhite: 0.98, alpha: 1),
]
let letterSize = letter.size(withAttributes: attributes)
let letterRect = NSRect(
    x: (size - letterSize.width) / 2,
    y: (size - letterSize.height) / 2 - 14,
    width: letterSize.width,
    height: letterSize.height
)
context.setShadow(offset: CGSize(width: 0, height: -18), blur: 34, color: NSColor.black.withAlphaComponent(0.35).cgColor)
letter.draw(in: letterRect, withAttributes: attributes)
context.setShadow(offset: .zero, blur: 0, color: nil)

let statusCenter = CGPoint(x: 802, y: 802)
let statusPath = NSBezierPath(ovalIn: NSRect(x: statusCenter.x - 68, y: statusCenter.y - 68, width: 136, height: 136))
context.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: NSColor.black.withAlphaComponent(0.45).cgColor)
NSColor(calibratedRed: 0.98, green: 0.99, blue: 0.98, alpha: 1).setFill()
statusPath.fill()
context.setShadow(offset: .zero, blur: 0, color: nil)

let statusGradient = NSGradient(
    starting: NSColor(calibratedRed: 0.24, green: 0.96, blue: 0.66, alpha: 1),
    ending: NSColor(calibratedRed: 0.035, green: 0.67, blue: 0.43, alpha: 1)
)
statusGradient?.draw(in: NSBezierPath(ovalIn: NSRect(x: statusCenter.x - 51, y: statusCenter.y - 51, width: 102, height: 102)), angle: -70)

canvas.unlockFocus()

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

for (name, pixels) in sizes {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("bitmap allocation failed")
    }
    let bitmapContext = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = bitmapContext
    bitmapContext.imageInterpolation = .high
    canvas.draw(in: NSRect(x: 0, y: 0, width: CGFloat(pixels), height: CGFloat(pixels)))
    NSGraphicsContext.restoreGraphicsState()
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        fatalError("PNG encoding failed")
    }
    try data.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
}

print("G Proxy iconset generated: \(outDir)")
