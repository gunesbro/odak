import XCTest
@testable import LIFAnalysis

final class PunctaPerformanceTests: XCTestCase {
    /// 1024 × 1024 detection (both medians, two blurs, per-cell maxima): < 500 ms in a release build on macOS.
    /// Debug builds and Linux only print the time.
    func testDetect1024Timing() {
        let f = SyntheticLC3.make(seed: 99, cells: 16, spots: 8, width: 1024, height: 1024, pixelSizeMicrons: 0.1)
        let clock = ContinuousClock()
        var best = Duration.seconds(1000)
        var spots = 0
        #if DEBUG
        let runs = 1
        #else
        let runs = 3
        #endif
        for _ in 0..<runs {
            let t = clock.measure {
                spots = Puncta.detect(red: f.red, green: f.green, cells: f.cells, pixelSizeMicrons: 0.1, z: 0,
                                      parameters: PunctaParameters(), isCancelled: { false }).spots.count
            }
            best = min(best, t)
        }
        print("LIFAnalysis: 1024×1024 detect, 16 cells, \(spots) spots: best of \(runs) = \(best)")
        XCTAssertGreaterThan(spots, 0)
        #if os(macOS) && !DEBUG
        XCTAssertLessThan(best, .milliseconds(500))
        #endif
    }
}
