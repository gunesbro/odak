// Renders Odak's app icon into an .iconset folder (16…512 pt at 1× and 2×, so up to 1024 px) for `iconutil`.
//
//   swiftc -O Scripts/make-icon.swift -o /tmp/make-icon && /tmp/make-icon <AppIcon.iconset>
//
// The design is original: a dark rounded square on the macOS icon grid (824 px body on a 1024 px canvas,
// soft drop shadow), three soft discs that add up like fluorescence channels (magenta, green, cyan, screen
// blended) and a thin focus ring with four reticle ticks. Every size is rendered analytically (signed
// distances, so edges are anti-aliased at that size), not scaled down from a master. Colours are rounded to
// steps of 3/255 (invisible, and it keeps AppIcon.icns small: PNG compresses the smooth glows better).
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon <AppIcon.iconset>\n".utf8))
    exit(2)
}
let iconset = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

struct RGB { var r, g, b: Double }

func clamp01(_ v: Double) -> Double { min(1, max(0, v)) }

/// Signed distance to a rounded square centred at (cx, cy) with half side `half` and corner radius `radius`.
func roundedSquare(_ x: Double, _ y: Double, cx: Double, cy: Double, half: Double, radius: Double) -> Double {
    let qx = abs(x - cx) - (half - radius), qy = abs(y - cy) - (half - radius)
    return hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - radius
}

/// Distance to the segment a–b.
func segment(_ x: Double, _ y: Double, _ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> Double {
    let vx = bx - ax, vy = by - ay
    let t = clamp01(((x - ax) * vx + (y - ay) * vy) / (vx * vx + vy * vy))
    return hypot(x - ax - t * vx, y - ay - t * vy)
}

/// Piecewise-linear glow falloff: 0.95 at the centre, 0.55 at 55 % of the radius, 0 at the edge.
func glow(_ r: Double) -> Double {
    if r >= 1 { return 0 }
    if r <= 0.55 { return 0.95 - (0.95 - 0.55) * r / 0.55 }
    return 0.55 * (1 - (r - 0.55) / 0.45)
}

let channels: [(angle: Double, color: RGB)] = [
    (90, RGB(r: 0.95, g: 0.22, b: 0.75)),   // magenta, top
    (210, RGB(r: 0.20, g: 0.90, b: 0.35)),  // green, lower left
    (330, RGB(r: 0.15, g: 0.70, b: 1.00)),  // cyan, lower right
]
let discCentres = channels.map { c -> (Double, Double) in
    let a = c.angle * .pi / 180
    return (512 + 112 * cos(a), 512 - 112 * sin(a))   // y grows downwards
}
let ticks = (0..<4).map { k -> (Double, Double, Double, Double) in
    let a = Double(k) * .pi / 2
    return (512 + 242 * cos(a), 512 + 242 * sin(a), 512 + 304 * cos(a), 512 + 304 * sin(a))
}

/// RGBA, not premultiplied, top row first.
func render(size: Int) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: size * size * 4)
    let w = 1024 / Double(size)  // canvas units per pixel
    for py in 0..<size {
        let y = (Double(py) + 0.5) * w
        for px in 0..<size {
            let x = (Double(px) + 0.5) * w
            let body = clamp01(0.5 - roundedSquare(x, y, cx: 512, cy: 512, half: 412, radius: 185) / w)
            let shadowDistance = roundedSquare(x, y, cx: 512, cy: 524, half: 412, radius: 185)
            let shadow = 0.30 * pow(clamp01(1 - (shadowDistance + 6) / 34), 2)
            let alpha = body + shadow * (1 - body)
            let i = (py * size + px) * 4
            guard alpha > 0 else { continue }

            // Background: vertical gradient, then the channel glows screen-blended on top.
            let t = clamp01((y - 100) / 824)
            var c = RGB(r: 0.13 + (0.04 - 0.13) * t, g: 0.15 + (0.05 - 0.15) * t, b: 0.24 + (0.09 - 0.24) * t)
            for (k, channel) in channels.enumerated() {
                let (cx, cy) = discCentres[k]
                let g = glow(hypot(x - cx, y - cy) / 205)
                guard g > 0 else { continue }
                c.r = 1 - (1 - c.r) * (1 - channel.color.r * g)
                c.g = 1 - (1 - c.g) * (1 - channel.color.g * g)
                c.b = 1 - (1 - c.b) * (1 - channel.color.b * g)
            }
            // Focus ring and ticks (14 px wide), white at 85 %.
            var d = abs(hypot(x - 512, y - 512) - 300) - 7
            for (ax, ay, bx, by) in ticks { d = min(d, segment(x, y, ax, ay, bx, by) - 7) }
            let ring = clamp01(0.5 - d / w) * 0.85
            c.r += (1 - c.r) * ring
            c.g += (1 - c.g) * ring
            c.b += (1 - c.b) * ring

            // Body over its shadow (black), un-premultiplied; colours rounded to steps of 3.
            let k = body / alpha
            func byte(_ v: Double) -> UInt8 {
                let v = (clamp01(v * k) * 255).rounded()
                return UInt8(min(255, (v / 3).rounded(.down) * 3))
            }
            let a = UInt8((alpha * 255).rounded())
            guard a > 0 else { continue }
            out[i] = byte(c.r)
            out[i + 1] = byte(c.g)
            out[i + 2] = byte(c.b)
            out[i + 3] = a
        }
    }
    return out
}

func writePNG(_ pixels: [UInt8], size: Int, to url: URL) throws {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                              space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
}

var rendered: [Int: [UInt8]] = [:]
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = points * scale
        if rendered[size] == nil { rendered[size] = render(size: size) }
        let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        try writePNG(rendered[size]!, size: size, to: iconset.appendingPathComponent(name))
    }
}
print("icon: wrote \(iconset.path)")
