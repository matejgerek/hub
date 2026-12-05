// Draws Hub's app icon and writes the PNGs of an .iconset.
//   swiftc scripts/make_icon.swift -o build/make_icon && build/make_icon build/AppIcon.iconset
// Everything is drawn on the standard 1024-point macOS icon canvas: an 824-point rounded
// square body with a soft shadow, a blue gradient, and a white "hub" glyph of four app
// tiles around a central node.
import AppKit

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make_icon <output.iconset>\n".utf8))
    exit(2)
}
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: srgb, components: [r, g, b, a])!
}

/// The continuous-corner icon shape, approximated by a superellipse.
func squircle(in rect: CGRect, exponent n: CGFloat = 5, steps: Int = 720) -> CGPath {
    let path = CGMutablePath()
    for i in 0..<steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let (c, s) = (cos(t), sin(t))
        let point = CGPoint(x: rect.midX + rect.width / 2 * copysign(pow(abs(c), 2 / n), c),
                            y: rect.midY + rect.height / 2 * copysign(pow(abs(s), 2 / n), s))
        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
    }
    path.closeSubpath()
    return path
}

func drawIcon(in ctx: CGContext) {
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = squircle(in: body)
    let top = color(0.30, 0.64, 1.00)
    let bottom = color(0.25, 0.30, 0.90)

    // Drop shadow under the body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0, 0, 0, 0.32))
    ctx.addPath(shape)
    ctx.setFillColor(bottom)
    ctx.fillPath()
    ctx.restoreGState()

    // Body: vertical gradient plus a soft light from the top.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let fill = CGGradient(colorsSpace: srgb, colors: [top, bottom] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(fill, start: CGPoint(x: 512, y: body.maxY), end: CGPoint(x: 512, y: body.minY), options: [])
    let glow = CGGradient(colorsSpace: srgb, colors: [color(1, 1, 1, 0.28), color(1, 1, 1, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: body.maxY + 80), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: body.maxY + 80), endRadius: 620, options: [])

    // Glyph: four tiles with their inner corners cut away around a central node.
    let center = CGPoint(x: 512, y: 512)
    let tile: CGFloat = 196, gap: CGFloat = 76
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: color(0.05, 0.08, 0.35, 0.30))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setFillColor(color(1, 1, 1))
    for (col, row) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
        let origin = CGPoint(x: center.x - gap / 2 - tile + CGFloat(col) * (tile + gap),
                             y: center.y - gap / 2 - tile + CGFloat(row) * (tile + gap))
        ctx.addPath(CGPath(roundedRect: CGRect(origin: origin, size: CGSize(width: tile, height: tile)),
                           cornerWidth: 54, cornerHeight: 54, transform: nil))
        ctx.fillPath()
    }
    ctx.setBlendMode(.clear)
    ctx.fillEllipse(in: CGRect(x: center.x - 108, y: center.y - 108, width: 216, height: 216))
    ctx.setBlendMode(.normal)
    ctx.fillEllipse(in: CGRect(x: center.x - 70, y: center.y - 70, width: 140, height: 140))
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // A hairline edge keeps the shape crisp on light backgrounds.
    ctx.addPath(shape)
    ctx.setStrokeColor(color(0, 0, 0, 0.10))
    ctx.setLineWidth(2)
    ctx.strokePath()
}

let sizes: [(pixels: Int, name: String)] = [
    (16, "16x16"), (32, "16x16@2x"), (32, "32x32"), (64, "32x32@2x"), (128, "128x128"),
    (256, "128x128@2x"), (256, "256x256"), (512, "256x256@2x"), (512, "512x512"), (1024, "512x512@2x"),
]

for (pixels, name) in sizes {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("Could not create a \(pixels)px bitmap")
    }
    let ctx = context.cgContext
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    drawIcon(in: ctx)
    context.flushGraphics()
    guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("Could not encode PNG") }
    try png.write(to: output.appending(path: "icon_\(name).png"))
}
