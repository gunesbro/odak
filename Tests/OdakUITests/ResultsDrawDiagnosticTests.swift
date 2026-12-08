import XCTest
import AppKit
import LIFRender
@testable import OdakCore
@testable import OdakUI

/// TEMPORARY diagnostic (controller, S1): how does the pure-AppKit results content draw off-screen on the CI
/// runner? Prints the view tree and, per capture method, how much of the bitmap differs from its corner pixel.
final class ResultsDrawDiagnosticTests: XCTestCase {
    @MainActor
    private func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    @MainActor
    private func stats(_ rep: NSBitmapImageRep?) -> String {
        guard let rep, let data = rep.bitmapData else { return "no bitmap" }
        let w = rep.pixelsWide, h = rep.pixelsHigh, bpr = rep.bytesPerRow, spp = rep.samplesPerPixel
        var colours = Set<UInt32>()
        var differing = 0, total = 0
        func pixel(_ x: Int, _ y: Int) -> UInt32 {
            let p = data + y * bpr + x * spp
            return UInt32(p[0]) << 16 | UInt32(p[1]) << 8 | UInt32(p[2])
        }
        let corner = pixel(2, 2)
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let c = pixel(x, y)
                colours.insert(c)
                if c != corner { differing += 1 }
                total += 1
                x += 3
            }
            y += 3
        }
        return "\(w)x\(h) spp \(spp) corner #\(String(corner, radix: 16)) colours \(colours.count) differing \(differing * 100 / max(total, 1))%"
    }

    @MainActor
    private func tree(_ view: NSView, depth: Int = 0, limit: Int = 4) {
        let f = view.convert(view.bounds, to: nil).integral
        let bg = view.layer?.backgroundColor.map { "\($0.components ?? [])" } ?? "-"
        print("DIAG tree \(String(repeating: "  ", count: depth))\(type(of: view)) \(f) hidden \(view.isHidden) alpha \(view.alphaValue) layer \(view.layer != nil) wantsLayer \(view.wantsLayer) opaque \(view.isOpaque) flipped \(view.isFlipped) bg \(bg) subviews \(view.subviews.count)")
        guard depth < limit else { return }
        for sub in view.subviews.prefix(12) { tree(sub, depth: depth + 1, limit: limit) }
    }

    @MainActor
    func testHowTheResultsContentDrawsOffScreen() throws {
        let app = NSApplication.shared
        if app.activationPolicy() != .regular { _ = app.setActivationPolicy(.regular) }
        let center = ResultsCenter(viewer: ViewerState(renderService: RenderService()), follows: false)
        center.model.setSources(ResultsFixture.boardSources())
        center.status.update(from: center.model)
        let controller = ResultsContentController(center: center)
        let l10n = L10n(code: "en")
        controller.update(l10n: l10n, locale: l10n.locale)
        let size = CGSize(width: 1280, height: 768)
        for layered in [false, true] {
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 40, y: 40), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            let root = NSView(frame: CGRect(origin: .zero, size: size))
            root.wantsLayer = layered
            controller.view.removeFromSuperview()
            controller.view.frame = root.bounds
            controller.view.autoresizingMask = [.width, .height]
            root.addSubview(controller.view)
            window.contentView = root
            window.orderFrontRegardless()
            spin(0.5)
            controller.table.sync()
            controller.refresh()
            root.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            spin(0.3)
            print("DIAG ===== layered \(layered) window visible \(window.isVisible) occlusion visible \(window.occlusionState.contains(.visible)) screen \(String(describing: window.screen?.frame)) report \(controller.layoutReport)")
            if !layered { tree(root) }
            let outline = controller.table.outline
            let visible = outline.rows(in: outline.visibleRect)
            print("DIAG outline rows \(outline.numberOfRows) visible \(visible) visibleRect \(outline.visibleRect) frame \(outline.frame) rowView0 \(String(describing: outline.rowView(atRow: 0, makeIfNecessary: false)?.frame)) cell00 \(String(describing: outline.view(atColumn: 0, row: 0, makeIfNecessary: false).map { type(of: $0) }))")

            // (a) cacheDisplay of the root
            let a = root.bitmapImageRepForCachingDisplay(in: root.bounds)
            if let a { root.cacheDisplay(in: root.bounds, to: a) }
            print("DIAG (a) cacheDisplay root: \(stats(a))")
            // (b) cacheDisplay of the scroll view alone
            let scroll = controller.table.scroll
            let b = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds)
            if let b { scroll.cacheDisplay(in: scroll.bounds, to: b) }
            print("DIAG (b) cacheDisplay scroll: \(stats(b))")
            // (c) layer.render(in:)
            if let layer = root.layer,
               let c = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
               let ctx = NSGraphicsContext(bitmapImageRep: c) {
                layer.render(in: ctx.cgContext)
                print("DIAG (c) layer.render: \(stats(c))")
            } else {
                print("DIAG (c) layer.render: no layer")
            }
            // (d) displayIgnoringOpacity into a bitmap context
            if let d = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
               let ctx = NSGraphicsContext(bitmapImageRep: d) {
                root.displayIgnoringOpacity(root.bounds, in: ctx)
                print("DIAG (d) displayIgnoringOpacity: \(stats(d))")
            }
            // (e) the window server's picture of the window
            if let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                                   [.boundsIgnoreFraming]) {
                print("DIAG (e) window server: \(stats(NSBitmapImageRep(cgImage: image)))")
            } else {
                print("DIAG (e) window server: no image")
            }
            // (f) PDF data of the root (vector path, independent of layers)
            let pdf = root.dataWithPDF(inside: root.bounds)
            print("DIAG (f) pdf bytes \(pdf.count)")
            window.orderOut(nil)
        }
    }
}
