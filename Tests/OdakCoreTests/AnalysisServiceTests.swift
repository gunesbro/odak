import XCTest
import LIFKit
import LIFMCP
import LIFAnalysis
@testable import OdakCore

/// Task C: the analysis service, document integration (latest wins, edits, undo), presets and the pure helpers.
final class AnalysisServiceTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-analysis-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private typealias F = AnalysisFixture

    @MainActor
    private func open(_ written: F.Written, sidecar: Bool = false) async throws -> (ViewerState, OpenDocument) {
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = sidecar
        let doc = try await viewer.open(url: written.url)
        doc.analysisService = AnalysisService()
        return (viewer, doc)
    }

    private func fixture(_ name: String = "lc3.lif", depth: Int = 3,
                         extra: [SyntheticLIFFile.Series] = []) throws -> F.Written {
        try F.write(to: dir.appendingPathComponent(name), depth: depth, extra: extra)
    }

    /// Counts per cell id as (yellow, red, black).
    private func counts(_ spots: [Spot]) -> [Int: [Int]] {
        var out: [Int: [Int]] = [:]
        for s in spots {
            var c = out[s.cell] ?? [0, 0, 0]
            switch s.cls {
            case .yellow: c[0] += 1
            case .red: c[1] += 1
            case .black: c[2] += 1
            }
            out[s.cell] = c
        }
        return out
    }

    // MARK: - Channel roles, presets, slice policy, labels

    func testChannelRolesAreGuessedFromNamesAndColours() {
        func ch(_ i: Int, _ name: String, _ lut: LUTPreset) -> LIFChannel {
            LIFChannel(index: i, bitDepth: 8, bytesPerSample: 1, bytesInc: 0, tag: 0, lutName: name, defaultLUT: lut)
        }
        XCTAssertEqual(ChannelRoles.guess(from: [ch(0, "DAPI", .grey), ch(1, "GFP", .grey), ch(2, "mRFP", .grey)]),
                       ChannelRoles(nuclei: 0, red: 2, green: 1))
        XCTAssertEqual(ChannelRoles.guess(from: [ch(0, "Blue", .blue), ch(1, "Green", .green), ch(2, "Red", .red)]),
                       ChannelRoles(nuclei: 0, red: 2, green: 1), "Leica's LUT names")
        XCTAssertEqual(ChannelRoles.guess(from: [ch(0, "Hoechst 33342", .cyan), ch(1, "mCherry", .magenta),
                                                 ch(2, "EGFP", .yellow)]),
                       ChannelRoles(nuclei: 0, red: 1, green: 2))
        // Two equally good red channels: unsure, so no red; the name beats a colour.
        XCTAssertEqual(ChannelRoles.guess(from: [ch(0, "", .red), ch(1, "", .red), ch(2, "", .green)]),
                       ChannelRoles(nuclei: nil, red: nil, green: 2))
        XCTAssertEqual(ChannelRoles.guess(from: [ch(0, "", .red), ch(1, "mRFP", .grey)]).red, 1)
        // A name with both fluorophores says nothing; one channel never gets two roles.
        let mixed = ChannelRoles.guess(from: [ch(0, "mRFP-GFP", .grey), ch(1, "Grey", .grey)])
        XCTAssertEqual(mixed, ChannelRoles())
        let single = ChannelRoles.guess(from: [ch(0, "GFP", .red)])
        XCTAssertEqual(single, ChannelRoles(nuclei: nil, red: nil, green: 0))
        XCTAssertEqual(ChannelRoles.guess(from: []), ChannelRoles())

        // Validation.
        XCTAssertEqual(ChannelRoles(red: 1).problem(channelCount: 3, needsNuclei: false), .missingRole(.green))
        XCTAssertEqual(ChannelRoles(red: 1, green: 2).problem(channelCount: 3, needsNuclei: true), .noNuclearChannel)
        XCTAssertEqual(ChannelRoles(nuclei: 0, red: 1, green: 1).problem(channelCount: 3, needsNuclei: true),
                       .duplicateRole(channel: 1))
        XCTAssertEqual(ChannelRoles(red: 5, green: 1).problem(channelCount: 3, needsNuclei: false),
                       .roleOutOfRange(.red, channel: 5, channelCount: 3))
        XCTAssertNil(ChannelRoles(nuclei: 0, red: 2, green: 1).problem(channelCount: 3, needsNuclei: true))
        // Lossy decoding.
        let decoded = try? JSONDecoder().decode(ChannelRoles.self, from: Data(#"{"red":"x","green":1,"other":3}"#.utf8))
        XCTAssertEqual(decoded, ChannelRoles(nuclei: nil, red: nil, green: 1))
    }

    func testPresetStoreDefaultsSavingReloadAndLossyDecoding() throws {
        let store = AnalysisPresetStore(directory: dir)
        let builtIn = store.defaultPreset
        XCTAssertEqual(store.presets.map(\.name), ["Tandem LC3 (SP8 40x)"])
        XCTAssertEqual(builtIn.puncta.spotSizeMicrons, 0.1)
        XCTAssertEqual(builtIn.puncta.peakNstd, 2)
        XCTAssertEqual(builtIn.puncta.redMinimumSD, 1)
        XCTAssertEqual(builtIn.puncta.rThresh, 2.0)
        XCTAssertFalse(builtIn.rThreshConfirmed, "a new preset starts unconfirmed (owner decision 2)")
        XCTAssertTrue(builtIn.roles.isEmpty, "roles are guessed per series")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path), "nothing written until a save")

        var custom = AnalysisPreset(name: "Bafilomycin 63x", roles: ChannelRoles(nuclei: 0, red: 2, green: 1),
                                    puncta: PunctaParameters(spotSizeMicrons: 0.15, rThresh: 3))
        custom.segmentation.propagationLambda = 0.1
        store.save(custom)
        store.confirmRThreshold(2.5, forPreset: AnalysisPreset.defaultName)
        store.flush()
        XCTAssertNil(store.lastError)

        let reread = AnalysisPresetStore(directory: dir)
        XCTAssertEqual(reread.presets.map(\.name), ["Tandem LC3 (SP8 40x)", "Bafilomycin 63x"])
        XCTAssertEqual(reread.preset(named: "Bafilomycin 63x"), custom)
        XCTAssertEqual(reread.defaultPreset.puncta.rThresh, 2.5)
        XCTAssertTrue(reread.defaultPreset.rThreshConfirmed)

        // Removing the built-in preset restores its defaults; others go.
        reread.remove(named: AnalysisPreset.defaultName)
        reread.remove(named: "Bafilomycin 63x")
        XCTAssertEqual(reread.presets, [AnalysisPreset.tandemLC3])
        reread.flush()

        // Lossy file: bad entries dropped, bad fields defaulted, the built-in one always first.
        let messy = #"""
        {"version":1,"presets":[7,{"name":""},{"name":"Torin 1","puncta":{"rThresh":4,"peakNstd":"x"},
         "roles":{"red":2},"rThreshConfirmed":"yes","future":1},{"name":"Tandem LC3 (SP8 40x)","puncta":{"rThresh":1.5}}]}
        """#
        try Data(messy.utf8).write(to: dir.appendingPathComponent("presets.json"))
        let lossy = AnalysisPresetStore(directory: dir)
        XCTAssertEqual(lossy.presets.map(\.name), ["Tandem LC3 (SP8 40x)", "Torin 1"])
        let torin = try XCTUnwrap(lossy.preset(named: "Torin 1"))
        XCTAssertEqual(torin.puncta.rThresh, 4)
        XCTAssertEqual(torin.puncta.peakNstd, 2, "malformed → default")
        XCTAssertEqual(torin.roles, ChannelRoles(red: 2))
        XCTAssertFalse(torin.rThreshConfirmed)
        XCTAssertEqual(lossy.defaultPreset.puncta.rThresh, 1.5)
        // A save keeps the entries this build can't read, as they were.
        lossy.save(AnalysisPreset(name: "Torin 2"))
        lossy.flush()
        let written = try JSONValue(parsing: Data(contentsOf: dir.appendingPathComponent("presets.json")))
        let entries = try XCTUnwrap(written["presets"]?.arrayValue)
        XCTAssertTrue(entries.contains(7), "\(entries)")
        XCTAssertTrue(entries.contains(["name": ""]), "\(entries)")
        XCTAssertEqual(AnalysisPresetStore(directory: dir).presets.map(\.name),
                       ["Tandem LC3 (SP8 40x)", "Torin 1", "Torin 2"])
        XCTAssertNil(lossy.warning)

        // A file that can't be read at all is never overwritten: it is moved aside before the first write.
        for unreadable in ["not json", #"{"version":2,"presets":[{"name":"Future"}]}"#, #"{"presets":3}"#] {
            let folder = dir.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("presets.json")
            try Data(unreadable.utf8).write(to: file)
            let store = AnalysisPresetStore(directory: folder)
            XCTAssertEqual(store.presets, [AnalysisPreset.tandemLC3])
            store.flush()
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), unreadable, "reading never writes")
            store.confirmRThreshold(2.5, forPreset: AnalysisPreset.defaultName)
            store.save(AnalysisPreset(name: "New"))
            store.flush()
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            let backups = names.filter { $0.hasPrefix("presets.json.bak-") }
            XCTAssertEqual(backups.count, 1, "\(names)")
            XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(backups[0]), encoding: .utf8),
                           unreadable, "the old file is kept as it was")
            XCTAssertTrue(store.warning?.contains(backups[0]) ?? false, store.warning ?? "no warning")
            XCTAssertNil(store.lastError)
            XCTAssertEqual(AnalysisPresetStore(directory: folder).presets.map(\.name),
                           ["Tandem LC3 (SP8 40x)", "New"])
        }
    }

    func testSlicePolicyAndFocus() {
        XCTAssertEqual(SlicePolicy.middleSlice(depth: 8), 3, "slice 4 of 8")
        XCTAssertEqual(SlicePolicy.middleSlice(depth: 5), 2, "slice 3 of 5")
        XCTAssertEqual(SlicePolicy.middleSlice(depth: 1), 0)
        XCTAssertEqual(SlicePolicy.middleSlice(depth: 2), 0)
        XCTAssertEqual(SlicePolicy.best([1, 5, 5, 2]), 1, "first of equal scores")
        XCTAssertEqual(SlicePolicy.best([]), 0)
        let flat = Image2D<Float>(width: 5, height: 5, repeating: 7)
        XCTAssertEqual(SlicePolicy.focusScore(flat), 0)
        var dot = flat
        dot[2, 2] = 11
        // Laplacian at the interior: −16 at the centre, +4 at its 4 neighbours, 0 elsewhere (9 pixels).
        let values: [Double] = [-16, 4, 4, 4, 4, 0, 0, 0, 0]
        let mean = values.reduce(0, +) / 9
        let variance = values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / 9
        XCTAssertEqual(SlicePolicy.focusScore(dot), variance, accuracy: 1e-9)
        XCTAssertGreaterThan(SlicePolicy.focusScore(dot), SlicePolicy.focusScore(Image2D(width: 5, height: 5,
            pixels: dot.pixels.map { $0 / 4 })), "a dimmer copy scores lower")
        XCTAssertEqual(SlicePolicy.focusScore(Image2D<Float>(width: 2, height: 9, repeating: 1)), 0)
    }

    func testConditionLabelDefaultRule() {
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "rfp gfp lc3 2"), "rfp gfp lc3")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "rfp gfp lc3"), "rfp gfp lc3")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "rfp gfp lc3 12"), "rfp gfp lc3")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "rfp gfp lc3  3 "), "rfp gfp lc3")
        // Only " <number>" is a copy index: cell lines and doses keep their numbers.
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "HEK-293"), "HEK-293")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "CQ_50"), "CQ_50")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "Image_3"), "Image_3")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "Torin1-04"), "Torin1-04")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "cells (2)"), "cells (2)")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "12 34"), "12")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "Series001"), "Series001")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: "2"), "2")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: " 3"), "3")
        XCTAssertEqual(ConditionLabel.defaultLabel(seriesName: ""), "")
    }

    func testCellRecordRunLengthRoundTrip() {
        let bits: [Bool] = [true, true, false, true, false, false, true, true, true]
        let mask = CellMask(id: 9, width: 10, height: 8, bounds: PixelRect(minX: 2, minY: 3, maxX: 5, maxY: 6),
                            localBits: bits)
        let record = CellRecord(mask, redStatistics: IJStatistics(pixelCount: 6, mean: 2, standardDeviation: 1))
        XCTAssertEqual(record.runs.reduce(0, +), mask.bounds.width * mask.bounds.height)
        XCTAssertEqual(record.mask(width: 10, height: 8), mask)
        XCTAssertEqual(record.area, 6)
        XCTAssertEqual(CellRecord.runs(of: [false, false]), [2])
        XCTAssertEqual(CellRecord.runs(of: [true]), [0, 1])
        XCTAssertNil(CellRecord.bits(fromRuns: [1, 2], count: 4), "runs must add up to the box")
        let empty = CellMask(id: 1, width: 4, height: 4, bits: [Bool](repeating: false, count: 16))
        XCTAssertEqual(CellRecord(empty, redStatistics: AnalysisService.zeroStats).mask(width: 4, height: 4), empty)
    }

    func testFastPlaneReadEqualsImage2DPlane() throws {
        let url = dir.appendingPathComponent("planes.lif")
        try SyntheticLIFFile.write([
            SyntheticLIFFile.Series(name: "8", width: 13, height: 7, channels: 2, depth: 2),
            SyntheticLIFFile.Series(name: "16", width: 9, height: 11, channels: 3, depth: 1, bits: 12),
        ], to: url)
        let file = try LIFFile(url: url)
        for s in file.series.indices {
            for c in file.series[s].channels.indices {
                let plane = try file.plane(series: s, channel: c, z: 0)
                XCTAssertEqual(AnalysisPlanes.image(plane), Image2D<Float>(plane: plane), "series \(s) channel \(c)")
            }
        }
        let image = Image2D<Float>(width: 2, height: 2, pixels: [4095, 4095, 0, 7])
        XCTAssertEqual(AnalysisPlanes.saturationPercent(image, bitDepth: 12), 50)
        XCTAssertEqual(AnalysisPlanes.saturationPercent(image, bitDepth: 16), 0)
    }

    /// Review Focus 2 at the service: pixel-interleaved planes read like planar ones, and 16-bit data scaled by a
    /// power of two gives the same spots and classes as the 12-bit original.
    func testInterleavedPlanesAndBitDepthsGiveTheSameClasses() async throws {
        // An interleaved RGB 16-bit plane: three samples per pixel, the plane is the middle one.
        var bytes: [UInt8] = []
        for i in 0..<12 {
            for c in 0..<3 {
                let v = (i * 977 + c * 31) & 0xffff
                bytes += [UInt8(v & 0xff), UInt8(v >> 8)]
            }
        }
        let interleaved = LIFPlane(width: 4, height: 3, bytesPerSample: 2, bitDepth: 16, rowBytes: 24, pixelStride: 6,
                                   data: Data(bytes.dropFirst(2)))
        XCTAssertEqual(AnalysisPlanes.image(interleaved), Image2D<Float>(plane: interleaved))
        XCTAssertEqual(AnalysisPlanes.image(interleaved).pixels[1], Float((977 + 31) & 0xffff))

        let w = try fixture()
        let url16 = dir.appendingPathComponent("lc3-16bit.lif")
        let f = w.lc3
        var series = SyntheticLIFFile.Series(name: AnalysisFixture.defaultName, width: f.width, height: f.height,
                                             channels: 3, depth: 3, bits: 16, luts: ["DAPI", "GFP", "mRFP"])
        series.pixelSizeMicrons = f.pixelSizeMicrons
        series.pixels = { c, z, x, y in
            let image = c == 0 ? f.nuclei : c == 1 ? f.green : f.red
            let v = Int(image[x, y]) * 16
            return z == w.sharpSlice ? v : v / 4
        }
        try SyntheticLIFFile.write([series], to: url16)
        let service = AnalysisService()
        let base = F.truthBase(w)
        let file12 = try LIFFile(url: w.url), file16 = try LIFFile(url: url16)
        let a12 = try await service.analyze(AnalysisJob(file: file12, series: 0, z: 1, preset: F.preset,
                                                        cells: .existing(base)))
        let a16 = try await service.analyze(AnalysisJob(file: file16, series: 0, z: 1, preset: F.preset,
                                                        cells: .existing(base)))
        XCTAssertEqual(a16.spots.map { [$0.x, $0.y, $0.cell] }, a12.spots.map { [$0.x, $0.y, $0.cell] })
        XCTAssertEqual(a16.spots.map(\.cls), a12.spots.map(\.cls))
        XCTAssertEqual(a16.spots.map(\.red), a12.spots.map { $0.red * 16 })
    }

    // MARK: - End to end

    /// Counting in the fixture's own cells gives exactly what LIFAnalysis gives on the same pixels, and the
    /// planted puncta with their classes.
    @MainActor
    func testEndToEndInGivenCellsIsExact() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        XCTAssertEqual(doc.z, 1, "the sharp slice is shown")
        doc.setAnalysis(F.truthBase(w), series: 0)
        let a = try await doc.analyze(preset: F.preset, cells: .existing)
        let px = doc.seriesInfo.pixelSizeMicrons.x
        XCTAssertEqual(a.pixelSizeMicrons, px)
        let expected = try F.expected(w, pixelSize: px)
        XCTAssertEqual(a.spots, expected.spots, "bit-exact with LIFAnalysis on the same raw pixels")
        XCTAssertEqual(a.cells.map(\.redStatistics), w.lc3.cells.map { expected.redStatisticsByCell[$0.id] })
        XCTAssertEqual(a.cells.map { $0.mask(width: a.width, height: a.height) }, w.lc3.cells)
        XCTAssertEqual(a.dogStandardDeviation, expected.dogStandardDeviation)
        XCTAssertEqual(a.prominence, expected.prominence)
        // The planted puncta: 3 red-only and 3 yellow per cell, at their positions.
        let byCell = counts(a.spots)
        for cell in 1...4 {
            XCTAssertEqual(byCell[cell]?[0], 3, "cell \(cell) yellow")
            XCTAssertEqual(byCell[cell]?[1], 3, "cell \(cell) red-only")
        }
        for truth in w.lc3.spots {
            let found = a.spots.first { $0.x == truth.x && $0.y == truth.y }
            XCTAssertEqual(found?.cls, truth.expected, "punctum at \(truth.x), \(truth.y)")
            XCTAssertEqual(found?.cell, truth.cell)
        }
        XCTAssertEqual(a.z, 1)
        XCTAssertEqual(a.cellOrigin, .manual, "the cells' origin carries over")
        XCTAssertEqual(a.roles, ChannelRoles(nuclei: 0, red: 2, green: 1), "guessed from DAPI / GFP / mRFP")
        XCTAssertEqual(a.presetName, "Test LC3")
        XCTAssertEqual(a.parameters, F.preset.puncta)
        XCTAssertEqual(Set(a.saturation.keys), [1, 2], "red and green (nuclei are not read for existing cells)")
        XCTAssertEqual(a.focus?.bestZ, 1)
        XCTAssertEqual(a.focus?.relative, 1)
        XCTAssertEqual(a.odakVersion, LIFKit.version)
        XCTAssertTrue(a.warnings.isEmpty, "\(a.warnings)")
        XCTAssertEqual(doc.analysis(for: 0), a)
        XCTAssertFalse(doc.isAnalysisStale(0))
    }

    /// Automatic cells: nuclei are found, cells grown from them match the ground truth, and every cell has its
    /// planted puncta.
    @MainActor
    func testEndToEndFromNuclei() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        let recorder = StageRecorder()
        let a = try await doc.analyze(preset: F.preset, progress: recorder.callback)
        let stages = recorder.stages
        XCTAssertEqual(stages.first, .readingPlanes)
        XCTAssertTrue(stages.contains(.findingNuclei) && stages.contains(.detectingPuncta), "\(stages)")
        XCTAssertEqual(a.cellOrigin, .nuclei)
        XCTAssertEqual(a.cells.count, 4, "four nuclei, four cells")
        XCTAssertEqual(Set(a.saturation.keys), [0, 1, 2])
        let masks = a.cellMasks()
        for truth in w.lc3.cells {
            let best = masks.map { F.iou($0, truth) }.max() ?? 0
            XCTAssertGreaterThanOrEqual(best, 0.9, "truth cell \(truth.id) IoU \(best)")
        }
        // Each truth cell's puncta land in one found cell, with the planted classes.
        let byCell = counts(a.spots)
        for truthCell in 1...4 {
            let planted = w.lc3.spots.filter { $0.cell == truthCell }
            let owners = Set(planted.compactMap { p in masks.first { $0.contains(x: p.x, y: p.y) }?.id })
            XCTAssertEqual(owners.count, 1, "truth cell \(truthCell) maps to one cell")
            guard let owner = owners.first else { continue }
            XCTAssertEqual(byCell[owner]?[0], 3, "cell \(owner) yellow")
            XCTAssertEqual(byCell[owner]?[1], 3, "cell \(owner) red-only")
        }
        // Equal to counting again in the same cells.
        let again = try await doc.analyze(preset: F.preset, cells: .existing)
        XCTAssertEqual(again.spots, a.spots)
        XCTAssertEqual(again.cells, a.cells)
        XCTAssertEqual(again.cellOrigin, .nuclei)
    }

    @MainActor
    func testRefusalsAreEnglishSentences() async throws {
        let w = try fixture(extra: [
            SyntheticLIFFile.Series(name: "one channel", width: 32, height: 32, channels: 1, depth: 2, luts: ["Red"],
                                    pixelSizeMicrons: 0.5),
        ])
        let (_, doc) = try await open(w)
        // Max projection: the spec's hint.
        doc.setProjection(.max)
        do {
            _ = try await doc.analyze(preset: F.preset)
            XCTFail("max projection must be refused")
        } catch let error as AnalysisError {
            XCTAssertEqual(error, .maxProjection)
            XCTAssertEqual(error.localizedDescription, "Analysis runs on a single slice — switch to Slice.")
        }
        doc.setProjection(.none)
        // Existing cells without any.
        await assertAnalysisError(.noCells) { _ = try await doc.analyze(preset: F.preset, cells: .existing) }
        // A missing role.
        await assertAnalysisError(.missingRole(.green)) {
            _ = try await doc.analyze(series: 1, preset: F.preset)
        }
        // Roles given by hand: no nuclear channel for automatic cells.
        await assertAnalysisError(.noNuclearChannel) {
            _ = try await doc.analyze(preset: F.preset, roles: ChannelRoles(red: 2, green: 1))
        }
        await assertAnalysisError(.sliceOutOfRange(z: 7, depth: 3)) {
            _ = try await doc.analyze(z: 7, preset: F.preset)
        }
        await assertAnalysisError(.seriesOutOfRange(series: 9, count: 2)) {
            _ = try await doc.analyze(series: 9, preset: F.preset)
        }
        var bad = F.preset.puncta
        bad.spotSizeMicrons = -1
        await assertAnalysisError(.invalidParameter(name: "spotSizeMicrons", value: -1)) {
            _ = try await doc.analyze(preset: F.preset, parameters: bad)
        }
        XCTAssertTrue(doc.analysesRunning.isEmpty)
        // Every refusal reads as a sentence.
        for error: AnalysisError in [.missingRole(.red), .noNuclearChannel, .noCells, .maxProjection,
                                     .nonSquarePixels(x: 0.1, y: 0.2), .needsRedetection, .noAnalysis(series: 2),
                                     .presetNotFound("X"), .emptyOutline, .noCellAtPoint(x: 1, y: 2)] {
            XCTAssertTrue(error.message.hasSuffix("."), error.message)
            XCTAssertEqual(ToolErrorText.sentence(for: error), error.message)
        }
        XCTAssertEqual(ToolErrorText.sentence(for: PunctaError.nonSquarePixels(widthMicrons: 1, heightMicrons: 2)),
                       AnalysisError.nonSquarePixels(x: 1, y: 2).message)
    }

    func testNonSquarePixelsAreRefusedAndRoundingIsTolerated() throws {
        func series(_ x: Double, _ y: Double) -> LIFSeries {
            LIFSeries(id: 0, name: "s", path: [], memoryBlockName: "M", memorySize: 0, width: 4, height: 4, depth: 1,
                      frames: 1, tiles: 1, channels: [], dimensions: [], pixelSizeMicrons: PixelSize(x: x, y: y),
                      zStepMicrons: nil, metadata: LIFMetadata())
        }
        XCTAssertEqual(try AnalysisService.squarePixelSize(series(0.142, 0.142)), 0.142)
        XCTAssertEqual(try AnalysisService.squarePixelSize(series(0.1420001, 0.142)), 0.1420001,
                       "stored lengths rounded differently: the same pixel size")
        XCTAssertThrowsError(try AnalysisService.squarePixelSize(series(0.1, 0.2))) {
            XCTAssertEqual($0 as? AnalysisError, .nonSquarePixels(x: 0.1, y: 0.2))
        }
        XCTAssertThrowsError(try AnalysisService.squarePixelSize(series(0, 0))) {
            XCTAssertEqual($0 as? AnalysisError, .invalidPixelSize(0))
        }
    }

    // MARK: - Re-classification

    @MainActor
    func testReclassifyEqualsAFullRun() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        doc.setAnalysis(F.truthBase(w), series: 0)
        let first = try await doc.analyze(preset: F.preset, cells: .existing)
        let px = doc.seriesInfo.pixelSizeMicrons.x
        for (rThresh, redMinimumSD) in [(0.5, 1.0), (5.0, 1.0), (2.0, 0.0), (2.0, -1.0), (1.2, 3.0)] {
            var p = F.preset.puncta
            p.rThresh = rThresh
            p.redMinimumSD = redMinimumSD
            let cheap = try XCTUnwrap(try doc.reclassify(parameters: p))
            let full = try F.expected(w, pixelSize: px, parameters: p)
            XCTAssertEqual(cheap.spots, full.spots, "rThresh \(rThresh), redMinimumSD \(redMinimumSD)")
            XCTAssertEqual(cheap.parameters, p)
            let rerun = try await doc.analysisService.analyze(AnalysisJob(file: doc.file, series: 0, z: 1,
                preset: F.preset, parameters: p, cells: .existing(first)))
            XCTAssertEqual(cheap.spots, rerun.spots)
        }
        // A changed spot size or sensitivity needs detection again.
        var p = F.preset.puncta
        p.peakNstd = 3
        XCTAssertThrowsError(try doc.reclassify(parameters: p)) {
            XCTAssertEqual($0 as? AnalysisError, .needsRedetection)
        }
        p = F.preset.puncta
        p.rThresh = .infinity
        XCTAssertThrowsError(try doc.reclassify(parameters: p)) {
            XCTAssertEqual($0 as? AnalysisError, .invalidParameter(name: "rThresh", value: .infinity))
        }
        // Speed: well under 50 ms for the spots of a series (here a few dozen; the budget is per series).
        let start = Date()
        var q = F.preset.puncta
        q.rThresh = 3
        _ = try first.reclassified(with: q)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.05)
    }

    @MainActor
    func testThresholdChangesAreOneNamedUndoStep() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        doc.setAnalysis(F.truthBase(w), series: 0)
        let original = try await doc.analyze(preset: F.preset, cells: .existing)
        XCTAssertEqual(doc.undoAction, .analyzePuncta, "replacing an analysis is an undo step (M13)")
        for r in [2.5, 3.0, 4.0] {   // a dragged threshold
            var p = original.parameters
            p.rThresh = r
            try doc.reclassify(parameters: p)
        }
        XCTAssertEqual(doc.undoAction, .changeThreshold)
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, 4)
        XCTAssertEqual(doc.undo(), .changeThreshold)
        XCTAssertEqual(doc.analysis(for: 0), original, "one step back to before the drag")
        XCTAssertEqual(doc.undoAction, .analyzePuncta)
        XCTAssertEqual(doc.redo(), .changeThreshold)
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, 4)
        // Display changes never touch the analysis, and undo them separately.
        let before = doc.analysisRevision
        try doc.setChannel(2, gamma: 0.5)
        doc.setProjection(.max)
        doc.setProjection(.none)
        XCTAssertEqual(doc.analysisRevision, before)
        XCTAssertEqual(doc.analysis(for: 0)?.parameters.rThresh, 4)
        XCTAssertEqual(doc.undo(), .gamma)
        XCTAssertEqual(doc.undo(), .changeThreshold)
    }

    // MARK: - Latest wins and cancellation (Review Focus 3)

    @MainActor
    func testANewRunCancelsTheRunningOneAndNoStaleSpotsAreShown() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        doc.setAnalysis(F.truthBase(w), series: 0)
        let gate = ProgressGate()
        var old = F.preset.puncta
        old.spotSizeMicrons = 1.0
        let first = Task { @MainActor in
            try await doc.analyze(preset: F.preset, parameters: old, cells: .existing, progress: gate.callback)
        }
        await gate.waitForArrival()
        XCTAssertTrue(doc.analysesRunning.contains(0))
        // The user changes the spot size: a new run with the new parameters.
        let second = try await doc.analyze(preset: F.preset, cells: .existing)
        gate.open()
        let outcome = await first.result
        XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let shown = try XCTUnwrap(doc.analysis(for: 0))
        XCTAssertEqual(shown, second)
        XCTAssertEqual(shown.parameters, F.preset.puncta, "never the old run's parameters")
        let px = doc.seriesInfo.pixelSizeMicrons.x
        XCTAssertEqual(shown.spots, try F.expected(w, pixelSize: px).spots)
        XCTAssertTrue(doc.analysesRunning.isEmpty)
    }

    @MainActor
    func testAThresholdChangeDuringARunAppliesToItsResult() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        doc.setAnalysis(F.truthBase(w), series: 0)
        let gate = ProgressGate()
        let run = Task { @MainActor in
            try await doc.analyze(preset: F.preset, cells: .existing, progress: gate.callback)
        }
        await gate.waitForArrival()
        var p = F.preset.puncta
        p.rThresh = 0.7
        try doc.reclassify(parameters: p)
        gate.open()
        let result = try await run.value
        XCTAssertEqual(result.parameters.rThresh, 0.7)
        let px = doc.seriesInfo.pixelSizeMicrons.x
        XCTAssertEqual(result.spots, try F.expected(w, pixelSize: px, parameters: p).spots)
        XCTAssertEqual(doc.analysis(for: 0), result)
    }

    @MainActor
    func testCancellingARunLeavesTheAnalysisUnchanged() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        let gate = ProgressGate()
        let run = Task { @MainActor in try await doc.analyze(preset: F.preset, progress: gate.callback) }
        await gate.waitForArrival()
        run.cancel()
        gate.open()
        let outcome = await run.result
        XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertNil(doc.analysis(for: 0))
        XCTAssertTrue(doc.analysesRunning.isEmpty)

        // cancelAnalysis stops a run the same way.
        let gate2 = ProgressGate()
        let run2 = Task { @MainActor in try await doc.analyze(preset: F.preset, progress: gate2.callback) }
        await gate2.waitForArrival()
        doc.cancelAnalysis()
        gate2.open()
        let outcome2 = await run2.result
        XCTAssertThrowsError(try outcome2.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertNil(doc.analysis(for: 0))
    }

    func testServiceLatestWinsPerKeyOnly() async throws {
        let w = try fixture()
        let file = try LIFFile(url: w.url)
        let service = AnalysisService()
        let base = F.truthBase(w)
        let job = AnalysisJob(file: file, series: 0, z: 1, preset: F.preset, cells: .existing(base))
        let gate = ProgressGate()
        let key = AnalysisKey(scope: "test", series: 0)
        let first = Task { try await service.analyze(job, key: key, progress: gate.callback) }
        await gate.waitForArrival()
        // Another key runs alongside; the same key supersedes.
        let other = try await service.analyze(job, key: AnalysisKey(scope: "test", series: 1))
        let running = await service.isRunning(key)
        XCTAssertTrue(running)
        let latest = try await service.analyze(job, key: key)
        gate.open()
        let outcome = await first.result
        XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(other.spots, latest.spots)
        let stillRunning = await service.isRunning(key)
        XCTAssertFalse(stillRunning)
    }

    // MARK: - Cell edits (Review Focus 4)

    /// Every edit recounts only what it changed, and the result equals counting again in the edited cells.
    @MainActor
    func testEditsRecountLikeAFullRunAndUndo() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        doc.setAnalysis(F.truthBase(w), series: 0)
        let start = try await doc.analyze(preset: F.preset, cells: .existing)
        let file = AnalysisFile(doc.file)

        func assertMatchesFullRun(_ a: SeriesAnalysis, _ what: String, file path: StaticString = #filePath,
                                  line: UInt = #line) async throws {
            let full = try await doc.analysisService.analyze(AnalysisJob(file: file.file, series: 0, z: a.z,
                preset: F.preset, parameters: a.parameters, roles: a.roles, cells: .existing(a)))
            XCTAssertEqual(a.cells, full.cells, what, file: path, line: line)
            XCTAssertEqual(a.spots, full.spots, what, file: path, line: line)
        }

        // Delete: the cell and its spots go; the others are untouched.
        let deleted = try await doc.editCells(.delete([2]))
        XCTAssertEqual(deleted.cells.map(\.id), [1, 3, 4])
        XCTAssertFalse(deleted.spots.contains { $0.cell == 2 })
        XCTAssertEqual(deleted.spots, start.spots.filter { $0.cell != 2 })
        XCTAssertEqual(deleted.edits.deleted, 1)
        XCTAssertEqual(doc.undoAction, .deleteCell)
        try await assertMatchesFullRun(deleted, "delete")

        // Merge 1 and 3: the smallest id stays, area adds up, recounted.
        let merged = try await doc.editCells(.merge([1, 3]))
        XCTAssertEqual(merged.cells.map(\.id), [1, 4])
        XCTAssertEqual(merged.cell(1)?.area, (start.cell(1)?.area ?? 0) + (start.cell(3)?.area ?? 0))
        XCTAssertEqual(merged.edits.merged, 1)
        XCTAssertEqual(doc.undoAction, .mergeCells)
        try await assertMatchesFullRun(merged, "merge")

        // Split cell 4 by a vertical line through its middle: two cells, ids stable (4 keeps the larger piece).
        let box = try XCTUnwrap(merged.cell(4)).bounds
        let midX = Double(box.minX + box.maxX) / 2
        let split = try await doc.editCells(.split(4, line: [CellPoint(x: midX, y: Double(box.minY) - 2),
                                                             CellPoint(x: midX, y: Double(box.maxY) + 2)]))
        XCTAssertEqual(split.cells.map(\.id), [1, 4, 5])
        XCTAssertEqual(split.edits.split, 1)
        XCTAssertEqual(doc.undoAction, .splitCell)
        try await assertMatchesFullRun(split, "split")

        // Undo three times: back to the start; redo replays.
        XCTAssertEqual(doc.undo(), .splitCell)
        XCTAssertEqual(doc.analysis(for: 0), merged)
        XCTAssertEqual(doc.undo(), .mergeCells)
        XCTAssertEqual(doc.undo(), .deleteCell)
        XCTAssertEqual(doc.analysis(for: 0), start)
        XCTAssertEqual(doc.redo(), .deleteCell)
        XCTAssertEqual(doc.analysis(for: 0), deleted)

        // Add by drawing: an outline over the deleted cell's place gets the next id and its puncta.
        let gone = try XCTUnwrap(start.cell(2)).bounds
        let outline = [CellPoint(x: Double(gone.minX), y: Double(gone.minY)),
                       CellPoint(x: Double(gone.maxX), y: Double(gone.minY)),
                       CellPoint(x: Double(gone.maxX), y: Double(gone.maxY)),
                       CellPoint(x: Double(gone.minX), y: Double(gone.maxY))]
        let drawn = try await doc.editCells(.addOutline(outline))
        XCTAssertEqual(drawn.cells.map(\.id), [1, 3, 4, 5])
        XCTAssertEqual(drawn.edits.addedByDrawing, 1)
        XCTAssertEqual(doc.undoAction, .addCell)
        let planted = w.lc3.spots.filter { $0.cell == 2 }
        for p in planted {
            XCTAssertTrue(drawn.spots.contains { $0.x == p.x && $0.y == p.y && $0.cell == 5 }, "punctum \(p.x), \(p.y)")
        }
        try await assertMatchesFullRun(drawn, "add outline")

        // Redraw it as the true cell outline: the id stays.
        let trueOutline = w.lc3.cells[1].outline[0].map { CellPoint(x: $0.x, y: $0.y) }
        let redrawn = try await doc.editCells(.redraw(5, outline: trueOutline))
        XCTAssertEqual(redrawn.cells.map(\.id), [1, 3, 4, 5])
        XCTAssertEqual(redrawn.cell(5)?.area, w.lc3.cells[1].area)
        XCTAssertEqual(redrawn.edits.outlinesEdited, 1)
        XCTAssertEqual(doc.undoAction, .editCellOutline)
        try await assertMatchesFullRun(redrawn, "redraw")

        // Delete it again, then click inside: propagation outlines it, with its puncta.
        _ = try await doc.editCells(.delete([5]))
        let centre = w.lc3.spots.first { $0.cell == 2 }!
        let clicked = try await doc.editCells(.addByClick(x: centre.x, y: centre.y))
        XCTAssertEqual(clicked.cells.last?.id, 6, "M12: the deleted 5 is never reused")
        XCTAssertEqual(clicked.highestCellID, 6)
        XCTAssertEqual(clicked.edits.addedByClick, 1)
        let grown = try XCTUnwrap(clicked.cell(6)).mask(width: clicked.width, height: clicked.height)
        XCTAssertGreaterThanOrEqual(F.iou(grown, w.lc3.cells[1]), 0.8)
        try await assertMatchesFullRun(clicked, "add by click")

        // Edits that change nothing are not undo steps; bad ids and empty clicks are refused.
        let steps = doc.undoAction
        let same = try await doc.editCells(.merge([1]))
        XCTAssertEqual(same, clicked)
        XCTAssertEqual(doc.undoAction, steps)
        await assertAnalysisError(.unknownCell(42)) { _ = try await doc.editCells(.delete([42])) }
        await assertAnalysisError(.noCellAtPoint(x: 1, y: 1)) { _ = try await doc.editCells(.addByClick(x: 1, y: 1)) }
        await assertAnalysisError(.emptyOutline) {
            _ = try await doc.editCells(.addOutline([CellPoint(x: 0, y: 0), CellPoint(x: 1, y: 0)]))
        }
        // M13: an explicit run that replaces the analysis is the step "Analyze Puncta"; undo brings the hand-edited
        // analysis back and the edits' steps before it stay.
        let edited = try XCTUnwrap(doc.analysis(for: 0))
        let editStep = doc.undoAction
        _ = try await doc.analyze(preset: F.preset)
        XCTAssertEqual(doc.undoAction, .analyzePuncta)
        XCTAssertEqual(doc.undo(), .analyzePuncta)
        XCTAssertEqual(doc.analysis(for: 0), edited)
        XCTAssertEqual(doc.undoAction, editStep)
        XCTAssertEqual(doc.redo(), .analyzePuncta)
        XCTAssertNotEqual(doc.analysis(for: 0), edited)
    }

    /// Final review core I1: analysis steps that finish during a display-settings drag (a batch) neither vanish
    /// into the drag's step nor swallow it.
    @MainActor
    func testAnalysisStepsNeverJoinADisplayDrag() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        doc.setAnalysis(F.truthBase(w), series: 0)
        let first = try await doc.analyze(preset: F.preset, cells: .existing)
        let gamma = doc.currentSettings[2].gamma
        // The drag's change first, then a batch analysis finishes mid-drag.
        doc.beginBatch()
        try doc.setChannel(2, gamma: 0.5)
        var p = F.preset.puncta
        p.rThresh = 4
        _ = try await doc.analyze(preset: F.preset, parameters: p, cells: .existing, undoAction: .batchAnalysis)
        try doc.setChannel(2, gamma: 0.7)
        doc.endBatch()
        XCTAssertEqual(doc.undo(), .batchAnalysis)
        XCTAssertEqual(doc.analysis(for: 0), first)
        XCTAssertEqual(doc.undo(), .gamma)
        XCTAssertEqual(doc.currentSettings[2].gamma, gamma)
        XCTAssertEqual(doc.undoAction, .analyzePuncta)
        // An analysis step first (a threshold change), then the drag's change.
        doc.beginBatch()
        try doc.reclassify(parameters: p)
        try doc.setChannel(2, gamma: 0.5)
        try doc.setChannel(2, gamma: 0.6)
        doc.endBatch()
        XCTAssertEqual(doc.undo(), .gamma)
        XCTAssertEqual(doc.currentSettings[2].gamma, gamma)
        XCTAssertEqual(doc.undo(), .changeThreshold)
        XCTAssertEqual(doc.analysis(for: 0), first)
    }

    /// Owner ruling M12: cell numbers are never reused within an analysis, across recounts and the sidecar.
    @MainActor
    func testCellNumbersAreNeverReused() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        doc.setAnalysis(F.truthBase(w), series: 0)
        let start = try await doc.analyze(preset: F.preset, cells: .existing)
        let top = try XCTUnwrap(start.cells.map(\.id).max())
        XCTAssertEqual(start.highestCellID, top)
        let deleted = try await doc.editCells(.delete([top]))
        XCTAssertEqual(deleted.highestCellID, top, "a deleted number stays used")
        // Counting again in the same cells keeps the mark.
        let recount = try await doc.analyze(preset: F.preset, cells: .existing)
        XCTAssertEqual(recount.highestCellID, top)
        let gone = try XCTUnwrap(start.cell(top)).bounds
        let added = try await doc.editCells(.addOutline([
            CellPoint(x: Double(gone.minX), y: Double(gone.minY)), CellPoint(x: Double(gone.maxX), y: Double(gone.minY)),
            CellPoint(x: Double(gone.maxX), y: Double(gone.maxY)), CellPoint(x: Double(gone.minX), y: Double(gone.maxY)),
        ]))
        XCTAssertEqual(added.cells.last?.id, top + 1)
        XCTAssertEqual(added.highestCellID, top + 1)
        // Saved in the sidecar; an older record without it starts at its highest current number.
        _ = try await doc.editCells(.delete([top + 1]))
        let saved = try XCTUnwrap(doc.analysis(for: 0))
        let data = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(SeriesAnalysis.self, from: data)
        XCTAssertEqual(decoded.highestCellID, top + 1)
        XCTAssertEqual(decoded, saved)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["highestCellID"] = nil
        let old = try JSONDecoder().decode(SeriesAnalysis.self,
                                           from: try JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(old.highestCellID, saved.cells.map(\.id).max())
        XCTAssertEqual(CellEdit.nextId([], highestId: 7), 8)
    }

    /// Without a nuclear channel cells are marked by hand: the first click starts an analysis with no cells.
    @MainActor
    func testCellsMarkedByHandFromScratch() async throws {
        let w = try F.write(to: dir.appendingPathComponent("manual.lif"), luts: ["Grey", "GFP", "mRFP"])
        let (_, doc) = try await open(w)
        await assertAnalysisError(.noNuclearChannel) { _ = try await doc.analyze(preset: F.preset) }
        await assertAnalysisError(.noAnalysis(series: 0)) { _ = try await doc.editCells(.delete([1])) }
        let p = w.lc3.spots[0]
        let first = try await doc.editCells(.addByClick(x: p.x, y: p.y), preset: F.preset)
        XCTAssertEqual(first.cellOrigin, .manual)
        XCTAssertEqual(first.cells.map(\.id), [1])
        XCTAssertEqual(first.presetName, "Test LC3")
        XCTAssertEqual(first.roles, ChannelRoles(nuclei: nil, red: 2, green: 1))
        XCTAssertEqual(first.edits.addedByClick, 1)
        XCTAssertNotNil(first.focus)
        XCTAssertFalse(first.spots.isEmpty)
        XCTAssertEqual(doc.undoAction, .addCell)
        XCTAssertEqual(doc.undo(), .addCell)
        XCTAssertNil(doc.analysis(for: 0), "undo of the first cell removes the analysis")
        XCTAssertEqual(doc.redo(), .addCell)
        XCTAssertEqual(doc.analysis(for: 0), first)
        // Counting again keeps the manual origin.
        let again = try await doc.analyze(preset: F.preset, cells: .existing)
        XCTAssertEqual(again.cellOrigin, .manual)
        XCTAssertEqual(again.spots, first.spots)
    }

    // MARK: - Review Focus 1: border cells, empty cells, no cells

    @MainActor
    func testEmptyResultsAreValidRowsNotCrashes() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        let width = w.lc3.width, height = w.lc3.height
        // A cell touching two borders (top-left corner) and a cell in flat background (no maxima).
        var corner = [Bool](repeating: false, count: width * height)
        for y in 0..<12 { for x in 0..<12 { corner[y * width + x] = true } }
        var flat = [Bool](repeating: false, count: width * height)
        for y in 70..<74 { for x in 94..<98 { flat[y * width + x] = true } }
        var base = F.truthBase(w)
        let zero = AnalysisService.zeroStats
        base.cells = [CellRecord(CellMask(id: 1, width: width, height: height, bits: corner), redStatistics: zero),
                      CellRecord(CellMask(id: 2, width: width, height: height, bits: flat), redStatistics: zero)]
        doc.setAnalysis(base, series: 0)
        let a = try await doc.analyze(preset: F.preset, cells: .existing)
        let rows = ResultsTable.rows(AnalysedSeries(file: "f.lif", condition: "c", analysis: a))
        XCTAssertEqual(rows.count, 2)
        for row in rows {
            XCTAssertTrue(row.areaMicrons2.isFinite && row.redMinimum.isFinite, "\(row)")
            if row.red == 0 { XCTAssertNil(row.ratio) }
        }
        let csv = AnalysisCSV.cells(rows, header: [])
        XCTAssertFalse(csv.contains("nan") || csv.contains("inf"), csv)

        // An image without cells: no rows, a summary of zeros, ratio nil, a valid CSV.
        let none = SeriesAnalysis(series: 0, seriesName: "s", z: 0, depth: 1, width: 4, height: 4,
                                  pixelSizeMicrons: 0.1, presetName: "p", parameters: PunctaParameters(),
                                  segmentation: SegmentationParameters(), roles: ChannelRoles(red: 0, green: 1),
                                  cellOrigin: .nuclei, cells: [], spots: [], dogStandardDeviation: 0, prominence: 0)
        let item = AnalysedSeries(file: "f.lif", condition: "c", analysis: none)
        XCTAssertEqual(ResultsTable.rows(item), [])
        let summary = ResultsTable.summary(item)
        XCTAssertEqual(summary.cells, 0)
        XCTAssertNil(summary.ratio)
        XCTAssertEqual(none.warnings, [.noCells])
        let empty = AnalysisCSV.cells([item], exported: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(empty.hasSuffix(AnalysisCSV.cellColumns.joined(separator: ",") + "\n"), empty)
        XCTAssertEqual(ResultsTable.grouped([item]).first?.ratio, nil)
        XCTAssertEqual(ResultsTable.grouped([item]).first?.meanYellowPerCell, nil)
    }

    /// Nuclei segmentation on an image without nuclei gives an empty (valid) analysis, not an error.
    @MainActor
    func testNoNucleiGivesAnEmptyAnalysis() async throws {
        let url = dir.appendingPathComponent("blank.lif")
        var s = SyntheticLIFFile.Series(name: "blank", width: 64, height: 64, channels: 3, depth: 1, bits: 8,
                                        luts: ["DAPI", "GFP", "mRFP"])
        s.pixelSizeMicrons = 0.5
        s.pixels = { _, _, _, _ in 10 }
        try SyntheticLIFFile.write([s], to: url)
        let viewer = ViewerState(renderService: RenderService())
        viewer.sidecarEnabled = false
        let doc = try await viewer.open(url: url)
        doc.analysisService = AnalysisService()
        let a = try await doc.analyze(preset: F.preset)
        XCTAssertEqual(a.cells, [])
        XCTAssertEqual(a.spots, [])
        XCTAssertEqual(a.warnings.first, .noCells)
    }

    // MARK: - Memory

    /// Nothing image-sized is kept: every array in the saved analysis is far smaller than the image.
    @MainActor
    func testNoImageSizedArraysAreRetained() async throws {
        let w = try F.write(to: dir.appendingPathComponent("big.lif"), cells: 9, width: 400, height: 360)
        let (_, doc) = try await open(w)
        let a = try await doc.analyze(preset: F.preset)
        XCTAssertFalse(a.cells.isEmpty)
        let pixels = a.width * a.height
        func largestArray(_ value: Any) -> Int {
            let mirror = Mirror(reflecting: value)
            var best = mirror.displayStyle == .collection ? mirror.children.count : 0
            for child in mirror.children { best = max(best, largestArray(child.value)) }
            return best
        }
        let largest = largestArray(a)
        XCTAssertLessThan(largest, pixels / 10, "largest array \(largest) of an image of \(pixels) pixels")
        let encoded = try JSONEncoder().encode(a)
        XCTAssertLessThan(encoded.count, pixels / 2, "the saved analysis is compact (\(encoded.count) bytes)")
    }

    // MARK: - Main actor

    /// Analysis, edits and re-classification never run heavy work on the main thread.
    @MainActor
    func testAnalysisNeverBlocksTheMainActor() async throws {
        let w = try F.write(to: dir.appendingPathComponent("busy.lif"), cells: 9, width: 400, height: 360)
        let (_, doc) = try await open(w)
        _ = HeavyWorkProbe.drainMainThreadHits()
        let heartbeat = Heartbeat()
        heartbeat.start()
        let a = try await doc.analyze(preset: F.preset)
        let first = try XCTUnwrap(a.cells.first?.id)
        _ = try await doc.editCells(.delete([first]))
        let spot = try XCTUnwrap(w.lc3.spots.first { s in !(doc.analysis(for: 0)?.cellMasks()
            .contains { $0.contains(x: s.x, y: s.y) } ?? true) })
        _ = try await doc.editCells(.addByClick(x: spot.x, y: spot.y))
        var p = a.parameters
        p.rThresh = 3
        try doc.reclassify(parameters: p)
        _ = try await doc.analyze(preset: F.preset, cells: .existing)
        await heartbeat.stop()
        XCTAssertEqual(HeavyWorkProbe.drainMainThreadHits(), [], "heavy entry points ran on the main thread")
        let failures = MainActorGapCheck.failures(heartbeat.gaps)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "; "))
    }

    // MARK: - Fix round 1

    /// Cancelling and re-running in the same main-actor turn: only the old run stops; the new one is shown.
    @MainActor
    func testCancelThenAnalyzeAtOnceShowsTheNewRun() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        doc.setAnalysis(F.truthBase(w), series: 0)
        let gate = ProgressGate()
        var old = F.preset.puncta
        old.peakNstd = 3
        let first = Task { @MainActor in
            try await doc.analyze(preset: F.preset, parameters: old, cells: .existing, progress: gate.callback)
        }
        await gate.waitForArrival()
        doc.cancelAnalysis()
        let fresh = try await doc.analyze(preset: F.preset, parameters: F.preset.puncta, cells: .existing)
        gate.open()
        let outcome = await first.result
        XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(doc.analysis(for: 0), fresh)
        XCTAssertEqual(fresh.parameters, F.preset.puncta)
        XCTAssertTrue(doc.analysesRunning.isEmpty)
        // A cancel with nothing running is harmless, and the next run is not affected.
        doc.cancelAnalysis()
        let next = try await doc.analyze(preset: F.preset, cells: .existing)
        XCTAssertEqual(next.spots, fresh.spots)
    }

    /// Spot order is ImageJ's Find Maxima order per cell, cells in analysis order: identical on every run.
    func testSpotOrderIsDeterministic() async throws {
        let w = try fixture()
        let file = try LIFFile(url: w.url)
        let service = AnalysisService()
        let job = AnalysisJob(file: file, series: 0, z: 1, preset: F.preset)
        let a = try await service.analyze(job)
        let b = try await service.analyze(job)
        XCTAssertFalse(a.spots.isEmpty)
        XCTAssertEqual(a.spots, b.spots, "same spots in the same order")
        XCTAssertEqual(a.cells, b.cells)
        // Cell by cell, in the order of `cells`.
        let order = a.cells.map(\.id)
        let seen = a.spots.map(\.cell).reduce(into: [Int]()) { if $0.last != $1 { $0.append($1) } }
        XCTAssertEqual(seen, order.filter { id in a.spots.contains { $0.cell == id } })
    }

    /// Merge and a diagonal split through the service (CellEdit.split fixed on feature/analysis) equal a full run.
    @MainActor
    func testMergeAndDiagonalSplitThroughTheService() async throws {
        let w = try fixture()
        let (_, doc) = try await open(w)
        doc.setAnalysis(F.truthBase(w), series: 0)
        _ = try await doc.analyze(preset: F.preset, cells: .existing)
        let merged = try await doc.editCells(.merge([2, 4]))
        XCTAssertEqual(merged.cells.map(\.id), [1, 2, 3])
        XCTAssertEqual(merged.spots.filter { $0.cell == 2 && $0.cls != .black }.count, 12,
                       "both cells' planted puncta, recounted")
        let box = try XCTUnwrap(merged.cell(1)).bounds
        let cut = [CellPoint(x: Double(box.minX) - 1, y: Double(box.minY) - 1),
                   CellPoint(x: Double(box.maxX) + 1, y: Double(box.maxY) + 1)]
        let split = try await doc.editCells(.split(1, line: cut))
        XCTAssertEqual(split.cells.map(\.id), [1, 2, 3, 5],
                       "a diagonal cut splits the cell; the new piece gets 5 (4 was merged away: never reused, M12)")
        XCTAssertEqual(split.edits.split, 1)
        XCTAssertLessThanOrEqual((split.cell(1)?.area ?? 0) + (split.cell(5)?.area ?? 0), merged.cell(1)?.area ?? 0)
        XCTAssertGreaterThan(split.cell(5)?.area ?? 0, 0)
        let full = try await doc.analysisService.analyze(AnalysisJob(file: doc.file, series: 0, z: 1, preset: F.preset,
            parameters: split.parameters, roles: split.roles, cells: .existing(split)))
        XCTAssertEqual(split.cells, full.cells)
        XCTAssertEqual(split.spots, full.spots)
        XCTAssertEqual(doc.undo(), .splitCell)
        XCTAssertEqual(doc.analysis(for: 0), merged)
    }

    /// Display changes never re-encode the saved analyses (the writer keeps their encoded form), encoding runs off
    /// the main actor, and the saved analysis bytes stay the same.
    @MainActor
    func testDisplayChangesDoNotReencodeAnalyses() async throws {
        let w = try F.write(to: dir.appendingPathComponent("sidecar.lif"), cells: 9, width: 400, height: 360)
        let viewer = ViewerState(renderService: RenderService())
        let doc = try await viewer.open(url: w.url)
        doc.analysisService = AnalysisService()
        _ = try await doc.analyze(preset: F.preset)
        await doc.flushSidecar()
        XCTAssertEqual(doc.sidecarWriter.analysisEncodeCount, 1)
        func savedAnalysis() throws -> NSDictionary? {
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: Sidecar.url(for: w.url))) as? [String: Any]
            return json?["analysis"] as? NSDictionary
        }
        let before = try savedAnalysis()
        XCTAssertNotNil(before)
        _ = HeavyWorkProbe.drainMainThreadHits()
        let heartbeat = Heartbeat()
        heartbeat.start()
        for tick in 0..<40 {   // a slider being dragged, with saves landing in between
            try doc.setChannel(2, max: 2000 + tick * 10)
            try await Task.sleep(nanoseconds: 10_000_000)   // ~100 ticks a second, as a drag sends them
            if tick % 10 == 9 { await doc.flushSidecar() }
        }
        await doc.flushSidecar()
        await heartbeat.stop()
        XCTAssertEqual(doc.sidecarWriter.analysisEncodeCount, 1, "display changes reuse the encoded analysis")
        XCTAssertEqual(try savedAnalysis(), before)
        XCTAssertEqual(Sidecar.load(for: w.url, series: doc.file.series)?[0]?[2].max, 2390)
        XCTAssertEqual(HeavyWorkProbe.drainMainThreadHits(), [])
        let failures = MainActorGapCheck.failures(heartbeat.gaps)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "; "))
        // An analysis change is encoded once more.
        _ = try await doc.editCells(.delete([try XCTUnwrap(doc.analysis(for: 0)?.cells.first?.id)]))
        await doc.flushSidecar()
        XCTAssertEqual(doc.sidecarWriter.analysisEncodeCount, 2)
    }

    // MARK: - Helpers

    @MainActor
    private func assertAnalysisError(_ expected: AnalysisError, file: StaticString = #filePath, line: UInt = #line,
                                     _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as AnalysisError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }
}

/// Records progress stages (called from the worker thread).
final class StageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [AnalysisProgress.Stage] = []

    var stages: [AnalysisProgress.Stage] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    var callback: @Sendable (AnalysisProgress) -> Void {
        { [self] progress in
            lock.lock()
            recorded.append(progress.stage)
            lock.unlock()
        }
    }
}
