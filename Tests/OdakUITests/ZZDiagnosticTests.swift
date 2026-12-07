import XCTest
import SwiftUI
import AppKit
import LIFKit
import LIFRender
import OdakCore
@testable import OdakUI

/// TEMPORARY diagnostic (Task 14): does hosting the canvas status chips leave work on the main thread?
final class ZZDiagnosticTests: XCTestCase {
    @MainActor
    private func host<V: View>(_ view: V, size: CGSize) {
        _ = NSApplication.shared
        for dark in [false, true] {
            let hosting = NSHostingView(rootView: view.localized(L10n(code: "en")).frame(width: size.width, height: size.height))
            hosting.frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            hosting.display()
            if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
            }
            window.contentView = nil
            window.close()
        }
    }

    @MainActor
    private func measure(_ label: String) async {
        var gaps: [Double] = []
        var last = ProcessInfo.processInfo.systemUptime
        let end = last + 1.5
        while ProcessInfo.processInfo.systemUptime < end {
            try? await Task.sleep(nanoseconds: 5_000_000)
            let now = ProcessInfo.processInfo.systemUptime
            gaps.append(now - last)
            last = now
        }
        let sorted = gaps.sorted()
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        print("DIAG \(label): ticks \(gaps.count) p95 \(String(format: "%.1f", p95 * 1000)) ms max \(String(format: "%.1f", (sorted.last ?? 0) * 1000)) ms")
    }

    @MainActor
    func testDiagnoseCanvasChips() async throws {
        await measure("baseline")
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "diag")
        await measure("baseline with activity")
        ProcessInfo.processInfo.endActivity(activity)
        await measure("baseline after activity")
        let stats = ClippingStats(below: 0.021, atOrAbove: 0.004, channels: [:])
        host(ClippingLegend(stats: stats), size: CGSize(width: 400, height: 60))
        await measure("after legend")
        host(SoloChip(name: "Ch2", color: .green, onExit: {}), size: CGSize(width: 400, height: 60))
        await measure("after solo chip")
        host(ZoomCapsule(viewport: ViewportModel()), size: CGSize(width: 400, height: 60))
        await measure("after zoom capsule")
        host(KeyCap("Esc").canvasChrome(), size: CGSize(width: 400, height: 60))
        await measure("after keycap chrome")
        host(Button(action: {}) { Text("x").padding(4).background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.12))) }
                .buttonStyle(.plain).canvasChrome(), size: CGSize(width: 400, height: 60))
        await measure("after plain button chrome")
    }
}
