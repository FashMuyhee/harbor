// Renders Harbor's app icon: a release arrow rising out of harbor waves.
//
//   swift tools/make-app-icon.swift Harbor/Assets.xcassets/AppIcon.appiconset
//
// Writes icon_<size>.png for every macOS slot plus Contents.json. The artwork is
// full-bleed; macOS applies its own rounded mask.
import AppKit

let outDir = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? ".")
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s / 1024, y: s / 1024)
    ctx.setShouldAntialias(true)

    // Night-sea gradient, top-left to bottom-right.
    let background = CGGradient(colorsSpace: space,
                                colors: [srgb(14, 23, 64), srgb(16, 64, 128), srgb(18, 150, 180)] as CFArray,
                                locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(background, start: CGPoint(x: 0, y: 1024), end: CGPoint(x: 1024, y: 0), options: [])

    // Soft beacon glow behind the arrow.
    let glow = CGGradient(colorsSpace: space, colors: [srgb(120, 230, 255, 0.45), srgb(120, 230, 255, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 640), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 640), endRadius: 430, options: [])

    // Release arrow.
    ctx.setStrokeColor(srgb(255, 255, 255))
    ctx.setLineWidth(104)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: 512, y: 140))
    ctx.addLine(to: CGPoint(x: 512, y: 770))
    ctx.move(to: CGPoint(x: 342, y: 600))
    ctx.addLine(to: CGPoint(x: 512, y: 770))
    ctx.addLine(to: CGPoint(x: 682, y: 600))
    ctx.strokePath()

    // Waves, back to front; the front one hides the arrow's base.
    func wave(base: CGFloat, amplitude: CGFloat, wavelength: CGFloat, phase: CGFloat, color: CGColor) {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        var x: CGFloat = 0
        while x <= 1024 {
            path.addLine(to: CGPoint(x: x, y: base + amplitude * sin(2 * .pi * x / wavelength + phase)))
            x += 4
        }
        path.addLine(to: CGPoint(x: 1024, y: 0))
        path.closeSubpath()
        ctx.addPath(path)
        ctx.setFillColor(color)
        ctx.fillPath()
    }
    wave(base: 330, amplitude: 24, wavelength: 520, phase: 0.6, color: srgb(150, 225, 245, 0.28))
    wave(base: 262, amplitude: 22, wavelength: 460, phase: 2.4, color: srgb(170, 235, 250, 0.45))
    wave(base: 186, amplitude: 20, wavelength: 600, phase: 4.1, color: srgb(232, 247, 253))

    let image = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: image)
    return rep.representation(using: .png, properties: [:])!
}

// macOS slots: 16, 32, 128, 256, 512 at 1x and 2x.
var images: [[String: String]] = []
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = base * scale
        let name = "icon_\(base)x\(base)@\(scale)x.png"
        try render(px).write(to: outDir.appending(path: name))
        images.append(["idiom": "mac", "scale": "\(scale)x", "size": "\(base)x\(base)", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: outDir.appending(path: "Contents.json"))
print("wrote \(images.count) icons to \(outDir.path)")
