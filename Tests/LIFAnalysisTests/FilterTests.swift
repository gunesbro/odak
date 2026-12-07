import XCTest
@testable import LIFAnalysis

/// Small cases whose expected values are worked out by hand from the ImageJ algorithms.
final class FilterTests: XCTestCase {
    // MARK: RankFilters median, radius 1

    func testRadius1KernelIsTheFull3x3Square() {
        // r² = ⌊1⌋ + 1 = 2, kRadius = ⌊√2⌋ = 1, half-width of line ±1 = ⌊√(2 − 1)⌋ = 1 → 3 + 3 + 3 = 9 points.
        XCTAssertEqual(RankFilter.lineRadii(radius: 1), [1, 1, 1])
        // radius 2: r² = 5, kRadius 2, lines ±1: ⌊√4⌋ = 2, ±2: ⌊√1⌋ = 1 → 3 + 5 + 5 + 5 + 3 = 21 points.
        XCTAssertEqual(RankFilter.lineRadii(radius: 2), [1, 2, 2, 2, 1])
    }

    func testMedianOfCornerBlockUsesSquareKernelAndReplicatedEdges() throws {
        // A 2×2 block of 9s in the top-left corner of a 5×5 zero image.
        var px = [Float](repeating: 0, count: 25)
        for (x, y) in [(0, 0), (1, 0), (0, 1), (1, 1)] { px[y * 5 + x] = 9 }
        let out = try XCTUnwrap(RankFilter.median(Image2D(width: 5, height: 5, pixels: px)))
        // (0,0): replicated edges make all 9 samples 9 → 9.
        // (1,0): rows y=-1,0 (both row 0) and 1, columns 0…2: 9,9,0 ×3 → six 9s → 9. (0,1) likewise.
        // (1,1): the 3×3 square holds four 9s and five 0s → 0 (a cross-shaped kernel would give 9).
        // (2,0): columns 1…3 of rows 0,0,1: 9,0,0 ×3 → three 9s → 0.
        let expected: [Float] = [9, 9, 0, 0, 0,
                                 9, 0, 0, 0, 0,
                                 0, 0, 0, 0, 0,
                                 0, 0, 0, 0, 0,
                                 0, 0, 0, 0, 0]
        XCTAssertEqual(out.pixels, expected)
    }

    func testMedianRemovesSingleOutlierAndKeepsRamp() throws {
        var px = (0..<25).map { Float($0 % 5) * 10 }          // columns 0, 10, 20, 30, 40
        px[12] = 1000
        let out = try XCTUnwrap(RankFilter.median(Image2D(width: 5, height: 5, pixels: px)))
        // Every 3×3 window holds three copies each of three adjacent column values (edge columns repeat),
        // so the median is the middle column's value; the outlier is one sample of nine.
        XCTAssertEqual(out.pixels, (0..<25).map { Float($0 % 5) * 10 })
    }

    func testMedianCancels() {
        XCTAssertNil(RankFilter.median(Image2D(width: 4, height: 4, repeating: 1), isCancelled: { true }))
    }

    // MARK: GaussianBlur

    func testKernelForSigmaHalfByHand() {
        // kRadius = ⌈0.5·√(−2 ln 0.0002)⌉ + 1 = ⌈0.5·4.1273⌉ + 1 = 4. Edge correction: r=3 → a = √k[3] / 1 = 1.234e-4,
        // r=2 → a = √k[2] / 2 = 9.16e-3 > previous → stop; it would rewrite only r ≥ 4, so nothing changes.
        // Raw: 1, e^-2, e^-8, e^-18; sum = 1 + 2(0.1353353 + 0.0003355 + 0.0000000152) = 1.2713416.
        let k = GaussianBlur.makeGaussianKernel(sigma: 0.5, accuracy: 0.0002, maxRadius: 100)
        XCTAssertEqual(k.kernel.count, 4)
        let sum = 1.2713416
        let expected = [1 / sum, 0.1353353 / sum, 0.00033546 / sum, 1.523e-8 / sum]
        for (a, b) in zip(k.kernel, expected) { XCTAssertEqual(Double(a), b, accuracy: 1e-6) }
        // Running sums: rsum starts at 0.5 + 0.5·k0 and subtracts each normalised element.
        XCTAssertEqual(Double(k.runningSum[0]), 0.5 - 0.5 / sum, accuracy: 1e-6)
        XCTAssertEqual(Double(k.runningSum[3]), 0, accuracy: 1e-6)
    }

    func testKernelRadiusIsCappedAndNormalisedAnalytically() {
        // σ = 20 at accuracy 0.0002 wants radius 84; the cap is max(maxRadius, 50) = 50, and the sum becomes σ√(2π).
        let k = GaussianBlur.makeGaussianKernel(sigma: 20, accuracy: 0.0002, maxRadius: 10)
        XCTAssertEqual(k.kernel.count, 50)
        XCTAssertEqual(Double(k.kernel[0]), 1 / (20 * (2 * Double.pi).squareRoot()), accuracy: 1e-8)
    }

    func testBlurKeepsConstantImageAndReplicatesEdges() {
        // Normalised kernel + edge pixels standing in for out-of-image pixels → a constant stays constant,
        // on the direct path (σ = 1.5) and on the downscaled one (σ = 12 > 8.5).
        for sigma in [1.5, 12.0] {
            var image = Image2D<Float>(width: 30, height: 20, repeating: 100)
            GaussianBlur.blur(&image, sigmaX: sigma, sigmaY: sigma)
            for v in image.pixels { XCTAssertEqual(v, 100, accuracy: 1e-3, "σ = \(sigma)") }
        }
    }

    func testBlurOfImpulseIsTheKernel() {
        // A single 1 in the middle of a long row: the x pass alone writes the kernel around it.
        var image = Image2D<Float>(width: 41, height: 1, repeating: 0)
        image[20, 0] = 1
        GaussianBlur.blur(&image, sigmaX: 2, sigmaY: 0)
        let k = GaussianBlur.makeGaussianKernel(sigma: 2, accuracy: 0.0002, maxRadius: 41)
        for i in 0..<k.kernel.count {
            XCTAssertEqual(image[20 + i, 0], k.kernel[i])
            XCTAssertEqual(image[20 - i, 0], k.kernel[i])
        }
    }

    func testScaledSigmaUsesMicronsOverPixelSize() throws {
        // spotSize 0.1 µm at 0.05 µm/px → σ₁ = 2 px, σ₂ = 10 px: the DoG equals blur(2) − blur(10).
        var px = [Float](repeating: 10, count: 32 * 24)
        px[12 * 32 + 16] = 500
        let image = Image2D(width: 32, height: 24, pixels: px)
        let dog = try XCTUnwrap(Puncta.differenceOfGaussians(image, pixelSizeMicrons: 0.05, spotSizeMicrons: 0.1))
        var b1 = image, b2 = image
        let sigma1 = MacroNumber.roundTrip(0.1) / 0.05, sigma2 = MacroNumber.roundTrip(0.1 * 5) / 0.05
        XCTAssertEqual(sigma1, 2, accuracy: 1e-12)
        XCTAssertEqual(sigma2, 10, accuracy: 1e-12)
        GaussianBlur.blur(&b1, sigmaX: sigma1, sigmaY: sigma1)
        GaussianBlur.blur(&b2, sigmaX: sigma2, sigmaY: sigma2)
        XCTAssertEqual(dog.pixels, zip(b1.pixels, b2.pixels).map { $0 - $1 })
    }

    func testBlurCancels() {
        var image = Image2D<Float>(width: 8, height: 8, repeating: 1)
        XCTAssertFalse(GaussianBlur.blur(&image, sigmaX: 1, sigmaY: 1, isCancelled: { true }))
    }

    // MARK: statistics

    func testStatisticsUseSampleSDAndMask() {
        // Values 2, 4, 4, 4, 5, 5, 7, 9: mean 5, Σ(v−5)² = 32, sample SD = √(32/7).
        let image = Image2D<Float>(width: 4, height: 3, pixels: [2, 4, 4, 4, 5, 5, 7, 9, 100, 100, 100, 100])
        let mask = (0..<12).map { $0 < 8 }
        let s = IJStatistics(image, mask: mask)
        XCTAssertEqual(s.pixelCount, 8)
        XCTAssertEqual(s.mean, 5)
        XCTAssertEqual(s.standardDeviation, (32.0 / 7).squareRoot(), accuracy: 1e-12)
        let single = IJStatistics(image, mask: (0..<12).map { $0 == 0 })
        XCTAssertEqual(single.standardDeviation, 0)                       // n = 1 → 0, not NaN
        let none = IJStatistics(image, mask: [Bool](repeating: false, count: 12))
        XCTAssertEqual(none.pixelCount, 0)
        XCTAssertEqual(none.mean, 0)                                      // ImageJ: NaN; Odak: 0, never shown
        XCTAssertEqual(none.standardDeviation, 0)
    }

    // MARK: macro number formatting

    func testMacroNumberFormattingByHand() {
        // Non-integers: IJ.d2s(x, 4, 9) then trailing zeros stripped.
        XCTAssertEqual(MacroNumber.string(281.003_174_9), "281.0032")   // 4 decimals for magnitude 3
        XCTAssertEqual(MacroNumber.string(0.5), "0.5")
        XCTAssertEqual(MacroNumber.string(5), "5")                       // integers print as integers
        XCTAssertEqual(MacroNumber.string(0.000_456_789), "0.0004568")   // 4 significant digits when small
        XCTAssertEqual(MacroNumber.roundTrip(281.003_174_9), 281.0032)
        XCTAssertEqual(MacroNumber.fixed(2.5, decimals: 0), "3")         // df[0] rounds HALF_UP
        XCTAssertEqual(MacroNumber.fixed(0.125, decimals: 2), "0.12")    // others HALF_EVEN on the exact value
        XCTAssertEqual(MacroNumber.fixed(0.375, decimals: 2), "0.38")
    }
}
