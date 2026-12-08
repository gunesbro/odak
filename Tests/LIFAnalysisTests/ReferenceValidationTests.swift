import Foundation
import XCTest
@testable import LIFAnalysis

/// Odak against the reference tools' committed outputs (Tests/Fixtures/analysis/expected/, produced by
/// `.github/workflows/validate-analysis.yml`: the auto-QC counter macro in ImageJ 1.54f and CellProfiler 4.2.8).
///
/// Two levels, reported separately:
/// - the **spec gate** (the documented floor): puncta — same maxima per cell, R and G equal, classes equal except at
///   float ties (< 1 % of spots), redMinimum to the 3 decimals the macro's table shows; cells — IoU ≥ 0.9 for ≥ 95 %
///   of objects (nuclei and cells separately, pooled);
/// - the **regression lock**: Odak currently matches the references exactly on these fixtures, so any change is
///   flagged — identical spots, classes and counts (no tie differences), redMinimum equal to the printed double, label
///   images equal pixel for pixel including numbering. A lock failure while the spec gate passes means results moved
///   away from exact equality: re-run validate-analysis and justify the change.
/// Missing fixtures or reference files are failures, never skips. Format: Tests/Fixtures/analysis/README.md.
final class ReferenceValidationTests: XCTestCase {
    static var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/analysis") }
    static let fixtures = ["chain", "dense", "dimnoisy", "edges", "packed", "real12-clump", "real8-clipped", "real8-clump",
                           "real8-dense", "real8-saturated", "sp8", "sparse", "touching"]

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
        let punctaCells: String
        let puncta: Puncta
        let segmentation: Segmentation
        /// nil = 16 (UInt16 little-endian planes); 8 = one byte per sample.
        let bitDepth: Int?
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    /// The file, or a test failure (never a skip: a missing reference must not silently disable the gate).
    static func require(_ url: URL) throws -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("missing \(url.path)")
            throw Failure(description: "missing \(url.lastPathComponent)")
        }
        return url
    }

    struct Fixture {
        let manifest: Manifest
        let red, green, nuclei: Image2D<Float>
        let groundTruth: [CellMask]
        var parameters: PunctaParameters {
            PunctaParameters(spotSizeMicrons: manifest.puncta.spotSizeMicrons, peakNstd: manifest.puncta.peakNstd,
                             redMinimumSD: manifest.puncta.redMinimumSD, rThresh: manifest.puncta.rThresh)
        }
        var segmentation: SegmentationParameters {
            var sp = SegmentationParameters()
            let range = manifest.segmentation.nucleusDiameterMicrons
            sp.nucleusDiameterMicrons = range[0]...range[1]
            sp.propagationLambda = manifest.segmentation.propagationLambda
            sp.discardBorderNuclei = manifest.segmentation.discardBorderNuclei
            return sp
        }
    }

    static func load(_ name: String) throws -> Fixture {
        let dir = root.appendingPathComponent(name)
        let manifestData = try Data(contentsOf: require(dir.appendingPathComponent("manifest.json")))
        let m = try JSONDecoder().decode(Manifest.self, from: manifestData)
        let bytesPerSample: Int
        switch m.bitDepth {
        case nil, 16?: bytesPerSample = 2
        case 8?: bytesPerSample = 1
        case let bits?: throw Failure(description: "\(name): bitDepth \(bits)")
        }
        func plane(_ file: String) throws -> Image2D<Float> {
            let data = try Data(contentsOf: require(dir.appendingPathComponent(file)))
            guard data.count == m.width * m.height * bytesPerSample else { throw Failure(description: "\(name)/\(file): size") }
            let raw = [UInt8](data)
            var pixels = [Float](repeating: 0, count: m.width * m.height)
            for i in 0..<pixels.count {
                pixels[i] = bytesPerSample == 1 ? Float(raw[i]) : Float(UInt16(raw[2 * i]) | UInt16(raw[2 * i + 1]) << 8)
            }
            return Image2D(width: m.width, height: m.height, pixels: pixels)
        }
        let labels = try readLabels(require(dir.appendingPathComponent(m.cells)), width: m.width, height: m.height)
        let ids = Set(labels.filter { $0 > 0 }).sorted()
        let cells = ids.map { id in CellMask(id: Int(id), width: m.width, height: m.height, bits: labels.map { $0 == id }) }
        return Fixture(manifest: m, red: try plane(m.planes.red), green: try plane(m.planes.green),
                       nuclei: try plane(m.planes.nuclei), groundTruth: cells)
    }

    /// `# odak-labels/1 <w> <h>` then `y x length label` runs; anything else is an error.
    static func readLabels(_ url: URL, width: Int, height: Int) throws -> [Int32] {
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        guard lines.first.map(String.init) == "# odak-labels/1 \(width) \(height)" else {
            throw Failure(description: "\(url.lastPathComponent): bad header")
        }
        var labels = [Int32](repeating: 0, count: width * height)
        for line in lines.dropFirst() {
            let f = line.split(separator: " ").compactMap { Int($0) }
            guard f.count == 4, f[0] >= 0, f[0] < height, f[1] >= 0, f[2] > 0, f[1] + f[2] <= width, f[3] > 0 else {
                throw Failure(description: "\(url.lastPathComponent): malformed run '\(line)'")
            }
            for x in f[1]..<(f[1] + f[2]) { labels[f[0] * width + x] = Int32(f[3]) }
        }
        return labels
    }

    static func readCSV(_ url: URL) throws -> [[String: String]] {
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        guard let header = lines.first?.split(separator: ",").map(String.init) else { return [] }
        return try lines.dropFirst().map { line in
            let fields = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == header.count else { throw Failure(description: "\(url.lastPathComponent): '\(line)'") }
            return Dictionary(uniqueKeysWithValues: zip(header, fields))
        }
    }

    /// Odak's automatic segmentation of a fixture.
    static func segment(_ f: Fixture) -> (nuclei: NucleiSegmentation, cells: CellSegmentation, cytoplasm: Image2D<Float>) {
        let m = f.manifest
        let scale = IntensityScale.bioFormats(bytesPerSample: (m.bitDepth ?? 16) / 8)
        let nuclei = Segmentation.nuclei(f.nuclei, pixelSizeMicrons: m.pixelSizeMicrons, f.segmentation,
                                         scale: scale, isCancelled: { false })
        let cytoplasm = Segmentation.cytoplasmImage(red: f.red, redScale: scale, green: f.green, greenScale: scale)
        return (nuclei, Segmentation.cells(nuclei: nuclei, cytoplasm: cytoplasm, f.segmentation), cytoplasm)
    }

    /// FNV-1a 64 of the image's float32 samples, little-endian, row-major (compare.py's `fnv1a64`).
    static func fnv1a64(_ pixels: [Float]) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for v in pixels {
            let bits = v.bitPattern
            for b in 0..<4 {
                h = (h ^ UInt64((bits >> (8 * UInt32(b))) & 0xFF)) &* 0x100000001b3
            }
        }
        let hex = String(h, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    func testFixtureAndReferenceSetsAreComplete() throws {
        let fm = FileManager.default
        let fixtureDirs = try fm.contentsOfDirectory(atPath: Self.root.path).filter {
            fm.fileExists(atPath: Self.root.appendingPathComponent($0).appendingPathComponent("manifest.json").path)
        }
        XCTAssertEqual(fixtureDirs.sorted(), Self.fixtures, "fixture folders")
        let expected = try fm.contentsOfDirectory(atPath: Self.root.appendingPathComponent("expected").path)
            .filter { $0 != "README.md" }
        XCTAssertEqual(expected.sorted(), Self.fixtures, "expected/ folders")
        for name in Self.fixtures {
            for file in ["fiji-spots.csv", "fiji-cells.csv", "cp-nuclei.rle", "cp-cells.rle", "cp-cytoplasm.fnv64",
                         "cp-thresholds.txt"] {
                _ = try Self.require(Self.root.appendingPathComponent("expected").appendingPathComponent(name)
                    .appendingPathComponent(file))
            }
        }
    }

    func testPunctaMatchTheAutoQCCounterMacro() throws {
        var totalSpots = 0, tieDiffs = 0
        var classTotals: [String: Int] = [:]
        struct Key: Hashable { let cell, x, y: Int }
        for name in Self.fixtures {
            let expected = Self.root.appendingPathComponent("expected").appendingPathComponent(name)
            let f = try Self.load(name)
            let m = f.manifest
            let p = f.parameters
            let cells: [CellMask]
            switch m.punctaCells {
            case "ground-truth": cells = f.groundTruth
            case "segmentation": cells = Self.segment(f).cells.cells.sorted { $0.id < $1.id }
            default: throw Failure(description: "\(name): punctaCells \(m.punctaCells)")
            }
            let d = try Puncta.detect(red: f.red, green: f.green, cells: cells, pixelWidthMicrons: m.pixelSizeMicrons,
                                      pixelHeightMicrons: m.pixelSizeMicrons, z: 0, parameters: p, isCancelled: { false })
            let refSpots = try Self.readCSV(Self.require(expected.appendingPathComponent("fiji-spots.csv")))
            let refCells = try Self.readCSV(Self.require(expected.appendingPathComponent("fiji-cells.csv")))
            XCTAssertGreaterThan(refSpots.count, 0, "\(name): the reference has no spots")
            XCTAssertGreaterThan(refCells.count, 0, "\(name): the reference has no cells")

            var spec: [String] = []   // violations of the spec gate
            var lock: [String] = []   // departures from exact equality that the spec gate tolerates
            if refCells.count != cells.count { spec.append("\(cells.count) cells, reference \(refCells.count)") }
            var redMinimum: [Int: Double] = [:]
            for row in refCells {
                let id = Int(row["cell"]!)!
                guard let stats = d.redStatisticsByCell[id], let cell = cells.first(where: { $0.id == id }) else {
                    spec.append("cell \(id) missing in Odak")
                    continue
                }
                let odak = Puncta.redMinimum(stats, parameters: p)
                let ref = Double(row["redMinimum"]!)!
                redMinimum[id] = ref
                if String(format: "%.3f", odak) != String(format: "%.3f", ref) {
                    spec.append("cell \(id) redMinimum \(odak) vs \(ref)")
                } else if odak != ref || String(format: "%.9f", odak) != row["redMinimum_d2s9"]! {
                    lock.append("cell \(id) redMinimum \(String(format: "%.17g", odak)) vs \(row["redMinimum"]!)")
                }
                let own = d.spots.filter { $0.cell == id }
                let columns: [(SpotClass, String)] = [(.black, "nBlack"), (.red, "nRed"), (.yellow, "nYellow")]
                for (cls, column) in columns {
                    let n = own.filter { $0.cls == cls }.count
                    if n != Int(row[column]!) { lock.append("cell \(id) \(column) \(n) vs \(row[column]!)") }
                }
                if cell.bounds.minX != Int(row["X_tl"]!) || cell.bounds.minY != Int(row["Y_tl"]!) {
                    spec.append("cell \(id) X_tl/Y_tl \(cell.bounds.minX),\(cell.bounds.minY) vs \(row["X_tl"]!),\(row["Y_tl"]!)")
                }
                if Double(cell.area) * m.pixelSizeMicrons * m.pixelSizeMicrons != Double(row["CellArea"]!)! {
                    spec.append("cell \(id) CellArea vs \(row["CellArea"]!)")
                }
            }
            var odak: [Key: Spot] = [:]
            for s in d.spots { odak[Key(cell: s.cell, x: s.x, y: s.y)] = s }
            XCTAssertEqual(odak.count, d.spots.count, "\(name): duplicate Odak spots")
            var seen = Set<Key>()
            var fixtureTies = 0
            for row in refSpots {
                let key = Key(cell: Int(row["cell"]!)!, x: Int(row["x"]!)!, y: Int(row["y"]!)!)
                XCTAssertTrue(seen.insert(key).inserted, "\(name): duplicate reference spot \(key)")
                classTotals[row["class"]!, default: 0] += 1
                guard let s = odak[key] else { spec.append("Fiji spot \(key) not found by Odak"); continue }
                let r = Double(row["red"]!)!, g = Double(row["green"]!)!
                if Double(s.red) != r || Double(s.green) != g { spec.append("\(key): R,G \(s.red),\(s.green) vs \(r),\(g)") }
                if s.cls.rawValue != row["class"]! {
                    let minimum = redMinimum[key.cell] ?? 0
                    let tie = abs(r - g * m.puncta.rThresh) <= 1e-4 * max(abs(r), abs(g * m.puncta.rThresh))
                        || abs(r - minimum) <= 1e-4 * abs(minimum)
                    if tie {
                        fixtureTies += 1
                        lock.append("\(key): class \(s.cls.rawValue) vs \(row["class"]!) (float tie)")
                    } else {
                        spec.append("\(key): class \(s.cls.rawValue) vs \(row["class"]!)")
                    }
                }
            }
            for s in d.spots where !seen.contains(Key(cell: s.cell, x: s.x, y: s.y)) {
                spec.append("Odak spot (\(s.cell), \(s.x), \(s.y)) not in the reference")
            }
            totalSpots += refSpots.count
            tieDiffs += fixtureTies
            if !spec.isEmpty {
                XCTFail("\(name): SPEC GATE FAIL (auto-QC counter): " + spec.prefix(20).joined(separator: "; "))
            } else if !lock.isEmpty {
                XCTFail("\(name): LOCK FAIL, spec gate passes (auto-QC counter): results are no longer identical to the "
                        + "references; re-run validate-analysis and justify the change: " + lock.prefix(20).joined(separator: "; "))
            }
        }
        XCTAssertGreaterThan(totalSpots, 0)
        XCTAssertLessThan(Double(tieDiffs), 0.01 * Double(totalSpots), "SPEC GATE FAIL: class differences at float ties ≥ 1 %")
        for cls in ["black", "red", "yellow"] {
            XCTAssertGreaterThan(classTotals[cls] ?? 0, 0, "no \(cls) spots in the references")
        }
        print("ReferenceValidation puncta: \(totalSpots) spots, classes \(classTotals), tie differences \(tieDiffs)")
    }

    func testCellsMatchCellProfiler() throws {
        var matched = ["nuclei": 0, "cells": 0], objects = ["nuclei": 0, "cells": 0]
        var lockFailures: [String] = []
        for name in Self.fixtures {
            let expected = Self.root.appendingPathComponent("expected").appendingPathComponent(name)
            let f = try Self.load(name)
            let m = f.manifest
            let range = f.segmentation.nucleusDiameterPixels(pixelSizeMicrons: m.pixelSizeMicrons)
            XCTAssertEqual([range.lowerBound, range.upperBound], m.segmentation.nucleusDiameterPixels, name)
            let (nuclei, cells, cytoplasm) = Self.segment(f)
            // CellProfiler's cytoplasm image, exactly (checksum of its float32 samples), and both Otsu thresholds.
            let fnv = try String(contentsOf: Self.require(expected.appendingPathComponent("cp-cytoplasm.fnv64")),
                                 encoding: .utf8).split(separator: " ").map(String.init)
            let odakFNV = Self.fnv1a64(cytoplasm.pixels)
            if fnv.first != odakFNV {
                lockFailures.append("\(name) cytoplasm image: checksum \(odakFNV), CellProfiler's \(fnv.first ?? "-")")
            }
            var thresholds: [String: Double] = [:]
            for line in try String(contentsOf: Self.require(expected.appendingPathComponent("cp-thresholds.txt")),
                                   encoding: .utf8).split(separator: "\n") {
                let parts = line.split(separator: " ")
                if parts.count == 2, let v = Double(parts[1]) { thresholds[String(parts[0])] = v }
            }
            let odakThresholds = ["nuclei": nuclei.threshold, "cells": Segmentation.cytoplasmThreshold(cytoplasm)]
            for (k, v) in odakThresholds where thresholds[k] != v {
                lockFailures.append("\(name) \(k) Otsu threshold \(v), CellProfiler's \(thresholds[k].map { "\($0)" } ?? "-")")
            }
            let results: [(String, [Int32])] = [("nuclei", nuclei.labels),
                                                ("cells", cells.cells.labelMap(width: m.width, height: m.height))]
            for (kind, odak) in results {
                let ref = try Self.readLabels(Self.require(expected.appendingPathComponent("cp-\(kind).rle")),
                                              width: m.width, height: m.height)
                let (good, count, refCount) = Self.iouMatches(reference: ref, odak: odak)
                XCTAssertGreaterThan(refCount, 0, "\(name): CellProfiler found no \(kind)")
                matched[kind]! += good
                objects[kind]! += count
                let differing = zip(ref, odak).filter { $0 != $1 }.count
                if differing != 0 {
                    lockFailures.append("\(name) \(kind): \(differing) pixels differ (labels incl. numbering), "
                                        + "\(good)/\(count) objects with IoU ≥ 0.9")
                }
                print("ReferenceValidation \(name) \(kind): \(good)/\(count) objects with IoU ≥ 0.9, \(differing) pixels differ")
            }
        }
        var specOK = true
        for kind in ["nuclei", "cells"] {
            XCTAssertGreaterThan(objects[kind]!, 0)
            if Double(matched[kind]!) < 0.95 * Double(objects[kind]!) {
                specOK = false
                XCTFail("SPEC GATE FAIL (CellProfiler) \(kind): \(matched[kind]!)/\(objects[kind]!) objects with IoU ≥ 0.9")
            }
        }
        if !lockFailures.isEmpty {
            XCTFail("LOCK FAIL\(specOK ? ", spec gate passes" : "") (CellProfiler): label images are no longer identical; "
                    + "re-run validate-analysis and justify the change: " + lockFailures.joined(separator: "; "))
        }
    }

    /// Reference objects whose best IoU with an Odak object is ≥ 0.9, max(#reference, #Odak), and #reference.
    static func iouMatches(reference: [Int32], odak: [Int32]) -> (Int, Int, Int) {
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
        return (best.values.filter { $0 >= 0.9 }.count, max(areaR.count, areaO.count), areaR.count)
    }
}
