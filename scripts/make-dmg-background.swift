// Generates Resources/DMG/background.tiff: the DMG window's background, 640×400
// points, with 1x and Retina 2x images. Haris sits on the left, an arrow points
// to Applications on the right, and one line says what to do.
// Icon centres (Finder points, top-left origin) match scripts/make-dmg-layout.sh.
// Usage (from the repo root): swift scripts/make-dmg-background.swift
import AppKit

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let work = root.appendingPathComponent(".build/dmg-background")
let output = root.appendingPathComponent("Resources/DMG/background.tiff")
try? FileManager.default.removeItem(at: work)
try! FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
try! FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)

let size = CGSize(width: 640, height: 400)
/// A quiet warm gray: dark enough that Finder's labels read in both appearances' default text colours on review.
let paper = NSColor(srgbRed: 0.945, green: 0.937, blue: 0.910, alpha: 1)
let ink = NSColor(srgbRed: 0.533, green: 0.529, blue: 0.502, alpha: 1)
let caption = NSColor(srgbRed: 0.373, green: 0.369, blue: 0.353, alpha: 1)

/// Draws in points with a top-left origin, like Finder's icon positions.
func draw(in ctx: CGContext) {
    ctx.translateBy(x: 0, y: size.height); ctx.scaleBy(x: 1, y: -1)
    ctx.setFillColor(paper.cgColor)
    ctx.fill(CGRect(origin: .zero, size: size))

    // The arrow, between Haris (170, 170) and Applications (470, 170).
    ctx.setStrokeColor(ink.cgColor)
    ctx.setLineWidth(3); ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: 250, y: 170)); ctx.addLine(to: CGPoint(x: 388, y: 170))
    ctx.move(to: CGPoint(x: 376, y: 159)); ctx.addLine(to: CGPoint(x: 390, y: 170)); ctx.addLine(to: CGPoint(x: 376, y: 181))
    ctx.strokePath()

    // A hairline above the documents row.
    ctx.setStrokeColor(ink.withAlphaComponent(0.25).cgColor)
    ctx.setLineWidth(1)
    ctx.move(to: CGPoint(x: 120, y: 278)); ctx.addLine(to: CGPoint(x: 520, y: 278))
    ctx.strokePath()

    // The one instruction, centred under the icons' labels.
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    let style = NSMutableParagraphStyle(); style.alignment = .center
    let text = NSAttributedString(string: "Drag Haris to Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: caption, .paragraphStyle: style])
    text.draw(in: CGRect(x: 0, y: 240, width: size.width, height: 22))
    NSGraphicsContext.restoreGraphicsState()
}

func png(scale: Int) -> URL {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    // In points: the context already maps them to the rep's pixels.
    rep.size = size
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    draw(in: ctx)
    let url = work.appendingPathComponent(scale == 1 ? "background.png" : "background@2x.png")
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
    return url
}

let images = [png(scale: 1), png(scale: 2)]
// tiffutil ships with macOS: it joins both into one HiDPI image.
let join = Process()
join.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
join.arguments = ["-cathidpicheck"] + images.map(\.path) + ["-out", output.path]
try! join.run(); join.waitUntilExit()
guard join.terminationStatus == 0 else { fatalError("tiffutil failed") }
print("Wrote \(output.path)")
