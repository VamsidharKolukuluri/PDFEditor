import AppKit

// Generates the macOS app icon PNG set and Contents.json.
// Usage: swift Scripts/generate-appicon.swift <path/to/AppIcon.appiconset>

func draw(_ size: Int) -> Data {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    ) else { fatalError("bitmap") }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // macOS icon grid: artwork inset ~10% with a rounded-rect body.
    let inset = s * 0.1
    let body = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let radius = body.width * 0.225
    let bodyPath = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)

    // Soft drop shadow under the body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.03,
                  color: NSColor.black.withAlphaComponent(0.3).cgColor)
    NSColor.white.setFill()
    bodyPath.fill()
    ctx.restoreGState()

    ctx.saveGState()
    bodyPath.addClip()
    let colors = [NSColor(calibratedRed: 0.22, green: 0.47, blue: 0.98, alpha: 1).cgColor,
                  NSColor(calibratedRed: 0.38, green: 0.25, blue: 0.86, alpha: 1).cgColor] as CFArray
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: body.minX, y: body.maxY),
                           end: CGPoint(x: body.maxX, y: body.minY), options: [])
    ctx.restoreGState()

    // White page.
    let pw = body.width * 0.52, ph = body.height * 0.66
    let page = NSRect(x: body.midX - pw / 2, y: body.midY - ph / 2, width: pw, height: ph)
    NSColor.white.setFill()
    NSBezierPath(roundedRect: page, xRadius: pw * 0.06, yRadius: pw * 0.06).fill()

    // Text lines; the second is the "edited" line with a caret.
    let lineH = ph * 0.075, gap = ph * 0.075
    var y = page.maxY - ph * 0.17
    let accent = NSColor(calibratedRed: 0.22, green: 0.47, blue: 0.98, alpha: 1)
    for i in 0..<5 {
        let w = [0.66, 0.48, 0.66, 0.58, 0.40][i] * pw
        let rect = NSRect(x: page.minX + pw * 0.17, y: y, width: w, height: lineH)
        (i == 1 ? accent : NSColor(white: 0.82, alpha: 1)).setFill()
        NSBezierPath(roundedRect: rect, xRadius: lineH / 2, yRadius: lineH / 2).fill()
        if i == 1 {
            let caret = NSRect(x: rect.maxX + pw * 0.04, y: y - lineH * 0.6, width: max(1, pw * 0.025), height: lineH * 2.2)
            accent.setFill()
            NSBezierPath(rect: caret).fill()
        }
        y -= lineH + gap
    }

    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("png") }
    return png
}

let dir = CommandLine.arguments[1]
let specs: [(size: String, scale: String, px: Int)] = [
    ("16x16", "1x", 16), ("16x16", "2x", 32), ("32x32", "1x", 32), ("32x32", "2x", 64),
    ("128x128", "1x", 128), ("128x128", "2x", 256), ("256x256", "1x", 256), ("256x256", "2x", 512),
    ("512x512", "1x", 512), ("512x512", "2x", 1024),
]
var images: [[String: String]] = []
for spec in specs {
    let name = "icon_\(spec.size)\(spec.scale == "2x" ? "@2x" : "").png"
    try! draw(spec.px).write(to: URL(fileURLWithPath: "\(dir)/\(name)"))
    images.append(["filename": name, "idiom": "mac", "scale": spec.scale, "size": spec.size])
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
let json = try! JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try! json.write(to: URL(fileURLWithPath: "\(dir)/Contents.json"))
print("wrote \(specs.count) icons to \(dir)")
