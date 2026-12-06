import Foundation
import CoreGraphics
import CoreText

/// Scale-bar helpers. Pure CoreGraphics/CoreText: safe to call from any thread.
public enum ScaleBar {
    /// A "nice" bar length from the 1-2-5 sequence (…, 1, 2, 5, 10, 20, 50, 100, …) closest, in log
    /// space, to one eighth of the image width. Returns 1 for a non-positive or non-finite width.
    public static func niceLengthMicrons(imageWidthMicrons: Double) -> Double {
        let target = imageWidthMicrons / 8
        guard target.isFinite, target > 0 else { return 1 }
        let decade = floor(log10(target))
        var best = 1.0
        var bestDistance = Double.infinity
        for d in [decade - 1, decade, decade + 1] {
            for m in [1.0, 2.0, 5.0] {
                let candidate = m * pow(10, d)
                let distance = abs(log(candidate / target))
                if distance < bestDistance {
                    bestDistance = distance
                    best = candidate
                }
            }
        }
        return best
    }

    /// Returns a copy of `image` with a scale bar and "<n> µm" label at the bottom right.
    /// `lengthMicrons` defaults to `niceLengthMicrons` for the image width. The input is never
    /// modified; if the pixel size is not positive, or a context cannot be made, the input is returned.
    public static func draw(on image: CGImage, pixelSizeMicrons: Double, lengthMicrons: Double? = nil) -> CGImage {
        guard pixelSizeMicrons > 0, pixelSizeMicrons.isFinite, image.width > 0, image.height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        let w = Double(image.width), h = Double(image.height)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let micron = lengthMicrons ?? niceLengthMicrons(imageWidthMicrons: w * pixelSizeMicrons)
        guard micron > 0, micron.isFinite else { return ctx.makeImage() ?? image }
        let barLength = max(1, (micron / pixelSizeMicrons).rounded())
        let thickness = max(2, (h / 200).rounded())
        let margin = (w / 40).rounded()
        // CoreGraphics origin is bottom-left, so "bottom" is a small y.
        let bar = CGRect(x: w - margin - barLength, y: margin, width: barLength, height: thickness)

        ctx.setLineJoin(.miter)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(bar)
        ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.setLineWidth(1)
        ctx.stroke(bar.insetBy(dx: -0.5, dy: -0.5))   // 1 px outline just outside the fill

        let fontSize = max(10, (h / 45).rounded())
        let label = "\(formatLength(micron)) µm"
        let font = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attributes))
        let textWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
        let x = bar.midX - textWidth / 2
        let y = bar.maxY + max(2, fontSize / 4) + 1
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: y)
        ctx.setLineWidth(max(2, fontSize / 5))
        ctx.setLineJoin(.round)
        ctx.setTextDrawingMode(.stroke)       // black outline first …
        CTLineDraw(line, ctx)
        ctx.setTextDrawingMode(.fill)         // … then the white fill on top
        ctx.textPosition = CGPoint(x: x, y: y)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        CTLineDraw(line, ctx)

        return ctx.makeImage() ?? image
    }

    private static func formatLength(_ value: Double) -> String {
        value == value.rounded() && value < 1e9 ? String(Int(value)) : String(format: "%g", value)
    }
}
