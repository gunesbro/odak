import Foundation
import LIFAnalysis

/// The fixture format of `Tests/Fixtures/analysis` (documented in its README.md): a JSON manifest, raw little-endian
/// UInt16 planes, and label images as run-length text. Dependency-free so Linux and macOS read it identically.
struct FixtureManifest: Codable, Equatable {
    struct Planes: Codable, Equatable {
        var red: String
        var green: String
        var nuclei: String
    }
    struct Puncta: Codable, Equatable {
        var spotSizeMicrons: Double
        var peakNstd: Double
        var redMinimumSD: Double
        var rThresh: Double
    }
    struct Segmentation: Codable, Equatable {
        var nucleusDiameterMicrons: [Double]
        var nucleusDiameterPixels: [Int]
        var propagationLambda: Double
        var discardBorderNuclei: Bool
    }
    struct ImageJ: Codable, Equatable {
        var file: String
        var greenChannel: Int
        var redChannel: Int
        var nucleiChannel: Int
    }
    struct CellProfiler: Codable, Equatable {
        var folder: String
        var nuclei: String
        var red: String
        var green: String
    }

    var format: String
    var name: String
    var description: String
    var width: Int
    var height: Int
    var pixelSizeMicrons: Double
    var planes: Planes
    var cells: String
    /// "ground-truth": puncta are counted in `cells`; "segmentation": in the cells segmentation produced (Odak: its
    /// own; Fiji: CellProfiler's, from the same validation run) — the end-to-end chain.
    var punctaCells: String
    var puncta: Puncta
    var segmentation: Segmentation
    var imagej: ImageJ
    var cellprofiler: CellProfiler
    /// Bits per sample of the planes: nil = 16 (raw little-endian UInt16, `*.u16`), 8 = one byte per sample
    /// (`*.u8`). Written to the manifest only when 8, so the 16-bit manifests are unchanged.
    var bitDepth: Int? = nil

    static let formatName = "odak-analysis-fixture/1"

    /// 8 or 16.
    var bitsPerSample: Int { bitDepth ?? 16 }

    var punctaParameters: PunctaParameters {
        PunctaParameters(spotSizeMicrons: puncta.spotSizeMicrons, peakNstd: puncta.peakNstd,
                         redMinimumSD: puncta.redMinimumSD, rThresh: puncta.rThresh)
    }

    var segmentationParameters: SegmentationParameters {
        var p = SegmentationParameters()
        p.nucleusDiameterMicrons = segmentation.nucleusDiameterMicrons[0]...segmentation.nucleusDiameterMicrons[1]
        p.propagationLambda = segmentation.propagationLambda
        p.discardBorderNuclei = segmentation.discardBorderNuclei
        return p
    }

    /// Fixed key order and number spelling, so a regenerated manifest is byte-identical on every platform.
    func json() -> String {
        func num(_ v: Double) -> String { FixtureText.number(v) }
        func str(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        return """
        {
          "format": \(str(format)),
          "name": \(str(name)),
          "description": \(str(description)),
          "width": \(width),
          "height": \(height),
          "pixelSizeMicrons": \(num(pixelSizeMicrons)),
        \(bitDepth.map { "  \"bitDepth\": \($0),\n" } ?? "")\
          "planes": { "red": \(str(planes.red)), "green": \(str(planes.green)), "nuclei": \(str(planes.nuclei)) },
          "cells": \(str(cells)),
          "punctaCells": \(str(punctaCells)),
          "puncta": { "spotSizeMicrons": \(num(puncta.spotSizeMicrons)), "peakNstd": \(num(puncta.peakNstd)), \
        "redMinimumSD": \(num(puncta.redMinimumSD)), "rThresh": \(num(puncta.rThresh)) },
          "segmentation": { "nucleusDiameterMicrons": [\(segmentation.nucleusDiameterMicrons.map(num).joined(separator: ", "))], \
        "nucleusDiameterPixels": [\(segmentation.nucleusDiameterPixels.map(String.init).joined(separator: ", "))], \
        "propagationLambda": \(num(segmentation.propagationLambda)), "discardBorderNuclei": \(segmentation.discardBorderNuclei) },
          "imagej": { "file": \(str(imagej.file)), "greenChannel": \(imagej.greenChannel), "redChannel": \(imagej.redChannel), \
        "nucleiChannel": \(imagej.nucleiChannel) },
          "cellprofiler": { "folder": \(str(cellprofiler.folder)), "nuclei": \(str(cellprofiler.nuclei)), \
        "red": \(str(cellprofiler.red)), "green": \(str(cellprofiler.green)) }
        }

        """
    }
}

enum FixtureError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String {
        switch self { case let .invalid(s): return s }
    }
}

enum FixtureText {
    /// Shortest decimal that round-trips (Swift's `description`), integers without ".0".
    static func number(_ v: Double) -> String {
        if v == v.rounded(), abs(v) < 1e15 { return String(Int64(v)) }
        return "\(v)"
    }

    /// 17 significant digits: every Double round-trips.
    static func exact(_ v: Double) -> String { String(format: "%.17g", v) }

    /// A raw sample value: integers without a decimal point (as ImageJ prints getPixel of a 16-bit image).
    static func sample(_ v: Float) -> String {
        if v == v.rounded(), abs(v) < 1e9 { return String(Int(v)) }
        return exact(Double(v))
    }
}

enum FixtureIO {
    static func readManifest(_ dir: URL) throws -> FixtureManifest {
        let m = try JSONDecoder().decode(FixtureManifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
        guard m.format == FixtureManifest.formatName else { throw FixtureError.invalid("unknown fixture format \(m.format)") }
        guard m.width > 0, m.height > 0, m.pixelSizeMicrons > 0 else { throw FixtureError.invalid("bad size in \(m.name)") }
        guard m.bitsPerSample == 8 || m.bitsPerSample == 16 else { throw FixtureError.invalid("bitDepth \(m.bitsPerSample)") }
        return m
    }

    /// Raw samples, `width * height` of them (little-endian UInt16, or one byte each when `bitDepth` is 8), as Float
    /// (Odak analyses raw values).
    static func readPlane(_ url: URL, width: Int, height: Int, bitDepth: Int = 16) throws -> Image2D<Float> {
        let data = try Data(contentsOf: url)
        let bytesPerSample = bitDepth == 8 ? 1 : 2
        guard data.count == width * height * bytesPerSample else {
            throw FixtureError.invalid("\(url.lastPathComponent): \(data.count) bytes, expected \(width * height * bytesPerSample)")
        }
        let raw = [UInt8](data)
        var pixels = [Float](repeating: 0, count: width * height)
        for i in 0..<pixels.count {
            pixels[i] = bytesPerSample == 1 ? Float(raw[i]) : Float(UInt16(raw[2 * i]) | UInt16(raw[2 * i + 1]) << 8)
        }
        return Image2D(width: width, height: height, pixels: pixels)
    }

    /// The samples as a raw plane: one byte each for 8-bit fixtures (every sample must be ≤ 255), else little-endian
    /// UInt16.
    static func planeData(_ samples: [UInt16], bitDepth: Int) -> Data {
        guard bitDepth == 8 else { return planeData(samples) }
        precondition(samples.allSatisfy { $0 <= 255 }, "8-bit plane with a sample above 255")
        return Data(samples.map { UInt8($0) })
    }

    static func planeData(_ samples: [UInt16]) -> Data {
        var bytes = [UInt8](repeating: 0, count: samples.count * 2)
        for (i, v) in samples.enumerated() {
            bytes[2 * i] = UInt8(v & 0xFF)
            bytes[2 * i + 1] = UInt8(v >> 8)
        }
        return Data(bytes)
    }

    static func float32Data(_ values: [Float]) -> Data {
        var bytes = [UInt8](repeating: 0, count: values.count * 4)
        for (i, v) in values.enumerated() {
            let bits = v.bitPattern
            for b in 0..<4 { bytes[4 * i + b] = UInt8((bits >> (8 * UInt32(b))) & 0xFF) }
        }
        return Data(bytes)
    }

    /// Label image as run-length text: a header `# odak-labels/1 <width> <height>`, then one line `y x length label`
    /// per horizontal run of one non-zero label, in raster order.
    static func rle(_ labels: [Int32], width: Int, height: Int) -> String {
        var out = "# odak-labels/1 \(width) \(height)\n"
        for y in 0..<height {
            var x = 0
            while x < width {
                let l = labels[y * width + x]
                if l == 0 { x += 1; continue }
                let x0 = x
                while x < width && labels[y * width + x] == l { x += 1 }
                out += "\(y) \(x0) \(x - x0) \(l)\n"
            }
        }
        return out
    }

    static func readRLE(_ url: URL) throws -> (width: Int, height: Int, labels: [Int32]) {
        let text = try String(contentsOf: url, encoding: .utf8)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true).makeIterator()
        guard let header = lines.next() else { throw FixtureError.invalid("\(url.lastPathComponent): empty") }
        let h = header.split(separator: " ")
        guard h.count == 4, h[0] == "#", h[1] == "odak-labels/1", let width = Int(h[2]), let height = Int(h[3]) else {
            throw FixtureError.invalid("\(url.lastPathComponent): bad header")
        }
        var labels = [Int32](repeating: 0, count: width * height)
        while let line = lines.next() {
            let f = line.split(separator: " ").compactMap { Int($0) }
            guard f.count == 4, f[0] >= 0, f[0] < height, f[1] >= 0, f[2] > 0, f[1] + f[2] <= width, f[3] > 0 else {
                throw FixtureError.invalid("\(url.lastPathComponent): bad run '\(line)'")
            }
            for x in f[1]..<(f[1] + f[2]) { labels[f[0] * width + x] = Int32(f[3]) }
        }
        return (width, height, labels)
    }

    /// One `CellMask` per label present, in increasing label order (label = id).
    static func cellMasks(_ labels: [Int32], width: Int, height: Int) -> [CellMask] {
        var minX = [Int: Int](), minY = [Int: Int](), maxX = [Int: Int](), maxY = [Int: Int]()
        for y in 0..<height {
            for x in 0..<width {
                let l = Int(labels[y * width + x])
                guard l > 0 else { continue }
                minX[l] = min(minX[l] ?? x, x); maxX[l] = max(maxX[l] ?? x, x)
                minY[l] = min(minY[l] ?? y, y); maxY[l] = max(maxY[l] ?? y, y)
            }
        }
        return minX.keys.sorted().map { l in
            let box = PixelRect(minX: minX[l]!, minY: minY[l]!, maxX: maxX[l]! + 1, maxY: maxY[l]! + 1)
            var bits = [Bool](repeating: false, count: box.width * box.height)
            for y in box.minY..<box.maxY {
                for x in box.minX..<box.maxX where labels[y * width + x] == Int32(l) {
                    bits[(y - box.minY) * box.width + (x - box.minX)] = true
                }
            }
            return CellMask(id: l, width: width, height: height, bounds: box, localBits: bits)
        }
    }

    static func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }
}
