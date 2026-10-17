// Renders Harbor's app icon: the "Ascend" mark — a rising chevron over a launch
// pad — on a frosted-glass teal squircle.
//
//   swift tools/make-app-icon.swift Harbor/Assets.xcassets/AppIcon.appiconset
//   swift tools/make-app-icon.swift --preview /tmp/icon.png     # one 1024 px PNG
//
// Writes icon_<size>.png for every macOS slot plus Contents.json. The artwork
// follows Apple's macOS grid: an 824 pt rounded rectangle centred in 1024, with
// a soft drop shadow, so it sits with the system icons in the Dock.
//
// Shapes are authored on the 96-unit grid of the design canvas (tile = 8…88,
// y down) and mapped onto the 1024 grid by `toIcon`.
import AppKit

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

/// 96-unit design grid (y down, tile 8…88) → 1024 icon grid (y up, body 100…924).
let unit: CGFloat = 824 / 80
let toIcon = CGAffineTransform(a: unit, b: 0, c: 0, d: -unit, tx: 100 - 8 * unit, ty: 924 + 8 * unit)

func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(toIcon) }

/// The Ascend glyph: an up chevron and the pad beneath it.
func glyph() -> CGPath {
    let p = CGMutablePath()
    p.addLines(between: [CGPoint(x: 48, y: 22), CGPoint(x: 72, y: 46), CGPoint(x: 62, y: 56),
                         CGPoint(x: 48, y: 42), CGPoint(x: 34, y: 56), CGPoint(x: 24, y: 46)],
               transform: toIcon)
    p.closeSubpath()
    p.addRect(CGRect(x: 34, y: 64, width: 28, height: 10), transform: toIcon)
    return p
}

func render(_ px: Int) -> CGImage {
    let s = CGFloat(px)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s / 1024, y: s / 1024)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // macOS icon grid: 824 × 824 body, corner radius ≈ 185, centred.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Drop shadow under the glass pane.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: srgb(0, 20, 18, 0.38))
    ctx.addPath(shape)
    ctx.setFillColor(srgb(5, 42, 39))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()

    // Deep teal ground with two light sources behind the glass.
    ctx.setFillColor(srgb(5, 42, 39))
    ctx.fill(body)
    let tealBlob = CGGradient(colorsSpace: space,
                              colors: [srgb(45, 212, 191, 0.95), srgb(45, 212, 191, 0.35), srgb(45, 212, 191, 0)] as CFArray,
                              locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(tealBlob, startCenter: pt(30, 32), startRadius: 0,
                           endCenter: pt(30, 32), endRadius: 46 * unit, options: [])
    let cyanBlob = CGGradient(colorsSpace: space,
                              colors: [srgb(6, 182, 212, 0.85), srgb(6, 182, 212, 0.3), srgb(6, 182, 212, 0)] as CFArray,
                              locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(cyanBlob, startCenter: pt(70, 70), startRadius: 0,
                           endCenter: pt(70, 70), endRadius: 42 * unit, options: [])

    // Frosted pane: white at the top left fading to a teal tint.
    let pane = CGGradient(colorsSpace: space,
                          colors: [srgb(255, 255, 255, 0.22), srgb(20, 184, 166, 0.14)] as CFArray,
                          locations: [0, 1])!
    ctx.drawLinearGradient(pane, start: CGPoint(x: 100, y: 924), end: CGPoint(x: 924, y: 100), options: [])

    // Top sheen, curving down across the upper third.
    let sheenPath = CGMutablePath()
    sheenPath.move(to: pt(8, 40))
    sheenPath.addLine(to: pt(8, 8))
    sheenPath.addLine(to: pt(88, 8))
    sheenPath.addLine(to: pt(88, 40))
    sheenPath.addQuadCurve(to: pt(8, 40), control: pt(48, 52))
    sheenPath.closeSubpath()
    ctx.saveGState()
    ctx.addPath(sheenPath)
    ctx.clip()
    let sheen = CGGradient(colorsSpace: space, colors: [srgb(255, 255, 255, 0.30), srgb(255, 255, 255, 0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: pt(48, 8), end: pt(48, 46), options: [])
    ctx.restoreGState()

    // Glyph: filled with a white → mint → teal gradient, no shadow of its own.
    // Paint the rounded silhouette, then lay the gradient over it with .sourceIn.
    ctx.saveGState()
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setFillColor(srgb(255, 255, 255))
    ctx.setStrokeColor(srgb(255, 255, 255))
    ctx.setLineWidth(3 * unit)
    ctx.setLineJoin(.round)
    ctx.addPath(glyph())
    ctx.drawPath(using: .fillStroke)
    ctx.setBlendMode(.sourceIn)
    let mint = CGGradient(colorsSpace: space,
                          colors: [srgb(255, 255, 255), srgb(227, 255, 249), srgb(126, 235, 216)] as CFArray,
                          locations: [0, 0.5, 1])!
    ctx.drawLinearGradient(mint, start: pt(42, 20), end: pt(54, 76),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    ctx.restoreGState()

    // Glass rim: bright at the top left, fading towards the bottom right.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.setLineWidth(10)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rim = CGGradient(colorsSpace: space, colors: [srgb(255, 255, 255, 0.9), srgb(255, 255, 255, 0.12)] as CFArray,
                         locations: [0, 1])!
    ctx.drawLinearGradient(rim, start: CGPoint(x: 100, y: 924), end: CGPoint(x: 924, y: 100), options: [])
    ctx.restoreGState()

    return ctx.makeImage()!
}

func png(_ image: CGImage) -> Data {
    NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
}

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--preview" {
    let url = URL(fileURLWithPath: args.count > 1 ? args[1] : "icon-preview.png")
    try png(render(1024)).write(to: url)
    print("wrote \(url.path)")
    exit(0)
}

let outDir = URL(fileURLWithPath: args.first ?? ".")
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

// macOS slots: 16, 32, 128, 256, 512 at 1x and 2x.
var images: [[String: String]] = []
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = base * scale
        let name = "icon_\(base)x\(base)@\(scale)x.png"
        try png(render(px)).write(to: outDir.appending(path: name))
        images.append(["idiom": "mac", "scale": "\(scale)x", "size": "\(base)x\(base)", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: outDir.appending(path: "Contents.json"))
print("wrote \(images.count) icons to \(outDir.path)")
