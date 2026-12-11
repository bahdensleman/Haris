// Generates Resources/Haris.icns: a rounded square with a shield holding a pulse line.
// Usage (from the repo root): swift scripts/make-icon.swift
import AppKit

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let iconset = root.appendingPathComponent(".build/Haris.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

/// Draws the icon on a 1024×1024 canvas (macOS icon grid: 824-pt body, centred). Origin is bottom-left.
func drawIcon(in ctx: CGContext) {
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Soft drop shadow, then a vertical gradient (deep teal at the bottom -> teal at the top).
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.addPath(bodyPath)
    ctx.setFillColor(NSColor(srgbRed: 0.03, green: 0.31, blue: 0.25, alpha: 1).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let colors = [NSColor(srgbRed: 0.02, green: 0.25, blue: 0.20, alpha: 1).cgColor,
                  NSColor(srgbRed: 0.07, green: 0.52, blue: 0.40, alpha: 1).cgColor] as CFArray
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: body.minY), end: CGPoint(x: 0, y: body.maxY), options: [])
    ctx.restoreGState()

    // Shield outline: flat shoulders, straight sides, curving to a point at the bottom.
    let shield = CGMutablePath()
    shield.move(to: CGPoint(x: 512, y: 800))
    shield.addLine(to: CGPoint(x: 760, y: 716))
    shield.addLine(to: CGPoint(x: 760, y: 520))
    shield.addCurve(to: CGPoint(x: 512, y: 214), control1: CGPoint(x: 760, y: 360), control2: CGPoint(x: 650, y: 262))
    shield.addCurve(to: CGPoint(x: 264, y: 520), control1: CGPoint(x: 374, y: 262), control2: CGPoint(x: 264, y: 360))
    shield.addLine(to: CGPoint(x: 264, y: 716))
    shield.closeSubpath()
    ctx.setLineJoin(.round)
    ctx.setLineCap(.round)
    ctx.addPath(shield)
    ctx.setStrokeColor(NSColor.white.cgColor)
    ctx.setLineWidth(58)
    ctx.strokePath()

    // Pulse line across the shield's middle.
    let pulse = CGMutablePath()
    pulse.addLines(between: [CGPoint(x: 340, y: 500), CGPoint(x: 424, y: 500), CGPoint(x: 466, y: 612),
                             CGPoint(x: 534, y: 380), CGPoint(x: 578, y: 540), CGPoint(x: 604, y: 500),
                             CGPoint(x: 684, y: 500)])
    ctx.addPath(pulse)
    ctx.setStrokeColor(NSColor(srgbRed: 0.62, green: 0.88, blue: 0.80, alpha: 1).cgColor)
    ctx.setLineWidth(46)
    ctx.strokePath()
}

func png(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    let gctx = NSGraphicsContext(bitmapImageRep: rep)!
    let ctx = gctx.cgContext
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    ctx.interpolationQuality = .high
    drawIcon(in: ctx)
    gctx.flushGraphics()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try! png(pixels: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try! png(pixels: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let out = root.appendingPathComponent("Resources/Haris.icns")
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.path]
try! p.run(); p.waitUntilExit()
guard p.terminationStatus == 0 else { fatalError("iconutil failed") }
try! png(pixels: 512).write(to: root.appendingPathComponent(".build/icon-preview.png"))
print("Wrote \(out.path)")
