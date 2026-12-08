import Foundation
import XCTest
@testable import LIFAnalysis

/// Odak against the reference tools' committed outputs (Tests/Fixtures/analysis/expected/, produced by
/// `.github/workflows/validate-analysis.yml`: the auto-QC counter macro in ImageJ 1.54f and CellProfiler 4.2.8), with
/// the spec's gates: puncta — same maxima and classes per cell, class differences only at float ties (< 1 % of spots),
/// equal counts and redMinimum; cells — IoU ≥ 0.9 for ≥ 95 % of objects (nuclei and cells separately).
/// The fixture format is documented in Tests/Fixtures/analysis/README.md.
final class ReferenceValidationTests: XCTestCase {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/analysis")
    static let fixtures = ["dense", "dimnoisy", "sparse", "touching"]

    struct Manifest: Decodable {
        struct Planes: Decodable { let red, green, nuclei: String }
        struct Puncta: Decodable { let spotSizeMicrons, peakNstd, redMinimumSD, rThresh: Double }
        struct Segmentation: Decodable {
            let nucleusDiameterMicrons: [Double]
            let nucleusDiameterPixels: [Int]
            let propagationLambda: Double
            let discardBorderNuclei: Bool
        }
        let name: String
        let width, height: Int
        let pixelSizeMicrons: Double
        let planes: Planes
        let cells: String
        let puncta: Puncta
        let segmentation: Segmentation
    }

    struct Fixture {
        let manifest: Manifest
        let red, green, nuclei: Image2D<Float>
        let cells: [CellMask]
    }

    static func load(_ name: String) throws -> Fixture {
        let dir = root.appendingPathComponent(name)
        let m = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
        func plane(_ file: String) throws -> Image2D<Float> {
            let data = try Data(contentsOf: dir.appendingPathComponent(file))
            XCTAssertEqual(data.count, m.width * m.height * 2, file)
            var pixels = [Float](repeating: 0, count: m.width * m.height)
            data.withUnsafeBytes { raw in
                for i in 0..<pixels.count { pixels[i] = Float(UInt16(raw[2 * i]) | UInt16(raw[2 * i + 1]) << 8) }
            }
            return Image2D(width: m.width, height: m.height, pixels: pixels)
        }
        let labels = try readLabels(dir.appendingPathComponent(m.cells), width: m.width, height: m.height)
        let ids = Set(labels.filter { $0 > 0 }).sorted()
        let cells = ids.map { id in CellMask(id: Int(id), width: m.width, height: m.height, bits: labels.map { $0 == id }) }
        return Fixture(manifest: m, red: try plane(m.planes.red), green: try plane(m.planes.green),
                       nuclei: try plane(m.planes.nuclei), cells: cells)
    }

    /// `# odak-labels/1 <w> <h>` then `y x length label` runs.
    static func readLabels(_ url: URL, width: Int, height: Int) throws -> [Int32] {
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.first.map(String.init), "# odak-labels/1 \(width) \(height)", url.lastPathComponent)
        var labels = [Int32](repeating: 0, count: width * height)
        for line in lines.dropFirst() {
            let f = line.split(separator: " ").compactMap { Int($0) }
            guard f.count == 4 else { continue }
            for x in f[1]..<(f[1] + f[2]) { labels[f[0] * width + x] = Int32(f[3]) }
        }
        return labels
    }

    static func readCSV(_ url: URL) throws -> [[String: String]] {
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        guard let header = lines.first?.split(separator: ",").map(String.init) else { return [] }
        return lines.dropFirst().map { line in
            Dictionary(uniqueKeysWithValues: zip(header, line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)))
        }
    }

    func expectedDirectory(_ name: String) throws -> URL {
        let dir = Self.root.appendingPathComponent("expected").appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("fiji-spots.csv").path) else {
            throw XCTSkip("no reference outputs committed yet for \(name)")
        }
        return dir
    }

    func testPunctaMatchTheAutoQCCounterMacro() throws {
        var totalSpots = 0, tieDiffs = 0
        for name in Self.fixtures {
            let expected = try expectedDirectory(name)
            let f = try Self.load(name)
            let m = f.manifest
            let p = PunctaParameters(spotSizeMicrons: m.puncta.spotSizeMicrons, peakNstd: m.puncta.peakNstd,
                                     redMinimumSD: m.puncta.redMinimumSD, rThresh: m.puncta.rThresh)
            let d = try Puncta.detect(red: f.red, green: f.green, cells: f.cells, pixelWidthMicrons: m.pixelSizeMicrons,
                                      pixelHeightMicrons: m.pixelSizeMicrons, z: 0, parameters: p, isCancelled: { false })
            let refSpots = try Self.readCSV(expected.appendingPathComponent("fiji-spots.csv"))
            let refCells = try Self.readCSV(expected.appendingPathComponent("fiji-cells.csv"))
            XCTAssertEqual(refCells.count, f.cells.count, "\(name): cells")
            var redMinimum: [Int: Double] = [:]
            for row in refCells {
                let id = Int(row["cell"]!)!
                guard let stats = d.redStatisticsByCell[id] else { XCTFail("\(name): no statistics for cell \(id)"); continue }
                let odak = Puncta.redMinimum(stats, parameters: p)
                let ref = Double(row["redMinimum"]!)!
                redMinimum[id] = ref
                XCTAssertEqual(String(format: "%.3f", odak), String(format: "%.3f", ref), "\(name) cell \(id): redMinimum")
                let own = d.spots.filter { $0.cell == id }
                XCTAssertEqual(own.filter { $0.cls == .black }.count, Int(row["nBlack"]!), "\(name) cell \(id): nBlack")
                XCTAssertEqual(own.filter { $0.cls == .red }.count, Int(row["nRed"]!), "\(name) cell \(id): nRed")
                XCTAssertEqual(own.filter { $0.cls == .yellow }.count, Int(row["nYellow"]!), "\(name) cell \(id): nYellow")
                let cell = f.cells.first { $0.id == id }!
                XCTAssertEqual(cell.bounds.minX, Int(row["X_tl"]!), "\(name) cell \(id): X_tl")
                XCTAssertEqual(cell.bounds.minY, Int(row["Y_tl"]!), "\(name) cell \(id): Y_tl")
                XCTAssertEqual(Double(cell.area) * m.pixelSizeMicrons * m.pixelSizeMicrons, Double(row["CellArea"]!)!,
                               "\(name) cell \(id): CellArea")
            }
            struct Key: Hashable { let cell, x, y: Int }
            var odak: [Key: Spot] = [:]
            for s in d.spots { odak[Key(cell: s.cell, x: s.x, y: s.y)] = s }
            XCTAssertEqual(d.spots.count, refSpots.count, "\(name): number of spots")
            for row in refSpots {
                let key = Key(cell: Int(row["cell"]!)!, x: Int(row["x"]!)!, y: Int(row["y"]!)!)
                guard let s = odak[key] else { XCTFail("\(name): Fiji spot \(key) not found by Odak"); continue }
                let r = Double(row["red"]!)!, g = Double(row["green"]!)!
                XCTAssertEqual(Double(s.red), r, "\(name) \(key): R")
                XCTAssertEqual(Double(s.green), g, "\(name) \(key): G")
                if s.cls.rawValue != row["class"]! {
                    let minimum = redMinimum[key.cell] ?? 0
                    let tie = abs(r - g * m.puncta.rThresh) <= 1e-4 * max(abs(r), abs(g * m.puncta.rThresh))
                        || abs(r - minimum) <= 1e-4 * abs(minimum)
                    if tie { tieDiffs += 1 } else { XCTFail("\(name) \(key): class \(s.cls.rawValue), Fiji \(row["class"]!)") }
                }
            }
            totalSpots += refSpots.count
        }
        XCTAssertGreaterThan(totalSpots, 0)
        XCTAssertLessThan(Double(tieDiffs), 0.01 * Double(totalSpots), "class differences at float ties")
    }

    func testCellsMatchCellProfiler() throws {
        var matched = ["nuclei": 0, "cells": 0], objects = ["nuclei": 0, "cells": 0]
        for name in Self.fixtures {
            let expected = try expectedDirectory(name)
            guard FileManager.default.fileExists(atPath: expected.appendingPathComponent("cp-cells.rle").path) else {
                throw XCTSkip("no CellProfiler reference committed for \(name)")
            }
            let f = try Self.load(name)
            let m = f.manifest
            var sp = SegmentationParameters()
            sp.nucleusDiameterMicrons = m.segmentation.nucleusDiameterMicrons[0]...m.segmentation.nucleusDiameterMicrons[1]
            sp.propagationLambda = m.segmentation.propagationLambda
            sp.discardBorderNuclei = m.segmentation.discardBorderNuclei
            let range = sp.nucleusDiameterPixels(pixelSizeMicrons: m.pixelSizeMicrons)
            XCTAssertEqual([range.lowerBound, range.upperBound], m.segmentation.nucleusDiameterPixels)
            let nuclei = Segmentation.nuclei(f.nuclei, pixelSizeMicrons: m.pixelSizeMicrons, sp, isCancelled: { false })
            let cells = Segmentation.cells(nuclei: nuclei, cytoplasm: Segmentation.cytoplasmImage(red: f.red, green: f.green), sp)
            for (kind, odak) in [("nuclei", nuclei.labels), ("cells", cells.cells.labelMap(width: m.width, height: m.height))] {
                let ref = try Self.readLabels(expected.appendingPathComponent("cp-\(kind).rle"), width: m.width, height: m.height)
                let (good, count) = Self.iouMatches(reference: ref, odak: odak)
                matched[kind]! += good
                objects[kind]! += count
                print("ReferenceValidation \(name) \(kind): \(good)/\(count) objects with IoU ≥ 0.9")
            }
        }
        for kind in ["nuclei", "cells"] {
            XCTAssertGreaterThan(objects[kind]!, 0)
            XCTAssertGreaterThanOrEqual(Double(matched[kind]!), 0.95 * Double(objects[kind]!), "\(kind): IoU ≥ 0.9 for ≥ 95 %")
        }
    }

    /// Reference objects whose best IoU with an Odak object is ≥ 0.9, and max(#reference, #Odak).
    static func iouMatches(reference: [Int32], odak: [Int32]) -> (Int, Int) {
        var pairs: [Int64: Int] = [:], areaR: [Int32: Int] = [:], areaO: [Int32: Int] = [:]
        for i in 0..<reference.count {
            let a = reference[i], b = odak[i]
            if a != 0 { areaR[a, default: 0] += 1 }
            if b != 0 { areaO[b, default: 0] += 1 }
            if a != 0 && b != 0 { pairs[Int64(a) << 32 | Int64(b), default: 0] += 1 }
        }
        var best: [Int32: Double] = [:]
        for (key, n) in pairs {
            let a = Int32(key >> 32), b = Int32(truncatingIfNeeded: key)
            let iou = Double(n) / Double(areaR[a]! + areaO[b]! - n)
            best[a] = max(best[a] ?? 0, iou)
        }
        return (best.values.filter { $0 >= 0.9 }.count, max(areaR.count, areaO.count))
    }
}
