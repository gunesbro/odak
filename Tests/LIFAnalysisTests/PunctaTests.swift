import Foundation
import XCTest
import LIFKit
@testable import LIFAnalysis

final class PunctaTests: XCTestCase {
    // MARK: step 6 — classification truth table

    func testClassificationTruthTable() {
        let c = Puncta.classify(red:green:redMinimum:rThresh:)
        XCTAssertEqual(c(99, 0, 100, 2), .black)        // R < redMinimum → black, whatever G
        XCTAssertEqual(c(99, 1000, 100, 2), .black)
        XCTAssertEqual(c(100, 0, 100, 2), .red)         // R = redMinimum is not below it; G = 0 → red-only
        XCTAssertEqual(c(201, 100, 100, 2), .red)       // R > G·rThresh → red
        XCTAssertEqual(c(200, 100, 100, 2), .yellow)    // R = G·rThresh: strict ">" → yellow
        XCTAssertEqual(c(150, 100, 100, 2), .yellow)
        XCTAssertEqual(c(0, 0, 0, 2), .yellow)          // R = G = 0 = redMinimum: not black, 0 > 0 false → yellow
        XCTAssertEqual(c(1, 0, -5, 0), .red)            // rThresh 0: any R > 0 is red
    }

    func testClassifyRecomputesFromStatisticsAndKeepsOrder() {
        let stats = IJStatistics(pixelCount: 10, mean: 100, standardDeviation: 20)
        let spots = [Spot(x: 1, y: 1, z: 0, cell: 7, red: 110, green: 10, cls: .black),
                     Spot(x: 2, y: 1, z: 0, cell: 7, red: 130, green: 60, cls: .black),
                     Spot(x: 3, y: 1, z: 0, cell: 7, red: 130, green: 70, cls: .black),
                     Spot(x: 4, y: 1, z: 0, cell: 9, red: 5, green: 1, cls: .yellow)]   // cell without statistics
        let d = DetectedSpots(spots: spots, redMinimumByCell: [7: 120], outsideCells: 0,
                              redStatisticsByCell: [7: stats], dogStandardDeviation: 1, prominence: 2)
        var p = PunctaParameters()                                   // redMinimum = 100 + 1·20 = 120
        XCTAssertEqual(Puncta.classify(d, parameters: p).map(\.cls), [.black, .red, .yellow, .yellow])
        p.redMinimumSD = 0                                           // redMinimum = 100
        XCTAssertEqual(Puncta.classify(d, parameters: p).map(\.cls), [.red, .red, .yellow, .yellow])
        p.rThresh = 1.5                                              // 130 > 60·1.5 = 90, 130 > 105
        XCTAssertEqual(Puncta.classify(d, parameters: p).map(\.cls), [.red, .red, .red, .yellow])
        XCTAssertEqual(Puncta.classify(d, parameters: p).map(\.x), [1, 2, 3, 4])
    }

    // MARK: detect

    func testDetectFindsSyntheticPunctaWithExpectedClasses() {
        let f = SyntheticLC3.make(seed: 7)
        let d = Puncta.detect(red: f.red, green: f.green, cells: f.cells, pixelSizeMicrons: f.pixelSizeMicrons, z: 0,
                              parameters: PunctaParameters(), countOutsideCells: true, isCancelled: { false })
        XCTAssertEqual(d.spots.count, f.spots.count)
        for t in f.spots {
            let hit = d.spots.first { abs($0.x - t.x) <= 1 && abs($0.y - t.y) <= 1 }
            XCTAssertEqual(hit?.cell, t.cell, "spot at \(t.x),\(t.y)")
            XCTAssertEqual(hit?.cls, t.expected, "spot at \(t.x),\(t.y)")
        }
        XCTAssertEqual(d.outsideCells, 0)
        XCTAssertEqual(Set(d.redMinimumByCell.keys), Set(f.cells.map(\.id)))
        // classify with the detect parameters reproduces detect's classes.
        XCTAssertEqual(Puncta.classify(d, parameters: PunctaParameters()), d.spots)
    }

    func testZeroCellsGiveAnEmptyResult() {
        let f = SyntheticLC3.make(seed: 3, cells: 2, spots: 2, width: 64, height: 48)
        let d = Puncta.detect(red: f.red, green: f.green, cells: [], pixelSizeMicrons: 0.1, z: 0,
                              parameters: PunctaParameters(), countOutsideCells: true, isCancelled: { false })
        XCTAssertTrue(d.spots.isEmpty)
        XCTAssertTrue(d.redMinimumByCell.isEmpty)
        XCTAssertFalse(d.wasCancelled)
        XCTAssertGreaterThan(d.outsideCells ?? 0, 0)             // its puncta are all outside (no) cells
        XCTAssertFalse(d.prominence.isNaN)
    }

    func testEmptyBorderAndMismatchedCellsAreValid() {
        let f = SyntheticLC3.make(seed: 5, cells: 1, spots: 3, width: 64, height: 48)
        let w = f.width, h = f.height
        let empty = CellMask(id: 10, width: w, height: h, bits: [Bool](repeating: false, count: w * h))
        // A cell touching the top and left borders, with no punctum: zero maxima, still a row.
        let corner = CellMask(id: 11, width: w, height: h, bits: (0..<w * h).map { $0 % w < 3 && $0 / w < 3 })
        let wrong = CellMask(id: 12, width: 8, height: 8, bits: [Bool](repeating: true, count: 64))
        let d = Puncta.detect(red: f.red, green: f.green, cells: f.cells + [empty, corner, wrong],
                              pixelSizeMicrons: f.pixelSizeMicrons, z: 0, parameters: PunctaParameters(),
                              isCancelled: { false })
        XCTAssertEqual(d.spots.filter { $0.cell == 1 }.count, 3)
        XCTAssertTrue(d.spots.allSatisfy { $0.cell == 1 })
        XCTAssertEqual(d.redStatisticsByCell[10]?.pixelCount, 0)
        XCTAssertNil(d.redMinimumByCell[10])
        XCTAssertEqual(d.redStatisticsByCell[11]?.pixelCount, 9)
        XCTAssertNotNil(d.redMinimumByCell[11])
        XCTAssertFalse(d.redMinimumByCell.values.contains { $0.isNaN })
        XCTAssertEqual(d.redStatisticsByCell[12]?.pixelCount, 0)
    }

    func testFlatImageHasNoMaximaAndNoNaN() {
        // An all-zero image blurs to exactly 0 → DoG SD 0 → prominence 0, max = min → no maxima.
        let flat = Image2D<Float>(width: 32, height: 32, repeating: 0)
        let cell = CellMask(id: 1, width: 32, height: 32, bits: [Bool](repeating: true, count: 1024))
        let d = Puncta.detect(red: flat, green: flat, cells: [cell], pixelSizeMicrons: 0.1, z: 0,
                              parameters: PunctaParameters(), countOutsideCells: true, isCancelled: { false })
        XCTAssertTrue(d.spots.isEmpty)
        XCTAssertEqual(d.dogStandardDeviation, 0)
        XCTAssertEqual(d.prominence, 0)
        XCTAssertEqual(d.redMinimumByCell[1], 0)
        XCTAssertEqual(d.outsideCells, 0)
    }

    func testCancellationAtEveryPoll() {
        let f = SyntheticLC3.make(seed: 11, cells: 40, spots: 2, width: 160, height: 160)
        func run(cancelAfter n: Int) -> (DetectedSpots, polls: Int) {
            var polls = 0
            let d = Puncta.detect(red: f.red, green: f.green, cells: f.cells, pixelSizeMicrons: 0.1, z: 0,
                                  parameters: PunctaParameters(), countOutsideCells: true,
                                  isCancelled: { polls += 1; return polls > n })
            return (d, polls)
        }
        let (full, total) = run(cancelAfter: .max)
        XCTAssertFalse(full.wasCancelled)
        XCTAssertGreaterThan(total, 4)              // stages + several batches of cells
        for n in 0..<total {
            let (d, _) = run(cancelAfter: n)
            XCTAssertTrue(d.wasCancelled, "cancel after \(n) polls")
            XCTAssertTrue(d.spots.isEmpty)
        }
    }

    func testParallelDetectionIsDeterministic() {
        let f = SyntheticLC3.make(seed: 13, cells: 25, spots: 3, width: 200, height: 200)
        let runs = (0..<3).map { _ in
            Puncta.detect(red: f.red, green: f.green, cells: f.cells, pixelSizeMicrons: 0.1, z: 0,
                          parameters: PunctaParameters(), countOutsideCells: true, isCancelled: { false })
        }
        XCTAssertFalse(runs[0].spots.isEmpty)
        for r in runs.dropFirst() {
            XCTAssertEqual(r.spots, runs[0].spots)
            XCTAssertEqual(r.redStatisticsByCell, runs[0].redStatisticsByCell)
            XCTAssertEqual(r.outsideCells, runs[0].outsideCells)
        }
        // Each cell alone (fresh workspace, serial) gives the same spots as the batched parallel run.
        for cell in f.cells.prefix(5) {
            let alone = Puncta.detect(red: f.red, green: f.green, cells: [cell], pixelSizeMicrons: 0.1, z: 0,
                                      parameters: PunctaParameters(), isCancelled: { false })
            XCTAssertEqual(alone.spots, runs[0].spots.filter { $0.cell == cell.id })
        }
    }

    // MARK: input checks and extreme values

    func testRefusedInputsGiveErrorsNotCrashes() {
        let a = Image2D<Float>(width: 16, height: 16, repeating: 1), b = Image2D<Float>(width: 16, height: 15, repeating: 1)
        let d = Puncta.detect(red: a, green: b, cells: [], pixelSizeMicrons: 0.1, z: 0, parameters: PunctaParameters(),
                              isCancelled: { false })
        XCTAssertEqual(d.failure, .channelSizeMismatch(redWidth: 16, redHeight: 16, greenWidth: 16, greenHeight: 15))
        XCTAssertTrue(d.spots.isEmpty)
        XCTAssertThrowsError(try Puncta.detect(red: a, green: b, cells: [], pixelWidthMicrons: 0.1, pixelHeightMicrons: 0.1,
                                               z: 0, parameters: PunctaParameters(), isCancelled: { false }))
        XCTAssertThrowsError(try Puncta.detect(red: a, green: a, cells: [], pixelWidthMicrons: 0.1, pixelHeightMicrons: 0.12,
                                               z: 0, parameters: PunctaParameters(), isCancelled: { false })) {
            XCTAssertEqual($0 as? PunctaError, .nonSquarePixels(widthMicrons: 0.1, heightMicrons: 0.12))
            XCTAssertTrue(String(describing: $0).contains("square pixels"))
        }
        XCTAssertThrowsError(try Puncta.detect(red: a, green: a, cells: [], pixelWidthMicrons: 0, pixelHeightMicrons: 0,
                                               z: 0, parameters: PunctaParameters(), isCancelled: { false }))
        let ok = try? Puncta.detect(red: a, green: a, cells: [], pixelWidthMicrons: 0.1, pixelHeightMicrons: 0.1, z: 4,
                                    parameters: PunctaParameters(rThresh: 3), isCancelled: { false })
        XCTAssertEqual(ok?.parameters, PunctaParameters(rThresh: 3))
        XCTAssertEqual(ok?.pixelSizeMicrons, 0.1)
        XCTAssertEqual(ok?.z, 4)
    }

    func testParameterValidation() throws {
        XCTAssertEqual(try PunctaParameters().validated(), PunctaParameters())
        let bad: [PunctaParameters] = [
            PunctaParameters(spotSizeMicrons: 0), PunctaParameters(spotSizeMicrons: .infinity),
            PunctaParameters(spotSizeMicrons: 1e20), PunctaParameters(spotSizeMicrons: .nan),
            PunctaParameters(peakNstd: -1), PunctaParameters(redMinimumSD: .infinity),
            PunctaParameters(rThresh: 0), PunctaParameters(rThresh: -2),
        ]
        for p in bad { XCTAssertThrowsError(try p.validated(), "\(p)") }
        XCTAssertNoThrow(try PunctaParameters(redMinimumSD: -1).validated())   // "mean − 1 SD" is allowed
    }

    func testHugeAndInfiniteSigmaDoNotTrap() {
        // ImageJ's (int) casts saturate; the port clamps instead of trapping. Unvalidated entry point on purpose.
        let f = SyntheticLC3.make(seed: 17, cells: 1, spots: 2, width: 48, height: 40)
        for (spot, pixel) in [(1e20, 0.1), (Double.infinity, 0.1), (0.1, 1e-300), (Double.nan, 0.1), (-1, 0.1)] {
            let d = Puncta.detect(red: f.red, green: f.green, cells: f.cells, pixelSizeMicrons: pixel, z: 0,
                                  parameters: PunctaParameters(spotSizeMicrons: spot), countOutsideCells: true,
                                  isCancelled: { false })
            XCTAssertFalse(d.wasCancelled, "spotSize \(spot), pixel \(pixel)")
        }
        var image = Image2D<Float>(width: 20, height: 10, repeating: 3)
        GaussianBlur.blur(&image, sigmaX: 1e300, sigmaY: .infinity)
        GaussianBlur.blur(&image, sigmaX: .nan, sigmaY: 4e19)
        XCTAssertEqual(GaussianBlur.makeGaussianKernel(sigma: 1e20, accuracy: 0.0002, maxRadius: 10).kernel.count, 50)
        XCTAssertEqual(GaussianBlur.makeGaussianKernel(sigma: .nan, accuracy: 0.0002, maxRadius: 10).kernel.count, 1)
        XCTAssertEqual(RankFilter.lineRadii(radius: .infinity).count, 2001)
        XCTAssertEqual(RankFilter.lineRadii(radius: .nan), [0, 1, 0])   // Java: (int)NaN = 0 → r² = 1
        XCTAssertEqual(GaussianBlur.javaInt(1e30), Int(Int32.max))
        XCTAssertEqual(GaussianBlur.javaInt(-1e30), Int(Int32.min))
        XCTAssertEqual(GaussianBlur.javaInt(-2.7), -2)
    }

    // MARK: input equivalence (Review Focus 2)

    /// A plane of `width × height` samples from `values` (row-major), little-endian, with optional channel
    /// interleaving: `stride` samples per pixel, this channel at `channel`.
    func plane(_ values: [Int], width: Int, height: Int, bytes: Int, bitDepth: Int, stride: Int = 1,
               channel: Int = 0) -> LIFPlane {
        let pixelStride = bytes * stride
        var data = [UInt8](repeating: 0, count: width * height * pixelStride)
        for (i, v) in values.enumerated() {
            let o = i * pixelStride + channel * bytes
            data[o] = UInt8(v & 0xff)
            if bytes == 2 { data[o + 1] = UInt8(v >> 8) }
        }
        // The plane starts at this channel's first sample, as LIFKit hands out interleaved channels.
        let slice = Data(data[(channel * bytes)...])
        return LIFPlane(width: width, height: height, bytesPerSample: bytes, bitDepth: bitDepth,
                        rowBytes: width * pixelStride, pixelStride: pixelStride, data: slice)
    }

    func testBitDepthAndInterleavingDoNotChangeSpotsOrClasses() {
        let f = SyntheticLC3.make(seed: 21, cells: 4, spots: 5, width: 128, height: 112, maxValue: 255 * 4)
        let red8 = f.red.pixels.map { Int($0) / 4 }, green8 = f.green.pixels.map { Int($0) / 4 }
        func run(_ red: LIFPlane, _ green: LIFPlane) -> [Spot] {
            Puncta.detect(red: Image2D(plane: red), green: Image2D(plane: green), cells: f.cells,
                          pixelSizeMicrons: f.pixelSizeMicrons, z: 0, parameters: PunctaParameters(),
                          isCancelled: { false }).spots
        }
        let w = f.width, h = f.height
        let base = run(plane(red8, width: w, height: h, bytes: 1, bitDepth: 8),
                       plane(green8, width: w, height: h, bytes: 1, bitDepth: 8))
        XCTAssertFalse(base.isEmpty)
        func key(_ s: [Spot]) -> [String] { s.map { "\($0.cell):\($0.x),\($0.y):\($0.cls)" } }
        // 12-bit (×16, exact in float) and 16-bit (×257) planes.
        let s12 = run(plane(red8.map { $0 * 16 }, width: w, height: h, bytes: 2, bitDepth: 12),
                      plane(green8.map { $0 * 16 }, width: w, height: h, bytes: 2, bitDepth: 12))
        let s16 = run(plane(red8.map { $0 * 257 }, width: w, height: h, bytes: 2, bitDepth: 16),
                      plane(green8.map { $0 * 257 }, width: w, height: h, bytes: 2, bitDepth: 16))
        XCTAssertEqual(key(s12), key(base))
        XCTAssertEqual(key(s16), key(base))
        // Pixel-interleaved RGB (green = G, red = R of one 3-sample pixel).
        var rgb = [Int](repeating: 0, count: w * h * 3)
        for i in 0..<w * h { rgb[3 * i] = red8[i]; rgb[3 * i + 1] = green8[i]; rgb[3 * i + 2] = 7 }
        func interleaved(_ c: Int) -> LIFPlane {
            var all = [UInt8](repeating: 0, count: rgb.count)
            for i in 0..<rgb.count { all[i] = UInt8(rgb[i]) }
            return LIFPlane(width: w, height: h, bytesPerSample: 1, bitDepth: 8, rowBytes: w * 3, pixelStride: 3,
                            data: Data(all[c...]))
        }
        XCTAssertEqual(Image2D<Float>(plane: interleaved(0)).pixels, red8.map(Float.init))
        let sRGB = run(interleaved(0), interleaved(1))
        XCTAssertEqual(key(sRGB), key(base))
        // G = 0 everywhere: every spot at or above redMinimum is red-only.
        let zeros = plane([Int](repeating: 0, count: w * h), width: w, height: h, bytes: 1, bitDepth: 8)
        let redOnly = run(plane(red8, width: w, height: h, bytes: 1, bitDepth: 8), zeros)
        XCTAssertFalse(redOnly.isEmpty)
        XCTAssertTrue(redOnly.allSatisfy { $0.cls == .red || $0.cls == .black })
        XCTAssertTrue(redOnly.contains { $0.cls == .red })
    }

    // MARK: parameters

    func testParametersDefaultsAndLossyDecoding() throws {
        let p = PunctaParameters()
        XCTAssertEqual(p.spotSizeMicrons, 0.1)
        XCTAssertEqual(p.peakNstd, 2)
        XCTAssertEqual(p.redMinimumSD, 1)
        XCTAssertEqual(p.rThresh, 2)
        XCTAssertEqual(PunctaParameters.dogMultiplier, 5)
        let decoded = try JSONDecoder().decode(PunctaParameters.self, from: Data(#"{"rThresh": 3, "future": 1}"#.utf8))
        XCTAssertEqual(decoded, PunctaParameters(rThresh: 3))
        let round = try JSONDecoder().decode(PunctaParameters.self, from: JSONEncoder().encode(decoded))
        XCTAssertEqual(round, decoded)
    }
}
