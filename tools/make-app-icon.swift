// Renders Harbor's app icon: an anchor whose shank is a release arrow, on a
// deep-sea gradient.
//
//   swift tools/make-app-icon.swift Harbor/Assets.xcassets/AppIcon.appiconset
//   swift tools/make-app-icon.swift --preview /tmp/icon.png     # one 1024 px PNG
//
// Writes icon_<size>.png for every macOS slot plus Contents.json. The artwork
// follows Apple's macOS grid: an 824 pt rounded rectangle centred in 1024, with
// a soft drop shadow, so it sits with the system icons in the Dock.
import AppKit

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

/// The anchor-arrow glyph, in 1024-unit coordinates (y up).
func glyph() -> CGPath {
    let p = CGMutablePath()
    let cx: CGFloat = 512
    // Shank: from the crown up to the arrow tip.
    p.move(to: CGPoint(x: cx, y: 262))
    p.addLine(to: CGPoint(x: cx, y: 752))
    // Arrowhead.
    p.move(to: CGPoint(x: cx - 112, y: 640))
    p.addLine(to: CGPoint(x: cx, y: 752))
    p.addLine(to: CGPoint(x: cx + 112, y: 640))
    // Stock (crossbar).
    p.move(to: CGPoint(x: cx - 72, y: 552))
    p.addLine(to: CGPoint(x: cx + 72, y: 552))
    // Arms: an arc under the crown, ending in flukes that turn up and out.
    let r: CGFloat = 196, cy: CGFloat = 454
    let start: CGFloat = .pi * 1.06, end: CGFloat = .pi * 1.94
    p.move(to: CGPoint(x: cx + r * cos(start), y: cy + r * sin(start)))
    p.addArc(center: CGPoint(x: cx, y: cy), radius: r, startAngle: start, endAngle: end, clockwise: false)
    return p
}

/// A fluke barb at one end of the arms, as a filled triangle.
func fluke(_ ctx: CGContext, side: CGFloat) {
    let r: CGFloat = 196, cy: CGFloat = 454, cx: CGFloat = 512
    let angle: CGFloat = side < 0 ? .pi * 1.06 : .pi * 1.94
    let tip = CGPoint(x: cx + r * cos(angle) + side * -6, y: cy + r * sin(angle) + 58)
    let base = CGPoint(x: cx + r * cos(angle), y: cy + r * sin(angle))
    let path = CGMutablePath()
    path.move(to: tip)
    path.addLine(to: CGPoint(x: base.x + side * 62, y: base.y - 20))
    path.addLine(to: CGPoint(x: base.x - side * 56, y: base.y + 6))
    path.closeSubpath()
    // Filled and stroked with round joins, so the tips match the round caps.
    ctx.addPath(path)
    ctx.setLineWidth(18)
    ctx.drawPath(using: .fillStroke)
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

    // Drop shadow under the body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: srgb(0, 0, 0, 0.35))
    ctx.addPath(shape)
    ctx.setFillColor(srgb(10, 30, 70))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()

    // Sky to sea: bright azure at the top, deepening to navy at the foot.
    let sky = CGGradient(colorsSpace: space,
                         colors: [srgb(84, 178, 255), srgb(40, 112, 236), srgb(24, 66, 178), srgb(12, 30, 100)] as CFArray,
                         locations: [0, 0.48, 0.74, 1])!
    ctx.drawLinearGradient(sky, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Glow behind the glyph, like a harbour light.
    let glow = CGGradient(colorsSpace: space, colors: [srgb(170, 225, 255, 0.40), srgb(170, 225, 255, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 600), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 600), endRadius: 380, options: [])

    // Glyph, with a soft shadow for depth.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 24, color: srgb(4, 16, 60, 0.45))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    let white = srgb(255, 255, 255)
    ctx.setStrokeColor(white)
    ctx.setFillColor(white)
    ctx.setLineWidth(64)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.translateBy(x: 0, y: 22)
    ctx.addPath(glyph())
    ctx.strokePath()
    fluke(ctx, side: -1)
    fluke(ctx, side: 1)
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // Top sheen.
    let sheen = CGGradient(colorsSpace: space, colors: [srgb(255, 255, 255, 0.18), srgb(255, 255, 255, 0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 640), options: [])
    ctx.restoreGState()

    // Hairline edge.
    ctx.addPath(shape)
    ctx.setStrokeColor(srgb(255, 255, 255, 0.12))
    ctx.setLineWidth(3)
    ctx.strokePath()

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
