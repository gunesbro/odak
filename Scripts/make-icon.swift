// Draws Odak's app icon master (1024 × 1024 PNG) with Core Graphics.
//
//   swift Scripts/make-icon.swift <out.png>
//
// The design is original: a dark rounded square (macOS icon grid: 824 pt body on a 1024 pt canvas), three
// soft overlapping discs that add up like fluorescence channels (magenta, green, cyan), and a thin focus
// ring with four reticle ticks. `Scripts/make-app.sh` turns the master into AppIcon.icns with sips/iconutil.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <out.png>\n".utf8))
    exit(2)
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, a])!
}

let canvas = CGFloat(size)
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let radius: CGFloat = 185
let center = CGPoint(x: canvas / 2, y: canvas / 2)

// Drop shadow under the body, as on macOS icons.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0, 0, 0, 0.35))
ctx.addPath(CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil))
ctx.setFillColor(color(0.06, 0.07, 0.11))
ctx.fillPath()
ctx.restoreGState()

// Body: a deep blue-black vertical gradient.
ctx.saveGState()
ctx.addPath(CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil))
ctx.clip()
let background = CGGradient(colorsSpace: space, colors: [color(0.13, 0.15, 0.24), color(0.04, 0.05, 0.09)] as CFArray,
                            locations: [0, 1])!
ctx.drawLinearGradient(background, start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.minY), options: [])

// Three soft channel discs, blended additively (screen) like a channel composite.
ctx.setBlendMode(.screen)
let discRadius: CGFloat = 205
let offset: CGFloat = 112
let channels: [(CGFloat, CGColor)] = [
    (90, color(0.95, 0.22, 0.75)),   // magenta, top
    (210, color(0.20, 0.90, 0.35)),  // green, lower left
    (330, color(0.15, 0.70, 1.00)),  // cyan, lower right
]
for (angle, tint) in channels {
    let a = angle * .pi / 180
    let c = CGPoint(x: center.x + offset * cos(a), y: center.y + offset * sin(a))
    let components = tint.components!
    let glow = CGGradient(colorsSpace: space, colors: [
        color(components[0], components[1], components[2], 0.95),
        color(components[0], components[1], components[2], 0.55),
        color(components[0], components[1], components[2], 0),
    ] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: discRadius, options: [])
}
ctx.setBlendMode(.normal)

// Focus ring with four reticle ticks.
let ringRadius: CGFloat = 300
ctx.setStrokeColor(color(1, 1, 1, 0.85))
ctx.setLineWidth(14)
ctx.addEllipse(in: CGRect(x: center.x - ringRadius, y: center.y - ringRadius, width: 2 * ringRadius, height: 2 * ringRadius))
ctx.strokePath()
ctx.setLineCap(.round)
ctx.setLineWidth(14)
for k in 0..<4 {
    let a = CGFloat(k) * .pi / 2
    let inner = ringRadius - 58, outer = ringRadius + 4
    ctx.move(to: CGPoint(x: center.x + inner * cos(a), y: center.y + inner * sin(a)))
    ctx.addLine(to: CGPoint(x: center.x + outer * cos(a), y: center.y + outer * sin(a)))
}
ctx.strokePath()
ctx.restoreGState()

// A faint inner edge highlight on the body.
ctx.addPath(CGPath(roundedRect: body.insetBy(dx: 2, dy: 2), cornerWidth: radius - 2, cornerHeight: radius - 2,
                   transform: nil))
ctx.setStrokeColor(color(1, 1, 1, 0.10))
ctx.setLineWidth(3)
ctx.strokePath()

guard let image = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, UTType.png.identifier as CFString,
                                                 1, nil) else { exit(1) }
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else { exit(1) }
print("icon master: \(args[1])")
