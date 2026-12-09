import Foundation
import LIFAnalysis

/// Runs Odak's analysis (LIFAnalysis, as the app does) on one fixture and writes the files the validation workflow
/// compares with Fiji and CellProfiler.
enum AnalyzeCommand {
    struct Result {
        let spotsCSV: String
        let cellsCSV: String
        let nucleiRLE: String
        let cellsRLE: String
        let cytoplasm: [Float]
        /// `nuclei <t>` and `cells <t>`: the two Otsu thresholds in CellProfiler's 0–1 units, %.17g.
        let thresholds: String
        let info: String
    }

    static let spotsHeader = "cell,x,y,class,red,green"
    static let cellsHeader = "cell,X_tl,Y_tl,CellArea,nBlack,nRed,nYellow,redMinimum,redMinimum_d2s9"

    static func run(fixture dir: URL) throws -> Result {
        let m = try FixtureIO.readManifest(dir)
        let red = try FixtureIO.readPlane(dir.appendingPathComponent(m.planes.red), width: m.width, height: m.height,
                                             bitDepth: m.bitsPerSample)
        let green = try FixtureIO.readPlane(dir.appendingPathComponent(m.planes.green), width: m.width, height: m.height,
                                             bitDepth: m.bitsPerSample)
        let nuclei = try FixtureIO.readPlane(dir.appendingPathComponent(m.planes.nuclei), width: m.width, height: m.height,
                                             bitDepth: m.bitsPerSample)
        let labels = try FixtureIO.readRLE(dir.appendingPathComponent(m.cells))
        guard labels.width == m.width, labels.height == m.height else { throw FixtureError.invalid("cells.rle size") }

        // Cells: nuclei (IdentifyPrimaryObjects port) → propagation (IdentifySecondaryObjects port), automatic run.
        let sp = m.segmentationParameters
        let fullScale = Double((1 << m.bitsPerSample) - 1)
        let pixelRange = sp.nucleusDiameterPixels(pixelSizeMicrons: m.pixelSizeMicrons)
        guard [pixelRange.lowerBound, pixelRange.upperBound] == m.segmentation.nucleusDiameterPixels else {
            throw FixtureError.invalid("diameter range \(pixelRange) px differs from the manifest's \(m.segmentation.nucleusDiameterPixels)")
        }
        // As CellProfiler loads the file: samples ÷ (2^bits − 1) in float32 (Bio-Formats: uint8 ÷ 255, uint16 ÷ 65535).
        let scale = IntensityScale.bioFormats(bytesPerSample: m.bitsPerSample / 8)
        guard scale == .cellProfiler(rawMaximum: fullScale) else { throw FixtureError.invalid("scale \(scale)") }
        let nucleiResult = Segmentation.nuclei(nuclei, pixelSizeMicrons: m.pixelSizeMicrons, sp, scale: scale,
                                               isCancelled: { false })
        let cytoplasm = Segmentation.cytoplasmImage(red: red, redScale: scale, green: green, greenScale: scale)
        let thresholds = "nuclei \(FixtureText.exact(nucleiResult.threshold))\n"
            + "cells \(FixtureText.exact(Segmentation.cytoplasmThreshold(cytoplasm)))\n"
        let cellResult = Segmentation.cells(nuclei: nucleiResult, cytoplasm: cytoplasm, sp)
        let cellLabels = cellResult.cells.labelMap(width: m.width, height: m.height)

        // Puncta in the ground-truth cells, or (end-to-end fixture) in Odak's own segmented cells.
        let cells: [CellMask]
        switch m.punctaCells {
        case "ground-truth": cells = FixtureIO.cellMasks(labels.labels, width: m.width, height: m.height)
        case "segmentation": cells = cellResult.cells.sorted { $0.id < $1.id }
        default: throw FixtureError.invalid("unknown punctaCells \(m.punctaCells)")
        }
        let p = m.punctaParameters
        let detected = try Puncta.detect(red: red, green: green, cells: cells, pixelWidthMicrons: m.pixelSizeMicrons,
                                         pixelHeightMicrons: m.pixelSizeMicrons, z: 0, parameters: p,
                                         isCancelled: { false })
        var spots = spotsHeader + "\n"
        for s in detected.spots {
            spots += "\(s.cell),\(s.x),\(s.y),\(s.cls.rawValue),\(FixtureText.sample(s.red)),\(FixtureText.sample(s.green))\n"
        }
        var rows = cellsHeader + "\n"
        for cell in cells {
            guard let stats = detected.redStatisticsByCell[cell.id], stats.pixelCount > 0 else { continue }
            let own = detected.spots.filter { $0.cell == cell.id }
            let redMinimum = Puncta.redMinimum(stats, parameters: p)
            let area = Double(cell.area) * m.pixelSizeMicrons * m.pixelSizeMicrons
            let counts = [SpotClass.black, .red, .yellow].map { c in own.filter { $0.cls == c }.count }
            let fields: [String] = [String(cell.id), String(cell.bounds.minX), String(cell.bounds.minY),
                                    FixtureText.exact(area), String(counts[0]), String(counts[1]), String(counts[2]),
                                    FixtureText.exact(redMinimum), String(format: "%.9f", redMinimum)]
            rows += fields.joined(separator: ",") + "\n"
        }
        let classCounts = [SpotClass.red, .yellow, .black].map { c in "\(c.rawValue) \(detected.spots.filter { $0.cls == c }.count)" }

        let info = """
        fixture: \(m.name) \(m.width)x\(m.height) \(m.bitsPerSample)-bit, pixel \(FixtureText.exact(m.pixelSizeMicrons)) µm
        puncta (\(m.punctaCells) cells): spots \(detected.spots.count) in \(cells.count) cells \
        (\(classCounts.joined(separator: ", "))); DoG SD \(FixtureText.exact(detected.dogStandardDeviation)); \
        prominence \(FixtureText.exact(detected.prominence))
        nuclei: \(nucleiResult.nuclei.count) (diameter \(pixelRange.lowerBound)-\(pixelRange.upperBound) px); \
        Otsu threshold \(FixtureText.exact(nucleiResult.threshold)) of 1 = \(FixtureText.exact(nucleiResult.threshold * fullScale)) \
        raw (of \(Int(fullScale)))
        cells: \(cellResult.cells.count)

        """
        return Result(spotsCSV: spots, cellsCSV: rows,
                      nucleiRLE: FixtureIO.rle(nucleiResult.labels, width: m.width, height: m.height),
                      cellsRLE: FixtureIO.rle(cellLabels, width: m.width, height: m.height),
                      cytoplasm: cytoplasm.pixels, thresholds: thresholds, info: info)
    }

    static func write(_ r: Result, to out: URL) throws {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try FixtureIO.write(r.spotsCSV, to: out.appendingPathComponent("odak-spots.csv"))
        try FixtureIO.write(r.cellsCSV, to: out.appendingPathComponent("odak-cells.csv"))
        try FixtureIO.write(r.nucleiRLE, to: out.appendingPathComponent("odak-nuclei.rle"))
        try FixtureIO.write(r.cellsRLE, to: out.appendingPathComponent("odak-cells.rle"))
        try FixtureIO.float32Data(r.cytoplasm).write(to: out.appendingPathComponent("odak-cytoplasm.f32"))
        try FixtureIO.write(r.thresholds, to: out.appendingPathComponent("odak-thresholds.txt"))
        try FixtureIO.write(r.info, to: out.appendingPathComponent("odak-info.txt"))
    }
}
