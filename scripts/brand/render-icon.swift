// Renders the vzctl mark: three stacked layers on a violet plate.
// Drawn with CoreGraphics paths only (SF Symbols may not be used in app icons).
// Usage: swift scripts/brand/render-icon.swift <out.png> [size] [--no-plate]
import AppKit

let args = CommandLine.arguments
guard args.count >= 2 else { fatalError("usage: render-icon.swift <out.png> [size] [--no-plate]") }
let size = args.count > 2 ? Int(args[2]) ?? 1024 : 1024
let plate = !args.contains("--no-plate")
let s = CGFloat(size) / 1024

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                 bytesPerRow: 0, bitsPerPixel: 0),
      let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { fatalError("no context") }
ctx.scaleBy(x: s, y: s)
// Flip to a top-left origin so the coordinates read like the design.
ctx.translateBy(x: 0, y: 1024)
ctx.scaleBy(x: 1, y: -1)

// Brand violet: app accent 0x6040b2 (light) and 0xbda2ff (dark).
let markColor: CGColor
if plate {
    // macOS icon grid: 824 pt plate, 100 pt margin, continuous corners.
    let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let path = CGPath(roundedRect: rect, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 12), blur: 28, color: rgb(0x1c1240, 0.35))
    ctx.addPath(path)
    ctx.setFillColor(rgb(0x6040b2))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: [rgb(0x8466e6), rgb(0x6040b2), rgb(0x45288f)] as CFArray,
                              locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
    ctx.restoreGState()
    markColor = rgb(0xffffff)
} else {
    markColor = rgb(0x6040b2)
}

// Three isometric layers: a filled top plate and two chevrons below it.
let cx: CGFloat = 512
let halfW: CGFloat = plate ? 250 : 330
let halfH: CGFloat = plate ? 136 : 180
let top: CGFloat = plate ? 300 : 175
let gap: CGFloat = plate ? 112 : 150
let stroke: CGFloat = plate ? 50 : 66

let diamond = CGMutablePath()
diamond.move(to: CGPoint(x: cx, y: top))
diamond.addLine(to: CGPoint(x: cx + halfW, y: top + halfH))
diamond.addLine(to: CGPoint(x: cx, y: top + 2 * halfH))
diamond.addLine(to: CGPoint(x: cx - halfW, y: top + halfH))
diamond.closeSubpath()
ctx.setLineJoin(.round)
ctx.setLineCap(.round)
ctx.addPath(diamond)
ctx.setFillColor(markColor)
ctx.setStrokeColor(markColor)
ctx.setLineWidth(stroke)
ctx.drawPath(using: .fillStroke)

for (index, alpha) in [(1, 0.82), (2, 0.62)] as [(Int, CGFloat)] {
    let y = top + halfH + CGFloat(index) * gap
    let chevron = CGMutablePath()
    chevron.move(to: CGPoint(x: cx - halfW, y: y))
    chevron.addLine(to: CGPoint(x: cx, y: y + halfH))
    chevron.addLine(to: CGPoint(x: cx + halfW, y: y))
    ctx.addPath(chevron)
    ctx.setStrokeColor(markColor.copy(alpha: alpha)!)
    ctx.setLineWidth(stroke)
    ctx.strokePath()
}

guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("encode") }
try png.write(to: URL(fileURLWithPath: args[1]))
