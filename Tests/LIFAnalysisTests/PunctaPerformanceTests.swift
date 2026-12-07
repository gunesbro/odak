import XCTest
@testable import LIFAnalysis

/// Release gate: `swift test -c release --filter PunctaPerformanceTests` (macOS CI). 1024 × 1024, 64 cells
/// (8 puncta each): both medians, both blurs, statistics and Find Maxima per cell must take < 500 ms in a release
/// build on macOS. Debug builds use a 256 × 256 field and only print the time.
final class PunctaPerformanceTests: XCTestCase {
    func testDetectTiming() {
        #if DEBUG
        let (size, cells, runs) = (256, 16, 1)
        #else
        let (size, cells, runs) = (1024, 64, 5)
        #endif
        let f = SyntheticLC3.make(seed: 99, cells: cells, spots: 8, width: size, height: size, pixelSizeMicrons: 0.1)
        let clock = ContinuousClock()
        var best = Duration.seconds(1000)
        var spots = 0
        for _ in 0..<runs {
            let t = clock.measure {
                spots = Puncta.detect(red: f.red, green: f.green, cells: f.cells, pixelSizeMicrons: 0.1, z: 0,
                                      parameters: PunctaParameters(), isCancelled: { false }).spots.count
            }
            best = min(best, t)
        }
        print("LIFAnalysis: \(size)×\(size) detect, \(cells) cells, \(spots) spots, "
              + "\(ProcessInfo.processInfo.activeProcessorCount) CPUs: best of \(runs) = \(best)")
        XCTAssertGreaterThan(spots, cells * 4)
        #if os(macOS) && !DEBUG
        XCTAssertLessThan(best, .milliseconds(500))
        #endif
    }
}
