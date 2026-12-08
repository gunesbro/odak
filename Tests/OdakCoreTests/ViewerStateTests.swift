import XCTest
import CoreGraphics
import ImageIO
import Metal
import LIFKit
import LIFRender
@testable import OdakCore

final class ViewerStateTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-core-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Helpers

    private typealias S = SyntheticLIFFile.Series

    /// Series 0: 16x12, 2 channels (Green, Red), depth 5, negative Z length. Series 1: 8x8, 1 channel, depth 4.
    private func twoSeriesFile(name: String = "sample.lif") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try SyntheticLIFFile.write([
            S(name: "Alpha", width: 16, height: 12, channels: 2, depth: 5, luts: ["Green", "Red"], zLength: -1.0e-5),
            S(name: "Beta", width: 8, height: 8, channels: 1, depth: 4, luts: ["Blue"]),
        ], to: url)
        return url
    }

    private func requireMetal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available on this machine; rendering tests need a GPU.")
        }
    }

    @MainActor
    private func expectThrows<T: Sendable>(_ expected: LIFError, file: StaticString = #filePath, line: UInt = #line,
                                 _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? LIFError, expected, "\(error)", file: file, line: line)
        }
    }

    private func isOutOfRange(_ error: Error) -> Bool {
        if case .outOfRange? = error as? LIFError { return true }
        return false
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func modificationDate(_ url: URL) throws -> Date {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }

    private func pixelSize(_ url: URL) throws -> (Int, Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (props[kCGImagePropertyPixelWidth] as? Int ?? -1, props[kCGImagePropertyPixelHeight] as? Int ?? -1)
    }

    // MARK: - Open / select

    @MainActor
    func testOpenRejectsNonLIF() async throws {
        let url = dir.appendingPathComponent("notes.lif")
        try Data("definitely not a Leica file".utf8).write(to: url)
        let state = ViewerState(renderService: RenderService())
        await expectThrows(.notALIF) { try await state.open(url: url) }
        XCTAssertTrue(state.documents.isEmpty)
        XCTAssertNil(state.frontmost)
    }

    @MainActor
    func testDefaultsOnSelect() async throws {
        let state = ViewerState(renderService: RenderService())
        let doc = try await state.open(url: try twoSeriesFile())
        XCTAssertEqual(doc.selectedSeries, 0)
        XCTAssertEqual(doc.z, 5 / 2)
        XCTAssertEqual(doc.projection, .none)
        XCTAssertEqual(doc.currentSettings.map(\.lut), [.green, .red])
        XCTAssertTrue(doc.currentSettings.allSatisfy { $0.visible && $0.min == 0 && $0.max == 255 && $0.gamma == 1 })

        try doc.setZ(4)
        doc.setProjection(.max)
        try doc.selectSeries(1)
        XCTAssertEqual(doc.z, 4 / 2)
        XCTAssertEqual(doc.projection, .none)
        XCTAssertEqual(doc.currentSettings, [ChannelSettings(lut: .blue, max: 255)])

        try doc.selectSeries(0)
        XCTAssertEqual(doc.z, 2)
        let snapshot = doc.stateSnapshot()
        XCTAssertEqual(snapshot.series, 0)
        XCTAssertEqual(snapshot.seriesName, "Alpha")
        XCTAssertEqual(snapshot.depth, 5)
        XCTAssertEqual(snapshot.frames, 1)
        XCTAssertEqual(snapshot.channels.count, 2)
        XCTAssertEqual(snapshot.zoom, 1)
        XCTAssertGreaterThan(snapshot.pixelSizeMicrons, 0)
        XCTAssertEqual(try XCTUnwrap(snapshot.zStepMicrons), 2.5, accuracy: 1e-9)   // |-10 µm| / 4 steps
        let decoded = try JSONDecoder().decode(DocumentState.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded, snapshot)
    }

    @MainActor
    func testDocumentIDsFrontmostAndClose() async throws {
        let state = ViewerState(renderService: RenderService())
        XCTAssertThrowsError(try state.document(nil)) { XCTAssertEqual($0 as? ViewerError, .noDocument) }
        let url = try twoSeriesFile()
        let a = try await state.open(url: url)
        let b = try await state.open(url: url)
        XCTAssertEqual(a.id.raw + 1, b.id.raw)
        XCTAssertEqual(state.frontmost, b.id)
        XCTAssertTrue(try state.document(nil) === b)
        XCTAssertTrue(try state.document(a.id) === a)
        await state.close(b.id)
        XCTAssertEqual(state.frontmost, a.id)
        XCTAssertThrowsError(try state.document(b.id)) { XCTAssertEqual($0 as? ViewerError, .unknownDocument(b.id)) }
        await state.close(a.id)
        XCTAssertNil(state.frontmost)
        XCTAssertTrue(state.documents.isEmpty)
    }

    @MainActor
    func testSetZOutOfRange() async throws {
        let state = ViewerState(renderService: RenderService())
        let doc = try await state.open(url: try twoSeriesFile())
        XCTAssertThrowsError(try doc.setZ(5)) { XCTAssertTrue(self.isOutOfRange($0), "\($0)") }
        XCTAssertThrowsError(try doc.setZ(-1)) { XCTAssertTrue(self.isOutOfRange($0), "\($0)") }
        XCTAssertEqual(doc.z, 2)
        try doc.setZ(4)
        XCTAssertEqual(doc.z, 4)
        XCTAssertThrowsError(try doc.setT(1)) { XCTAssertTrue(self.isOutOfRange($0), "\($0)") }
        XCTAssertThrowsError(try doc.selectSeries(7)) { XCTAssertTrue(self.isOutOfRange($0), "\($0)") }
    }

    @MainActor
    func testSetChannelClamps() async throws {
        let state = ViewerState(renderService: RenderService())
        let doc = try await state.open(url: try twoSeriesFile())
        try doc.setChannel(0, min: 300)
        XCTAssertEqual(doc.currentSettings[0].min, 254)
        XCTAssertEqual(doc.currentSettings[0].max, 255)

        try doc.setChannel(0, min: -5, max: 1000, gamma: 10)
        XCTAssertEqual(doc.currentSettings[0].min, 0)
        XCTAssertEqual(doc.currentSettings[0].max, 255)
        XCTAssertEqual(doc.currentSettings[0].gamma, 5)

        try doc.setChannel(1, visible: false, customColor: SIMD3(0.5, 2, -1), max: 0, gamma: 0)
        XCTAssertEqual(doc.currentSettings[1].visible, false)
        XCTAssertEqual(doc.currentSettings[1].customColor, SIMD3(0.5, 1, 0))
        XCTAssertEqual(doc.currentSettings[1].max, 1)
        XCTAssertEqual(doc.currentSettings[1].min, 0)
        XCTAssertEqual(doc.currentSettings[1].gamma, 0.1, accuracy: 1e-6)

        try doc.setChannel(1, lut: .cyan)
        XCTAssertEqual(doc.currentSettings[1].lut, .cyan)
        XCTAssertNil(doc.currentSettings[1].customColor, "choosing a LUT clears the custom colour")

        XCTAssertThrowsError(try doc.setChannel(2, visible: true)) { XCTAssertTrue(self.isOutOfRange($0), "\($0)") }

        // The settings setter goes through the same clamping.
        var all = doc.currentSettings
        all[0].min = 999
        doc.currentSettings = all
        XCTAssertEqual(doc.currentSettings[0].min, 254)
    }

    @MainActor
    func testAutoContrastAll() async throws {
        let state = ViewerState(renderService: RenderService())
        let doc = try await state.open(url: try twoSeriesFile())
        try await doc.autoContrast(channel: nil, low: 0.1, high: 99.9)
        for c in 0..<2 {
            let expected = try doc.file.autoContrast(series: 0, channel: c, z: doc.z, lowPercentile: 0.1,
                                                     highPercentile: 99.9)
            XCTAssertEqual(doc.currentSettings[c].min, expected.min, "channel \(c)")
            XCTAssertEqual(doc.currentSettings[c].max, expected.max, "channel \(c)")
            XCTAssertLessThan(doc.currentSettings[c].max, 255, "the 16x12 ramp does not reach 255")
        }
        XCTAssertGreaterThan(doc.currentSettings[1].min, doc.currentSettings[0].min, "channel 1 is offset by 37")

        try await doc.autoContrast(channel: 0, low: 0, high: 50)
        XCTAssertLessThan(doc.currentSettings[0].max, doc.currentSettings[1].max)
        do {
            try await doc.autoContrast(channel: 5, low: 0.1, high: 99.9)
            XCTFail("expected outOfRange")
        } catch {
            XCTAssertTrue(isOutOfRange(error), "\(error)")
        }
    }

    /// In max-projection mode Auto Contrast stretches to the projection's histogram (what the channel cards and
    /// get_histogram show), not to the current Z plane: the brightest pixels sit in the last, non-current slice.
    @MainActor
    func testAutoContrastInMaxProjectionUsesProjectionHistogram() async throws {
        for bits in [8, 12] {
            let url = dir.appendingPathComponent("mip\(bits).lif")
            try SyntheticLIFFile.write([S(name: "Stack", width: 16, height: 12, channels: 2, depth: 5, bits: bits)], to: url)
            let doc = try await ViewerState(renderService: RenderService()).open(url: url)
            try doc.setZ(0)
            doc.setProjection(.max)
            try await doc.autoContrast(channel: nil, low: 0.1, high: 99.9)
            for c in 0..<2 {
                let mip = LIFFile.autoContrastLimits(bins: try Histograms.maxProjection(doc.file, series: 0, channel: c),
                                                     bitDepth: bits, lowPercentile: 0.1, highPercentile: 99.9)
                let plane = try doc.file.autoContrast(series: 0, channel: c, z: 0, lowPercentile: 0.1, highPercentile: 99.9)
                XCTAssertGreaterThan(mip.max, plane.max, "\(bits)-bit channel \(c): the projection is brighter")
                XCTAssertEqual(doc.currentSettings[c].min, mip.min, "\(bits)-bit channel \(c)")
                XCTAssertEqual(doc.currentSettings[c].max, mip.max, "\(bits)-bit channel \(c)")
            }
            doc.setProjection(.none)
            try await doc.autoContrast(channel: 0, low: 0.1, high: 99.9)
            let plane = try doc.file.autoContrast(series: 0, channel: 0, z: 0, lowPercentile: 0.1, highPercentile: 99.9)
            XCTAssertEqual(doc.currentSettings[0].max, plane.max, "back on a Z plane, the plane's histogram is used")
        }
    }

    @MainActor
    func testSelectUnreadableSeriesThrowsAndKeepsSelection() async throws {
        let url = dir.appendingPathComponent("broken.lif")
        try SyntheticLIFFile.write([
            S(name: "Broken", width: 8, height: 8, channels: 1, depth: 2, missingBlock: true),
            S(name: "Good", width: 8, height: 8, channels: 1, depth: 3),
            S(name: "Good2", width: 8, height: 8, channels: 2, depth: 6),
        ], to: url)
        let state = ViewerState(renderService: RenderService())
        let doc = try await state.open(url: url)
        XCTAssertEqual(doc.selectedSeries, 1, "opening selects the first readable series")
        try doc.selectSeries(2)
        try doc.setZ(5)
        XCTAssertThrowsError(try doc.selectSeries(0)) { XCTAssertEqual($0 as? LIFError, .missingBlock("M0")) }
        XCTAssertEqual(doc.selectedSeries, 2)
        XCTAssertEqual(doc.z, 5)
        XCTAssertEqual(doc.currentSettings.count, 2)
    }

    // MARK: - Sidecar

    @MainActor
    func testSidecarRoundTrip() async throws {
        let url = try twoSeriesFile()
        let lifBytes = try Data(contentsOf: url)
        let lifDate = try modificationDate(url)
        let sidecar = Sidecar.url(for: url)
        XCTAssertEqual(sidecar.lastPathComponent, "sample.lif.odak.json")

        let state = ViewerState(renderService: RenderService())
        let doc = try await state.open(url: url)
        try doc.setChannel(1, gamma: 2.5)
        try doc.setChannel(0, visible: false, customColor: SIMD3(0.25, 0.5, 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path), "save is debounced")
        let saved = await waitUntil { FileManager.default.fileExists(atPath: sidecar.path) }
        XCTAssertTrue(saved, "sidecar written after the 500 ms debounce")
        XCTAssertNil(doc.lastSidecarError)

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertNotNil(json["autoApplied"] as? [Int])
        XCTAssertNotNil((json["series"] as? [String: Any])?["0"])

        await state.close(doc.id)
        let reopened = try await ViewerState(renderService: RenderService()).open(url: url)
        XCTAssertEqual(reopened.currentSettings[1].gamma, 2.5)
        XCTAssertEqual(reopened.currentSettings[0].visible, false)
        XCTAssertEqual(reopened.currentSettings[0].customColor, SIMD3(0.25, 0.5, 1))
        XCTAssertEqual(reopened.currentSettings[0].lut, .green)

        XCTAssertEqual(try modificationDate(url), lifDate, ".lif mtime unchanged")
        XCTAssertEqual(try Data(contentsOf: url), lifBytes, ".lif bytes unchanged")
    }

    @MainActor
    func testSidecarPartialFileFallsBackToDefaults() async throws {
        let url = try twoSeriesFile()
        let partial = #"{ "version": "one", "series": { "0": [ { "gamma": 2 }, { "lut": "bogus", "max": 9999, "min": "x" } ], "1": 5, "9": [ {} ] }, "autoApplied": "x", "extra": true }"#
        try Data(partial.utf8).write(to: Sidecar.url(for: url))
        let doc = try await ViewerState(renderService: RenderService()).open(url: url)
        XCTAssertEqual(doc.currentSettings[0], ChannelSettings(lut: .green, max: 255, gamma: 2))
        XCTAssertEqual(doc.currentSettings[1], ChannelSettings(lut: .red, max: 255))
        XCTAssertNil(doc.channelSettings[9])
        XCTAssertNil(doc.lastSidecarError)

        // A malformed channel entry falls back to that channel's defaults only.
        try Data(#"{"series":{"0":[7,{"gamma":4}]}}"#.utf8).write(to: Sidecar.url(for: url))
        let docLossy = try await ViewerState(renderService: RenderService()).open(url: url)
        XCTAssertEqual(docLossy.currentSettings, [ChannelSettings(lut: .green, max: 255),
                                                  ChannelSettings(lut: .red, max: 255, gamma: 4)])

        // Wrong channel count for series 1 and an unreadable file both fall back to defaults.
        try Data(#"{"version":1,"series":{"1":[{"gamma":3},{"gamma":3}]}}"#.utf8).write(to: Sidecar.url(for: url))
        let doc2 = try await ViewerState(renderService: RenderService()).open(url: url)
        try doc2.selectSeries(1)
        XCTAssertEqual(doc2.currentSettings, [ChannelSettings(lut: .blue, max: 255)])

        try Data("{ not json".utf8).write(to: Sidecar.url(for: url))
        let doc3 = try await ViewerState(renderService: RenderService()).open(url: url)
        XCTAssertEqual(doc3.currentSettings, [ChannelSettings(lut: .green, max: 255), ChannelSettings(lut: .red, max: 255)])
    }

    @MainActor
    func testSidecarUnwritableDirectoryKeepsSettingsInMemory() async throws {
        let url = try twoSeriesFile()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let doc = try await ViewerState(renderService: RenderService()).open(url: url)
        try doc.setChannel(0, gamma: 3)
        await doc.flushSidecar()
        let failed = await waitUntil { doc.lastSidecarError != nil }
        XCTAssertTrue(failed, "a failed write is recorded")
        XCTAssertEqual(doc.currentSettings[0].gamma, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Sidecar.url(for: url).path))
    }

    // MARK: - Rendering / export

    @MainActor
    func testRenderCurrentSizeMatchesSeries() async throws {
        try requireMetal()
        let url = dir.appendingPathComponent("render.lif")
        try SyntheticLIFFile.write([S(name: "R", width: 24, height: 16, channels: 2, depth: 3, bits: 12)], to: url)
        let doc = try await ViewerState(renderService: RenderService()).open(url: url)
        let image = try await doc.renderCurrent().image
        XCTAssertEqual(image.width, 24)
        XCTAssertEqual(image.height, 16)
        let doubled = try await doc.renderCurrent(scale: 2).image
        XCTAssertEqual(doubled.width, 48)
        XCTAssertEqual(doubled.height, 32)
        doc.setProjection(.max)
        let projected = try await doc.renderCurrent().image
        XCTAssertEqual(projected.width, 24)
        XCTAssertEqual(projected.height, 16)
        try doc.setChannel(0, visible: false)
        try doc.setChannel(1, visible: false)
        let black = try await doc.renderCurrent().image
        XCTAssertEqual(black.width, 24)
        do {
            _ = try await doc.renderCurrent(scale: 3)
            XCTFail("expected outOfRange")
        } catch {
            XCTAssertTrue(isOutOfRange(error), "\(error)")
        }
    }

    @MainActor
    func testExportCompositeWritesOneFile() async throws {
        try requireMetal()
        let doc = try await ViewerState(renderService: RenderService()).open(url: try twoSeriesFile())
        let urls = try await doc.export(to: dir.appendingPathComponent("out.png"),
                                        options: ExportOptions(format: .png, scaleBar: true, scale: 2))
        XCTAssertEqual(urls.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[0].path))
        let (w, h) = try pixelSize(urls[0])
        XCTAssertEqual(w, 32)
        XCTAssertEqual(h, 24)

        let raw = try await doc.export(to: dir.appendingPathComponent("raw.tif"),
                                       options: ExportOptions(format: .tiffRaw))
        XCTAssertEqual(raw.count, 1)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(raw[0] as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2, "one native page per visible channel")
    }

    @MainActor
    func testExportSeparateWritesPerVisibleChannel() async throws {
        try requireMetal()
        let url = dir.appendingPathComponent("three.lif")
        try SyntheticLIFFile.write([S(name: "T", width: 10, height: 6, channels: 3, depth: 2,
                                      luts: ["Red", "Green", "Blue"])], to: url)
        let doc = try await ViewerState(renderService: RenderService()).open(url: url)
        try doc.setChannel(1, visible: false)
        let urls = try await doc.export(to: dir.appendingPathComponent("sep.jpg"),
                                        options: ExportOptions(format: .jpeg, channels: .separate))
        XCTAssertEqual(urls.map(\.lastPathComponent), ["sep-Red.jpg", "sep-Blue.jpg"])
        for u in urls {
            XCTAssertTrue(FileManager.default.fileExists(atPath: u.path), u.path)
            let (w, h) = try pixelSize(u)
            XCTAssertEqual(w, 10)
            XCTAssertEqual(h, 6)
        }
        let raw = try await doc.export(to: dir.appendingPathComponent("sep.tif"),
                                       options: ExportOptions(format: .tiffRaw, channels: .separate))
        XCTAssertEqual(raw.count, 2)
        XCTAssertTrue(raw.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        doc.setProjection(.max)
        await expectThrows(.outOfRange("raw export of a projection is not supported")) {
            try await doc.export(to: self.dir.appendingPathComponent("proj.tif"),
                                 options: ExportOptions(format: .tiffRaw))
        }
    }

    @MainActor
    func testSidecarNewerVersionIsIgnoredAndNotOverwritten() async throws {
        let url = try twoSeriesFile()
        let future = Data(#"{"version":2,"series":{"0":[{"gamma":3},{"gamma":3}]}}"#.utf8)
        try future.write(to: Sidecar.url(for: url))
        let doc = try await ViewerState(renderService: RenderService()).open(url: url)
        XCTAssertEqual(doc.currentSettings[0].gamma, 1, "a newer schema is not interpreted")
        XCTAssertNotNil(doc.lastSidecarError)
        try doc.setChannel(0, gamma: 2)
        await doc.flushSidecar()
        XCTAssertEqual(try Data(contentsOf: Sidecar.url(for: url)), future, "a newer sidecar is not overwritten")
    }

    @MainActor
    func testFlushAllSidecarsNowWritesImmediately() async throws {
        let url = try twoSeriesFile()
        let state = ViewerState(renderService: RenderService())
        let doc = try await state.open(url: url)
        try doc.setChannel(1, gamma: 3.5)
        state.flushAllSidecarsNow()
        let data = try Data(contentsOf: Sidecar.url(for: url))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let series0 = try XCTUnwrap((json["series"] as? [String: Any])?["0"] as? [[String: Any]])
        XCTAssertEqual((series0[1]["gamma"] as? NSNumber)?.floatValue, 3.5)

        try doc.setChannel(0, gamma: 0.5)
        await state.flushAllSidecars()
        XCTAssertEqual(Sidecar.load(for: url, series: doc.file.series)?[0]?[0].gamma, 0.5)
    }

    @MainActor
    func testExportAtScaleTwoUsesHalfPixelSize() async throws {
        try requireMetal()
        let url = dir.appendingPathComponent("scale.lif")
        try SyntheticLIFFile.write([S(name: "Scale", width: 64, height: 48, channels: 2, depth: 2)], to: url)
        let doc = try await ViewerState(renderService: RenderService()).open(url: url)
        let pixel = doc.seriesInfo.pixelSizeMicrons.x
        let out = try await doc.export(to: dir.appendingPathComponent("s2.png"),
                                       options: ExportOptions(format: .png, scaleBar: true, scale: 2))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(out[0] as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let dpi = try XCTUnwrap(props[kCGImagePropertyDPIWidth] as? Double)
        XCTAssertEqual(dpi, 25400 / (pixel / 2), accuracy: 25400 / (pixel / 2) * 0.01, "resolution of a 2x pixel")

        // The scale bar is drawn for pixelSize / 2: the exported pixels equal that drawing exactly (PNG is lossless).
        let base = try await doc.renderCurrent(scale: 2).image
        let expected = ScaleBar.draw(on: base, pixelSizeMicrons: pixel / 2)
        let wrong = ScaleBar.draw(on: base, pixelSizeMicrons: pixel)
        let written = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(Self.rgba(written), Self.rgba(expected))
        XCTAssertNotEqual(Self.rgba(expected), Self.rgba(wrong), "the test can tell the two pixel sizes apart")
    }

    @MainActor
    func testExportWritingDoesNotBlockRenders() async throws {
        try requireMetal()
        let url = dir.appendingPathComponent("export-big.lif")
        try SyntheticLIFFile.write([S(name: "Big", width: 1024, height: 1024, channels: 3, depth: 2)], to: url)
        let doc = try await ViewerState(renderService: RenderService()).open(url: url)
        let gate = Gate()
        doc.exportWriteHook = { await gate.arriveAndWait() }
        let order = RevisionRecorder()
        let target = dir.appendingPathComponent("big2x.png")
        let export = Task { @MainActor in
            let urls = try await doc.export(to: target,
                                            options: ExportOptions(format: .png, scaleBar: true, scale: 2))
            order.events.append("export")
            return urls
        }
        await gate.waitForArrival()          // the export has composited and is now in its writing phase
        let rendered = try await doc.renderCurrent()
        order.events.append("render")
        XCTAssertEqual(rendered.image.width, 1024)
        await gate.open()
        let urls = try await export.value
        XCTAssertEqual(order.events, ["render", "export"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[0].path))
        XCTAssertEqual(try pixelSize(urls[0]).0, 2048)
    }

    static func rgba(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }

    // MARK: - Cancellation / latest wins

    @MainActor
    func testRequestRenderLatestWins() async throws {
        try requireMetal()
        let url = dir.appendingPathComponent("latest.lif")
        try SyntheticLIFFile.write([S(name: "L", width: 256, height: 256, channels: 3, depth: 8)], to: url)
        let doc = try await ViewerState(renderService: RenderService()).open(url: url)
        let recorder = RevisionRecorder()
        var tasks: [Task<RenderResult?, Never>] = []
        for i in 0..<20 {
            try doc.setZ(i % 8)
            tasks.append(Task { @MainActor in
                let result = await doc.requestRender()
                if let result { recorder.revisions.append(result.revision) }
                return result
            })
            await Task.yield()
        }
        var results: [RenderResult?] = []
        for task in tasks { results.append(await task.value) }
        XCTAssertNotNil(results.last ?? nil, "the latest request is never superseded")
        XCTAssertEqual(recorder.revisions.last, doc.revision)
        XCTAssertEqual(recorder.revisions, recorder.revisions.sorted(), "no result older than one already returned")
        XCTAssertEqual(Set(recorder.revisions).count, recorder.revisions.count)
    }

    @MainActor
    func testCancelledRenderThrowsOrReturnsNil() async throws {
        try requireMetal()
        let doc = try await ViewerState(renderService: RenderService()).open(url: try twoSeriesFile())
        let plain = Task { @MainActor in try await doc.renderCurrent() }
        plain.cancel()
        do {
            _ = try await plain.value
            XCTFail("expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let latest = Task { @MainActor in await doc.requestRender() }
        latest.cancel()
        let result = await latest.value
        XCTAssertNil(result)
        let after = await doc.requestRender()
        XCTAssertEqual(after?.revision, doc.revision, "a later request still renders")
    }

    // MARK: - Texture cache

    func testByteCostLRUEvictsLeastRecentlyUsed() {
        var lru = ByteCostLRU<String, Int>(budget: 10)
        lru.insert(1, cost: 4, for: "a")
        lru.insert(2, cost: 4, for: "b")
        XCTAssertEqual(lru.value(for: "a"), 1)          // a is now most recent
        lru.insert(3, cost: 4, for: "c")                // 12 > 10 → evict b
        XCTAssertEqual(lru.keys, ["a", "c"])
        XCTAssertEqual(lru.totalCost, 8)
        lru.insert(4, cost: 11, for: "huge")            // larger than the budget: not kept
        XCTAssertEqual(lru.keys, ["a", "c"])
        lru.insert(5, cost: 10, for: "big")             // evicts everything else
        XCTAssertEqual(lru.keys, ["big"])
        XCTAssertEqual(lru.totalCost, 10)
    }

    @MainActor
    func testTextureLRUEvictsByBytes() async throws {
        try requireMetal()
        let url = dir.appendingPathComponent("lru.lif")
        try SyntheticLIFFile.write([S(name: "L", width: 16, height: 16, channels: 1, depth: 4)], to: url)
        let service = RenderService(textureBudgetBytes: 600)   // two 256-byte planes fit, three do not
        let doc = try await ViewerState(renderService: service).open(url: url)
        func key(_ z: Int) -> TextureKey { TextureKey(fileURL: url, series: 0, channel: 0, z: z, t: 0) }

        for z in [0, 1, 0, 2] {      // z0 is touched again after z1, so z1 is the least recently used
            try doc.setZ(z)
            _ = try await doc.renderCurrent()
        }
        let keys = await service.cachedTextureKeys()
        let bytes = await service.cachedTextureBytes()
        XCTAssertEqual(keys, [key(0), key(2)])
        XCTAssertEqual(bytes, 512)
        let budget = await service.textureBudgetBytes
        XCTAssertEqual(budget, 600)
        XCTAssertEqual(RenderService.defaultTextureBudgetBytes, 512 * 1024 * 1024)
    }

    // MARK: - Responsiveness

    /// Heavy work (file open, plane reads, GPU upload/render/projection, histograms, image encoding, export
    /// placement) never runs on the main thread: checked structurally through `HeavyWorkProbe`, which is
    /// deterministic. The heartbeat stays only as a coarse guard against gross blocking.
    @MainActor
    func testMainActorNeverBlocks() async throws {
        try requireMetal()
        let url = dir.appendingPathComponent("big.lif")
        try SyntheticLIFFile.write([S(name: "Big", width: 1024, height: 1024, channels: 3, depth: 4)], to: url)
        _ = HeavyWorkProbe.drainMainThreadHits()
        let heartbeat = Heartbeat()
        heartbeat.start()
        let doc = try await ViewerState(renderService: RenderService()).open(url: url)
        for z in 0..<doc.seriesInfo.depth {
            try doc.setZ(z)
            _ = try await doc.renderCurrent()
        }
        _ = try await doc.renderCurrent(scale: 2)
        try await doc.autoContrast(channel: nil, low: 0.1, high: 99.9)         // plane histograms
        _ = try await doc.export(to: dir.appendingPathComponent("big.tif"), options: ExportOptions(format: .tiffRaw))
        doc.setProjection(.max)
        _ = try await doc.renderCurrent()
        try await doc.autoContrast(channel: nil, low: 0.1, high: 99.9)         // projection histograms
        _ = try await doc.export(to: dir.appendingPathComponent("big.png"), options: ExportOptions(format: .png))
        _ = try await doc.export(to: dir.appendingPathComponent("big.jpg"),
                                 options: ExportOptions(format: .jpeg, channels: .separate))
        _ = try await ExportRunner.run(doc, snapshot: doc.exportSnapshot(),          // staging and placement
                                       plan: ExportPlan(folder: dir, names: ["placed"], fileExtension: "png",
                                                        policy: .addNumber, options: ExportOptions(format: .png)))
        // Split view: tile renders (latest wins, every Z), a preview montage and a panel export.
        doc.setProjection(.none)
        doc.viewMode = .split
        doc.splitGrayscale = true
        for z in 0..<doc.seriesInfo.depth {
            try doc.setZ(z)
            let tiles = await doc.requestRender()?.tiles
            XCTAssertEqual(tiles?.count, 4, "three channel tiles and the merge")
        }
        _ = try await doc.renderPreview(maxPixels: 256)
        _ = try await doc.export(to: dir.appendingPathComponent("panel.png"),
                                 options: ExportOptions(format: .png, channels: .panel))
        await heartbeat.stop()
        XCTAssertEqual(HeavyWorkProbe.drainMainThreadHits(), [], "heavy entry points ran on the main thread")
        let failures = MainActorGapCheck.failures(heartbeat.gaps)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "; "))
    }

    /// The checks must catch what they are for: heavy work called on the main thread is recorded, and a
    /// deliberate 300 ms block of the main actor fails the heartbeat guard, while ordinary jitter passes.
    @MainActor
    func testMainActorChecksCatchDeliberateBlocking() async throws {
        let url = dir.appendingPathComponent("small.lif")
        try SyntheticLIFFile.write([S(name: "Small", width: 8, height: 8, channels: 1, depth: 2)], to: url)
        _ = HeavyWorkProbe.drainMainThreadHits()
        let file = try LIFFile(url: url)                            // deliberately on the main thread
        _ = try file.plane(series: 0, channel: 0, z: 1)
        _ = try Histograms.maxProjection(file, series: 0, channel: 0)
        XCTAssertEqual(HeavyWorkProbe.drainMainThreadHits(), ["open", "plane", "histogram", "plane", "plane"])
        let offMain = SendableLIFFile(file: file)
        _ = try await Task.detached { try offMain.file.plane(series: 0, channel: 0, z: 0) }.value
        XCTAssertEqual(HeavyWorkProbe.drainMainThreadHits(), [], "off-main work is not recorded")

        let heartbeat = Heartbeat()
        heartbeat.start()
        try await Task.sleep(nanoseconds: 100_000_000)
        usleep(300_000)   // blocks the main actor
        try await Task.sleep(nanoseconds: 100_000_000)
        await heartbeat.stop()
        let failures = MainActorGapCheck.failures(heartbeat.gaps)
        XCTAssertTrue(failures.contains { $0.contains("blocked") }, "a 300 ms block went unnoticed: \(failures)")

        // Pure cases: start-up and runner jitter (even a 200 ms hiccup or a slow p95) pass; 250 ms or too few
        // ticks fail.
        let calm = [TimeInterval](repeating: 0.006, count: 200)
        XCTAssertEqual(MainActorGapCheck.failures([1.0] + calm + [0.052]), [], "the first gap is start-up")
        XCTAssertEqual(MainActorGapCheck.failures([0.005] + calm + [0.2, 0.1, 0.1]), [])
        XCTAssertEqual(MainActorGapCheck.failures([0.005] + [TimeInterval](repeating: 0.045, count: 50) + calm), [])
        XCTAssertFalse(MainActorGapCheck.failures([0.005] + calm + [0.25]).isEmpty)
        XCTAssertFalse(MainActorGapCheck.failures([0.005, 0.006]).isEmpty, "too few ticks")
    }
}

/// Coarse guard against gross blocking of the main actor, judged from a heartbeat (gaps between 5 ms ticks).
/// Whether heavy work runs on the main thread is checked structurally (`HeavyWorkProbe`); timing on shared CI
/// runners is too noisy for finer rules (a p95 rule failed on idle runners at about 45 ms), so the rules are:
/// - the first gap is ignored (it spans the heartbeat's own start-up);
/// - more than 5 ticks;
/// - no gap of 250 ms or more.
/// Pure, so a meta-test can prove it fails on a deliberate block without failing the suite.
enum MainActorGapCheck {
    static func failures(_ allGaps: [TimeInterval]) -> [String] {
        let gaps = Array(allGaps.dropFirst())
        guard gaps.count > 5 else { return ["heartbeat ticked only \(gaps.count) times"] }
        let maxGap = gaps.max() ?? 0
        return maxGap >= 0.250 ? [String(format: "main actor was blocked for %.1f ms", maxGap * 1000)] : []
    }
}

/// Ticks on the main actor every 5 ms and records every gap between ticks (the first one spans start-up).
@MainActor
private final class Heartbeat {
    private(set) var gaps: [TimeInterval] = []
    private var last: TimeInterval = 0
    private var task: Task<Void, Never>?

    func start() {
        last = ProcessInfo.processInfo.systemUptime
        task = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000)
                self.tick()
            }
        }
    }

    func stop() async {
        task?.cancel()
        await task?.value
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        gaps.append(now - last)
        last = now
    }
}

@MainActor
private final class RevisionRecorder {
    var revisions: [UInt64] = []
    var events: [String] = []
}

/// One-shot rendezvous: `arriveAndWait` signals arrival and suspends until `open`.
private actor Gate {
    private var arrived = false
    private var isOpen = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func arriveAndWait() async {
        arrived = true
        arrivalWaiters.forEach { $0.resume() }
        arrivalWaiters = []
        if isOpen { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func waitForArrival() async {
        if arrived { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func open() {
        isOpen = true
        openWaiters.forEach { $0.resume() }
        openWaiters = []
    }
}
