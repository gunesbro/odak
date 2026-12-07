import XCTest
import AppKit
import LIFKit
import LIFRender
import OdakCore
@testable import OdakUI

/// Pure logic behind the inspector, the export sheet and Settings (Task 9b).
final class InspectorLogicTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("odak-9b-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Gamma

    func testGammaLogMappingAndDetent() {
        XCTAssertEqual(GammaScale.position(for: 0.1), 0, accuracy: 1e-6)
        XCTAssertEqual(GammaScale.position(for: 5), 1, accuracy: 1e-6)
        XCTAssertEqual(GammaScale.neutralPosition, log(10) / log(50), accuracy: 1e-6)
        XCTAssertEqual(GammaScale.gamma(at: 0), 0.1)
        XCTAssertEqual(GammaScale.gamma(at: 1), 5)
        XCTAssertEqual(GammaScale.gamma(at: -3), 0.1, "clamped")
        // Round trip away from the detent.
        for g: Float in [0.2, 0.5, 2, 3.5] {
            XCTAssertEqual(GammaScale.gamma(at: GammaScale.position(for: g)), g, accuracy: 0.011)
        }
        // Detent: within ±0.04 of 1 snaps to exactly 1.
        XCTAssertEqual(GammaScale.snapped(1.04), 1)
        XCTAssertEqual(GammaScale.snapped(0.96), 1)
        XCTAssertEqual(GammaScale.snapped(1.05), 1.05)
        XCTAssertEqual(GammaScale.gamma(at: GammaScale.neutralPosition + 0.005), 1)
        XCTAssertNotEqual(GammaScale.gamma(at: GammaScale.neutralPosition + 0.05), 1)
        XCTAssertEqual(GammaScale.snapped(9), 5)
    }

    // MARK: Keyboard steps

    func testKeyboardSteps() {
        XCTAssertEqual(ValueStep.step(10, by: 1, large: false, in: 0...255), 11)
        XCTAssertEqual(ValueStep.step(10, by: -1, large: true, in: 0...255), 0)
        XCTAssertEqual(ValueStep.step(250, by: 1, large: true, in: 0...255), 255)
        XCTAssertEqual(ValueStep.step(5, by: -1, large: true, in: 0...255), 0)
        XCTAssertEqual(ValueStep.stepGamma(1, by: 1, large: false), 1.01, accuracy: 1e-6)
        XCTAssertEqual(ValueStep.stepGamma(1, by: -1, large: true), 0.9, accuracy: 1e-6)
        XCTAssertEqual(ValueStep.stepGamma(0.12, by: -1, large: true), 0.1, accuracy: 1e-6)
        XCTAssertEqual(ValueStep.stepGamma(4.95, by: 1, large: true), 5, accuracy: 1e-6)
    }

    func testRangeGeometry() {
        XCTAssertEqual(RangeGeometry.x(for: 255, width: 200, maxValue: 255), 200)
        XCTAssertEqual(RangeGeometry.value(atX: 100, width: 200, maxValue: 255), 128)
        // A full-width drag covers the range; with ⌥ a quarter of it.
        XCTAssertEqual(RangeGeometry.dragged(from: 0, translation: 200, width: 200, maxValue: 255, fine: false), 255)
        XCTAssertEqual(RangeGeometry.dragged(from: 0, translation: 200, width: 200, maxValue: 255, fine: true), 64)
        XCTAssertEqual(RangeGeometry.dragged(from: 10, translation: -500, width: 200, maxValue: 255, fine: false), 0)
        XCTAssertEqual(RangeGeometry.nearestHandle(toX: 10, minX: 20, maxX: 150), .min)
        XCTAssertEqual(RangeGeometry.nearestHandle(toX: 140, minX: 20, maxX: 150), .max)
        XCTAssertEqual(RangeGeometry.nearestHandle(toX: 30, minX: 50, maxX: 50), .min)
        XCTAssertEqual(RangeGeometry.nearestHandle(toX: 70, minX: 50, maxX: 50), .max)
        let bars = RangeGeometry.bars([Int](repeating: 1, count: 256), count: 64)
        XCTAssertEqual(bars.count, 64)
        XCTAssertEqual(bars.max(), 1)
        XCTAssertEqual(RangeGeometry.bars([Int](repeating: 0, count: 256), count: 8), [Double](repeating: 0, count: 8))
    }

    // MARK: Drag coalescing

    func testDragCoalescingSendsAtMostOncePerFrame() {
        var c = FrameCoalescer<Int>(interval: 0.016)
        guard case .send(1)? = c.submit(1, now: 0) else { return XCTFail("first value goes out at once") }
        guard case .deferUntil(let t)? = c.submit(2, now: 0.004) else { return XCTFail("held within the frame") }
        XCTAssertEqual(t, 0.016, accuracy: 1e-12)
        XCTAssertNil(c.submit(3, now: 0.008), "replaces the held value; a wake-up is already scheduled")
        XCTAssertEqual(c.pending, 3)
        XCTAssertEqual(c.flush(now: 0.016), 3, "newest wins")
        XCTAssertNil(c.flush(now: 0.017))
        guard case .deferUntil? = c.submit(4, now: 0.020) else { return XCTFail("within a frame of the flush") }
        guard case .send(5)? = c.submit(5, now: 0.040) else { return XCTFail("a frame later it goes out") }
        XCTAssertNil(c.pending, "sending drops what was held")

        // 1 s of 1 kHz input yields about 60 deliveries.
        var d = FrameCoalescer<Int>(interval: 1.0 / 60)
        var sent = 0
        var wake: Double?
        for i in 0..<1000 {
            let now = Double(i) / 1000
            if let w = wake, now >= w { if d.flush(now: now) != nil { sent += 1 }; wake = nil }
            switch d.submit(i, now: now) {
            case .send?: sent += 1
            case .deferUntil(let w)?: wake = w
            case nil: break
            }
        }
        XCTAssertLessThanOrEqual(sent, 61)
        XCTAssertGreaterThanOrEqual(sent, 55)
    }

    @MainActor
    func testThrottledSenderWithInjectedClock() async throws {
        var now = 0.0
        var delivered: [Int] = []
        let sender = ThrottledSender<Int>(interval: 0.05, clock: { now }) { delivered.append($0) }
        sender.submit(1)
        now = 0.01
        sender.submit(2)
        sender.submit(3)
        XCTAssertEqual(delivered, [1])
        sender.end()
        XCTAssertEqual(delivered, [1, 3], "end delivers the held value at once")
        now = 0.02
        sender.submit(4)
        XCTAssertEqual(delivered, [1, 3, 4], "after end a new drag starts fresh")
    }

    // MARK: Solo / composite

    func testSoloAndCompositeRestoreTheVisibility() {
        let start = [true, false, true]
        let solo = ChannelIsolation.solo(2, current: start, state: nil)
        XCTAssertEqual(solo.visibility, [false, false, true])
        let other = ChannelIsolation.solo(0, current: solo.visibility, state: solo.state)
        XCTAssertEqual(other.visibility, [true, false, false])
        XCTAssertEqual(other.state?.saved, start, "keeps the visibility from before the first solo")
        let back = ChannelIsolation.solo(0, current: other.visibility, state: other.state)
        XCTAssertEqual(back.visibility, start)
        XCTAssertNil(back.state)

        let off = ChannelIsolation.setComposite(false, current: start, state: nil)
        XCTAssertEqual(off.visibility, [true, false, false], "the first visible channel alone")
        let on = ChannelIsolation.setComposite(true, current: off.visibility, state: off.state)
        XCTAssertEqual(on.visibility, start)
        XCTAssertEqual(ChannelIsolation.hideOthers(1, current: start), [false, true, false])
    }

    // MARK: Destination menu

    func testDestinationMenuKeepsThreeRecentFoldersWithoutDuplicates() {
        var menu = DestinationMenuModel()
        menu.note("/Users/lab/A")
        menu.note("/Users/lab/B")
        menu.note("/Users/lab/C/")
        menu.note("/Users/lab/A")            // moves to the top, no duplicate
        XCTAssertEqual(menu.recent, ["/Users/lab/A", "/Users/lab/C", "/Users/lab/B"])
        menu.note("/Users/lab/D")
        XCTAssertEqual(menu.recent, ["/Users/lab/D", "/Users/lab/A", "/Users/lab/C"], "at most three")

        // Order: default folder, same folder, recents, (Choose… is the view's).
        let items = menu.items(selection: .folder("/Users/lab/A"), defaultFolder: "/Users/lab/Pictures/Odak Exports")
        XCTAssertEqual(items.map(\.destination), [.defaultFolder, .sameFolder, .folder("/Users/lab/D"),
                                                  .folder("/Users/lab/A"), .folder("/Users/lab/C")])
        XCTAssertEqual(items.filter(\.isChecked).map(\.destination), [.folder("/Users/lab/A")])
        XCTAssertEqual(items.filter(\.isRecent).count, 3)
        // A chosen folder that is not recent is still listed and checked.
        let other = menu.items(selection: .folder("/Volumes/data"), defaultFolder: "/x")
        XCTAssertEqual(other.filter(\.isChecked).map(\.destination), [.folder("/Volumes/data")])
        XCTAssertEqual(DestinationMenuModel(recent: ["/a", "/b", "/a", "/c", "/d"]).recent, ["/a", "/b", "/c"])
    }

    func testDestinationMenuNeverListsTheDefaultFolderAsARecent() {
        let menu = DestinationMenuModel(recent: ["/Users/lab/D", "/Users/lab/Exports/", "/Users/lab/C"])
        let items = menu.items(selection: .defaultFolder, defaultFolder: "/Users/lab/Exports")
        XCTAssertEqual(items.map(\.destination), [.defaultFolder, .sameFolder, .folder("/Users/lab/D"),
                                                  .folder("/Users/lab/C")])
        XCTAssertEqual(items.filter(\.isChecked).map(\.destination), [.defaultFolder])
        // Choosing the default folder's path selects the default entry; nothing is added.
        let chosen = menu.items(selection: .folder("/Users/lab/Exports/"), defaultFolder: "/Users/lab/Exports")
        XCTAssertEqual(chosen, items)
        XCTAssertEqual(DestinationMenuModel.canonical(.folder("/Users/lab/Exports/"), defaultFolder: "/Users/lab/Exports"),
                       .defaultFolder)
        XCTAssertEqual(DestinationMenuModel.canonical(.folder("/Users/lab/C/"), defaultFolder: "/Users/lab/Exports"),
                       .folder("/Users/lab/C"))
        XCTAssertEqual(menu.items(selection: .sameFolder, defaultFolder: "/x").filter(\.isChecked).map(\.destination),
                       [.sameFolder])
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "odak-9c-\(UUID().uuidString)"
        return (try XCTUnwrap(UserDefaults(suiteName: suite)), suite)
    }

    func testExportSettingsStorePersistsAndDecodesTolerantly() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fallback = dir.appendingPathComponent("Odak Exports")
        let store = ExportSettingsStore(defaults: defaults, fallbackFolder: fallback)
        XCTAssertNil(store.lastPreferences)
        XCTAssertEqual(store.lastDestination, .defaultFolder)
        XCTAssertEqual(store.defaultPreferences, ExportPreferences())
        XCTAssertNil(store.defaultFolderPath)
        XCTAssertEqual(store.defaultFolder, fallback)
        XCTAssertTrue(store.defaultFolderIsFallback)
        XCTAssertEqual(ExportSettingsStore.picturesFallback.lastPathComponent, "Odak Exports")
        XCTAssertEqual(ExportSettingsStore.picturesFallback.deletingLastPathComponent().lastPathComponent, "Pictures")

        // Defaults and last used are stored apart.
        var defaultsPrefs = ExportPreferences()
        defaultsPrefs.format = .png
        defaultsPrefs.embedMetadata = false
        store.defaultPreferences = defaultsPrefs
        var prefs = ExportPreferences()
        prefs.format = .tiff
        prefs.separateChannels = true
        prefs.template = NamingTemplate(pattern: "{series}_{channel}")
        store.saveLastUsed(prefs)
        store.lastDestination = .folder("/tmp/x")
        XCTAssertEqual(store.lastPreferences, prefs)
        XCTAssertEqual(store.defaultPreferences, defaultsPrefs)
        XCTAssertEqual(store.lastDestination, .folder("/tmp/x"))
        XCTAssertEqual(prefs.options.format, .tiff8)
        XCTAssertEqual(prefs.options.channels, .separate)
        XCTAssertTrue(prefs.options.embedMetadata)
        XCTAssertFalse(defaultsPrefs.options.embedMetadata)

        store.defaultFolderPath = "/Volumes/lab/exports/"
        XCTAssertEqual(store.defaultFolderPath, "/Volumes/lab/exports")
        XCTAssertEqual(store.folderURL(.defaultFolder, lifURL: nil).path, "/Volumes/lab/exports")
        XCTAssertEqual(store.folderURL(.sameFolder, lifURL: URL(fileURLWithPath: "/data/a.lif")).path, "/data")
        XCTAssertEqual(store.folderURL(.sameFolder, lifURL: nil).path, "/Volumes/lab/exports")
        store.defaultFolderPath = nil
        XCTAssertEqual(store.defaultFolder, fallback)

        // 9b-era JSON without embedMetadata, and invalid fields, keep the defaults.
        defaults.set(Data(#"{"format":"tiff","scale":7,"kind":"nope"}"#.utf8), forKey: ExportSettingsStore.lastUsedKey)
        let partial = try XCTUnwrap(store.lastPreferences)
        XCTAssertEqual(partial.format, .tiff)
        XCTAssertEqual(partial.scale, 1, "invalid scale keeps the default")
        XCTAssertEqual(partial.kind, .rendered)
        XCTAssertTrue(partial.embedMetadata)
        var raw = ExportPreferences()
        raw.kind = .raw
        XCTAssertEqual(raw.options.format, .tiffRaw)
        XCTAssertFalse(raw.options.scaleBar)
        XCTAssertEqual(raw.fileExtension, "tif")
    }

    func testMigrationSeedsTheDefaultFolderOnceAndDropsTheDesktop() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fallback = dir.appendingPathComponent("Odak Exports")
        func legacy(_ json: String) { defaults.set(Data(json.utf8), forKey: ExportSettingsStore.legacyDestinationKey) }

        // A chosen folder becomes the default folder and the last destination (as the default).
        legacy(#"{"folder":{"_0":"/Users/lab/Figures/"}}"#)
        defaults.set(Data(#"{"format":"png"}"#.utf8), forKey: ExportSettingsStore.legacyPreferencesKey)
        var store = ExportSettingsStore(defaults: defaults, fallbackFolder: fallback)
        XCTAssertEqual(store.defaultFolderPath, "/Users/lab/Figures")
        XCTAssertEqual(store.lastDestination, .defaultFolder)
        XCTAssertEqual(store.lastPreferences?.format, .png, "the 9b choices become the last used")
        XCTAssertEqual(store.defaultPreferences, ExportPreferences(), "not the defaults")
        XCTAssertNil(defaults.object(forKey: ExportSettingsStore.legacyDestinationKey))
        XCTAssertNil(defaults.object(forKey: ExportSettingsStore.legacyPreferencesKey))

        // Once: a later change in Settings is not overwritten by a second store.
        store.defaultFolderPath = "/Users/lab/Other"
        store = ExportSettingsStore(defaults: defaults, fallbackFolder: fallback)
        XCTAssertEqual(store.defaultFolderPath, "/Users/lab/Other")

        // A legacy folder never replaces a default folder already set.
        legacy(#"{"folder":{"_0":"/Users/lab/Old"}}"#)
        store = ExportSettingsStore(defaults: defaults, fallbackFolder: fallback)
        XCTAssertEqual(store.defaultFolderPath, "/Users/lab/Other")

        // The Desktop seeds nothing; Same folder stays the last destination.
        let (fresh, freshSuite) = try makeDefaults()
        defer { fresh.removePersistentDomain(forName: freshSuite) }
        fresh.set(Data(#"{"desktop":{}}"#.utf8), forKey: ExportSettingsStore.legacyDestinationKey)
        let desktop = ExportSettingsStore(defaults: fresh, fallbackFolder: fallback)
        XCTAssertNil(desktop.defaultFolderPath)
        XCTAssertEqual(desktop.lastDestination, .defaultFolder)
        XCTAssertNil(fresh.object(forKey: ExportSettingsStore.legacyDestinationKey))
        fresh.set(Data(#"{"sameFolder":{}}"#.utf8), forKey: ExportSettingsStore.legacyDestinationKey)
        fresh.removeObject(forKey: ExportSettingsStore.lastDestinationKey)
        let same = ExportSettingsStore(defaults: fresh, fallbackFolder: fallback)
        XCTAssertNil(same.defaultFolderPath)
        XCTAssertEqual(same.lastDestination, .sameFolder)
    }

    func testPresetsBuildOnTheDefaults() {
        var defaults = ExportPreferences()
        defaults.quality = 0.8
        defaults.template = NamingTemplate(pattern: "{series}")
        defaults.conflict = .replace
        defaults.embedMetadata = false
        defaults.separateChannels = true
        defaults.scaleBar = false
        let jpeg = ExportPreset.jpeg1x.apply(to: defaults)
        XCTAssertEqual(jpeg.options.format, .jpeg)
        XCTAssertEqual(jpeg.scale, 1)
        XCTAssertTrue(jpeg.scaleBar)
        XCTAssertFalse(jpeg.separateChannels)
        XCTAssertEqual(jpeg.quality, 0.8)
        XCTAssertEqual(jpeg.template, defaults.template)
        XCTAssertEqual(jpeg.conflict, .replace)
        XCTAssertFalse(jpeg.options.embedMetadata)
        let png = ExportPreset.png2x.apply(to: defaults)
        XCTAssertEqual(png.options.format, .png)
        XCTAssertEqual(png.options.scale, 2)
        XCTAssertTrue(png.options.scaleBar)
        let raw = ExportPreset.rawTIFF.apply(to: defaults)
        XCTAssertEqual(raw.options.format, .tiffRaw)
        XCTAssertEqual(raw.options.channels, .composite)
        XCTAssertFalse(raw.options.embedMetadata)
    }

    func testSettingsExampleName() {
        var prefs = ExportPreferences()
        prefs.template = NamingTemplate(pattern: "{series}_{mode}")
        XCTAssertEqual(ExportSettingsTab.example(prefs), "rfp gfp lc3_MIP.jpg")
        prefs.format = .png
        prefs.separateChannels = true
        XCTAssertEqual(ExportSettingsTab.example(prefs), "rfp gfp lc3_MIP_Ch1.png")
    }

    // MARK: Export placement

    func testExportNamesAndPlacementFollowTemplateAndPolicy() throws {
        let date = Date(timeIntervalSince1970: 1_796_000_000)
        let names = ExportPlacement.names(template: NamingTemplate(pattern: "{series}_{mode}"), series: "rfp gfp lc3",
                                          channels: ["Ch1", "Ch3"], separate: true, mode: "MIP", date: date,
                                          fileExtension: "jpg")
        XCTAssertEqual(names, ["rfp gfp lc3_MIP_Ch1", "rfp gfp lc3_MIP_Ch3"], "without {channel}, every file gets it")
        XCTAssertEqual(ExportPlacement.names(template: NamingTemplate(pattern: "{series}_{channel}"), series: "s",
                                             channels: ["Ch1", "Ch2"], separate: true, mode: "", date: date,
                                             fileExtension: "jpg"),
                       ["s_Ch1", "s_Ch2"])
        XCTAssertEqual(ExportPlacement.names(template: NamingTemplate(), series: "s", channels: ["Ch1"], separate: false,
                                             mode: "z3", date: date, fileExtension: "jpg"), ["s_z3"])

        let staging = dir.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        func produce(_ n: Int) throws -> [URL] {
            try (0..<n).map { i in
                let url = staging.appendingPathComponent("p\(i)-\(UUID().uuidString).jpg")
                try Data([UInt8(i)]).write(to: url)
                return url
            }
        }
        let first = try ExportPlacement.place(try produce(1), names: ["a"], fileExtension: "jpg", in: dir, policy: .addNumber)
        XCTAssertEqual(first.written.map(\.lastPathComponent), ["a.jpg"])
        let second = try ExportPlacement.place(try produce(1), names: ["a"], fileExtension: "jpg", in: dir, policy: .addNumber)
        XCTAssertEqual(second.written.map(\.lastPathComponent), ["a 2.jpg"])
        let skipped = try ExportPlacement.place(try produce(1), names: ["a"], fileExtension: "jpg", in: dir, policy: .skip)
        XCTAssertEqual(skipped, ExportOutcome(written: [], skipped: 1))
        let replaced = try ExportPlacement.place(try produce(2), names: ["a", "b"], fileExtension: "jpg", in: dir,
                                                 policy: .replace)
        XCTAssertEqual(replaced.written.map(\.lastPathComponent), ["a.jpg", "b.jpg"])
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("b.jpg")), Data([1]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [], "staging emptied")
    }

    func testExportToastWording() {
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        let u = URL(fileURLWithPath: "/tmp/a.jpg")
        XCTAssertEqual(WindowModel.exportMessage(ExportOutcome(written: [u], skipped: 0), l10n: en), "Exported 1 file")
        XCTAssertEqual(WindowModel.exportMessage(ExportOutcome(written: [u, u, u], skipped: 1), l10n: en),
                       "Exported 3 files · 1 skipped")
        XCTAssertEqual(WindowModel.exportMessage(ExportOutcome(written: [], skipped: 2), l10n: en),
                       "Skipped 2 files that already exist")
        XCTAssertEqual(WindowModel.exportMessage(ExportOutcome(written: [], skipped: 1), l10n: en),
                       "Skipped 1 file that already exists")
        XCTAssertEqual(WindowModel.exportMessage(ExportOutcome(written: [], skipped: 1), l10n: tr),
                       "Zaten var olan 1 dosya atlandı")
        XCTAssertEqual(WindowModel.exportMessage(ExportOutcome(written: [u, u], skipped: 0), l10n: tr),
                       "2 dosya dışa aktarıldı")
    }

    func testExportErrorsNameTheFolderProblem() {
        XCTAssertEqual(UserFacingError(exportError: CocoaError(.fileWriteNoPermission)), .cannotWriteFolder)
        XCTAssertEqual(UserFacingError(exportError: CocoaError(.fileWriteOutOfSpace)), .diskFull)
        XCTAssertEqual(UserFacingError(exportError: LIFRenderError.exportFailed("x")), .saveFailed)
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        for kind in [UserFacingError.cannotWriteFolder, .diskFull] {
            XCTAssertNotEqual(kind.message(en), kind.message(tr))
        }
    }

    // MARK: Info tab

    private func richSeries() -> LIFSeries {
        let channel = { (i: Int) in
            LIFChannel(index: i, bitDepth: 8, bytesPerSample: 1, bytesInc: 0, tag: 0, lutName: "Green", defaultLUT: .green)
        }
        return LIFSeries(id: 0, name: "rfp gfp lc3", path: [], memoryBlockName: "MemBlock_1", memorySize: 0,
                         width: 1024, height: 1024, depth: 5, frames: 1, tiles: 1,
                         channels: [channel(0), channel(1), channel(2)], dimensions: [],
                         pixelSizeMicrons: PixelSize(x: 0.142, y: 0.142), zStepMicrons: -3.65,
                         metadata: LIFMetadata(objective: "HC PL APO CS2 40x/1.30 OIL", magnification: 40,
                                               numericalAperture: 1.3, zoom: 2, pinholeAiry: 1,
                                               lasers: ["Diode 405", "Argon"], systemType: "TCS SP8"))
    }

    func testInfoGroupsShowFileValuesAndDashesForMissing() {
        let en = L10n(code: "en")
        let facts = InfoModel.FileFacts(fileName: "x.lif", bytes: 192_000_000, seriesIndex: 0, seriesCount: 29)
        let groups = InfoModel.groups(richSeries(), file: facts, l10n: en)
        XCTAssertEqual(groups.map(\.title), ["Image", "Objective", "Acquisition", "File"])
        func value(_ g: Int, _ label: String) -> String? { groups[g].rows.first { $0.label == label }?.value }
        XCTAssertEqual(value(0, "Dimensions"), "1024 × 1024 px")
        XCTAssertEqual(value(0, "Pixel size"), "0.142 µm")
        XCTAssertEqual(value(0, "Z step"), "3.65 µm")
        XCTAssertEqual(value(0, "Field of view"), "145.4 × 145.4 × 14.6 µm")
        XCTAssertEqual(value(1, "Magnification"), "40×")
        XCTAssertEqual(value(1, "Numerical aperture"), "1.30")
        XCTAssertEqual(value(1, "Immersion"), "Oil")
        XCTAssertEqual(value(2, "Stand"), InfoModel.missing, "no stand in the file: a dash, not a guess")
        XCTAssertEqual(value(2, "Date"), InfoModel.missing)
        XCTAssertEqual(value(3, "Series"), "29 · this is 1 of 29")
        XCTAssertEqual(InfoModel.groups(richSeries(), file: facts, l10n: L10n(code: "tr"))[0].rows[4].value, "0,142 µm")
        XCTAssertNil(InfoModel.immersion(objectiveName: "HC PL APO 20x/0.75 CS2"))
        XCTAssertEqual(InfoModel.immersion(objectiveName: "HC PL APO 63x/1.20 W CORR"), "Water")
        // The explicit attribute wins over the name; unknown media are shown as written.
        XCTAssertEqual(InfoModel.immersion(LIFMetadata(objective: "HC PL APO 63x/1.20 W CORR", immersion: "OIL")), "Oil")
        XCTAssertEqual(InfoModel.immersion(LIFMetadata(immersion: "Silicone")), "Silicone")
        XCTAssertEqual(InfoModel.immersion(LIFMetadata(objective: "x 40x/1.30 OIL")), "Oil")
    }

    func testInfoJSONIsValidAndHasObjectiveAndPixelSize() throws {
        let facts = InfoModel.FileFacts(fileName: "x.lif", bytes: nil, seriesIndex: 2, seriesCount: 29)
        let text = InfoModel.json(richSeries(), file: facts)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let objective = try XCTUnwrap(object["objective"] as? [String: Any])
        XCTAssertEqual(objective["name"] as? String, "HC PL APO CS2 40x/1.30 OIL")
        XCTAssertEqual(objective["numericalAperture"] as? Double, 1.3)
        let image = try XCTUnwrap(object["image"] as? [String: Any])
        let pixel = try XCTUnwrap(image["pixelSizeMicrons"] as? [String: Any])
        XCTAssertEqual(pixel["x"] as? Double, 0.142)
        XCTAssertEqual(image["zStepMicrons"] as? Double, 3.65)
        XCTAssertTrue((object["file"] as? [String: Any])?["bytes"] is NSNull, "missing values are null")
        XCTAssertTrue((object["acquisition"] as? [String: Any])?["stand"] is NSNull)
    }

    // MARK: Settings

    func testAgentsSnippetsAndPorts() {
        let snippets = AppSettings.snippets(port: 7500, bridgePath: "/Applications/Odak.app/Contents/MacOS/odak-mcp")
        XCTAssertEqual(snippets.map(\.client), ["Claude Code", "Claude Desktop", "Cursor", "Codex"])
        XCTAssertTrue(snippets[0].text.hasSuffix("http://127.0.0.1:7500/mcp"))
        XCTAssertTrue(snippets[1].text.contains("odak-mcp"))
        XCTAssertTrue(snippets[1].text.contains(#""args": ["--port", "7500"]"#))
        XCTAssertTrue(snippets[2].text.contains("http://127.0.0.1:7500/mcp"))
        XCTAssertTrue(snippets[3].text.hasPrefix("[mcp_servers.odak]"))
        XCTAssertEqual(AppSettings.endpoint(port: 7500), "http://127.0.0.1:7500/mcp")
        XCTAssertTrue(AppSettings.isValidPort(7421))
        XCTAssertFalse(AppSettings.isValidPort(80))
        XCTAssertFalse(AppSettings.isValidPort(70000))
        XCTAssertEqual(AppSettings.defaultGPUBudgetMB, 512)
        XCTAssertEqual(AppSettings.mcpPort(80), 7421, "an invalid stored port reads as the default")
        XCTAssertEqual(AppSettings.mcpPort(8123), 8123)
    }

    @MainActor
    func testAgentsStatusTextAndFooterTooltip() {
        let en = L10n(code: "en"), tr = L10n(code: "tr")
        XCTAssertEqual(AgentsSettings.statusText(.running(port: 7421), clients: 1, l10n: en), "Running · 1 connection")
        XCTAssertEqual(AgentsSettings.statusText(.running(port: 7421), clients: 3, l10n: en), "Running · 3 connections")
        XCTAssertEqual(AgentsSettings.statusText(.disabled, clients: 0, l10n: en), "Not running")
        XCTAssertEqual(AgentsSettings.statusText(.running(port: 7421), clients: 1, l10n: tr), "Çalışıyor · 1 bağlantı")
        XCTAssertEqual(MCPStatusView.help(.on(port: 7421, clients: 1), l10n: en),
                       "MCP server · http://127.0.0.1:7421/mcp · 1 connection")
        XCTAssertEqual(MCPStatusView.help(.on(port: 7421, clients: 2), l10n: en),
                       "MCP server · http://127.0.0.1:7421/mcp · 2 connections")
        XCTAssertEqual(MCPStatusView.help(.on(port: 7421, clients: 1), l10n: tr),
                       "MCP sunucusu · http://127.0.0.1:7421/mcp · 1 bağlantı")
        XCTAssertEqual(MCPStatusView.failureText(.portInUse(port: 7421), l10n: en),
                       MCPController.sentence(for: .portInUse(port: 7421)), "the English UI text is the controller's sentence")
        XCTAssertEqual(MCPStatusView.failureText(.stoppedUnexpectedly, l10n: en),
                       MCPController.sentence(for: .stoppedUnexpectedly))
        XCTAssertEqual(MCPStatusView.failureText(.other("x"), l10n: en), MCPController.sentence(for: .other("x")))
        XCTAssertNotEqual(MCPStatusView.failureText(.portInUse(port: 7421), l10n: tr),
                          MCPController.sentence(for: .portInUse(port: 7421)))

        // Only valid ports are stored; the same port is no change; an invalid one is rejected (field reverts).
        XCTAssertEqual(AgentsSettings.portCommit(8123, stored: 7421), .apply(8123))
        XCTAssertEqual(AgentsSettings.portCommit(7421, stored: 7421), .unchanged)
        XCTAssertEqual(AgentsSettings.portCommit(80, stored: 7421), .reject)
        XCTAssertEqual(AgentsSettings.portCommit(70000, stored: 7421), .reject)

        let controller = MCPController(defaults: UserDefaults(suiteName: "odak-12-\(UUID().uuidString)")!, version: "t")
        XCTAssertEqual(MCPStatus(controller), .off)
    }

    // MARK: Fix round 1

    func testFileNamesFitIn255Bytes() {
        let date = Date(timeIntervalSince1970: 1_796_000_000)
        let long = String(repeating: "ğ", count: 300)    // 2 bytes each in UTF-8
        let names = ExportPlacement.names(template: NamingTemplate(pattern: "{series}_{mode}"), series: long,
                                          channels: ["Ch1", "Ch2"], separate: true, mode: "z03", date: date,
                                          fileExtension: "tif")
        for name in names {
            XCTAssertLessThanOrEqual((name + ".tif").utf8.count, 255)
            XCTAssertTrue(name.hasPrefix("ğğğ"), "the series is shortened")
        }
        XCTAssertTrue(names[0].hasSuffix("_z03_Ch1"), "the suffix is kept")
        XCTAssertTrue(names[1].hasSuffix("_z03_Ch2"))
        XCTAssertNotEqual(names[0], names[1])
        let literal = NamingTemplate(pattern: String(repeating: "x", count: 400))
        let one = ExportPlacement.names(template: literal, series: "s", channels: [], separate: false, mode: "",
                                        date: date, fileExtension: "jpg")
        XCTAssertEqual((one[0] + ".jpg").utf8.count, 255)
    }

    @MainActor
    private func openDocument(depth: Int = 5) async throws -> OpenDocument {
        let url = dir.appendingPathComponent("doc-\(UUID().uuidString).lif")
        try SyntheticLIFFile.write([SyntheticLIFFile.Series(name: "A", width: 16, height: 12, channels: 2, depth: depth)],
                                   to: url)
        return try await ViewerState(renderService: RenderService()).open(url: url)
    }

    @MainActor
    func testBlockedExportsAreRefusedBeforeAnyFileWork() async throws {
        let suite = "odak-9b-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = ExportController(store: ExportSettingsStore(defaults: defaults))
        let doc = try await openDocument()
        let out = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        var raw = ExportPreferences()
        raw.kind = .raw
        doc.setProjection(.max)
        let refused = await controller.export(doc, preferences: raw, destination: .folder(out.path))
        XCTAssertNil(refused)
        XCTAssertEqual(controller.failure, .rawNeedsSlice)
        doc.setProjection(.none)
        try doc.setChannel(0, visible: false)
        try doc.setChannel(1, visible: false)
        let hidden = await controller.export(doc, preferences: ExportPreferences(), destination: .folder(out.path))
        XCTAssertNil(hidden)
        XCTAssertEqual(controller.failure, .noVisibleChannels)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [], "no staging folder")
        XCTAssertNil(controller.store.lastPreferences, "nothing remembered")
        XCTAssertNil(defaults.object(forKey: ExportSettingsStore.lastDestinationKey))
    }

    @MainActor
    func testRawExportNamesComeFromTheSnapshotAndAMissingFolderIsNotRecreated() async throws {
        let suite = "odak-9b-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ExportSettingsStore(defaults: defaults, fallbackFolder: dir.appendingPathComponent("Odak Exports"))
        let controller = ExportController(store: store)
        let doc = try await openDocument()
        let out = dir.appendingPathComponent("raw")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var raw = ExportPreferences()
        raw.kind = .raw
        raw.separateChannels = true
        let task = Task { await controller.export(doc, preferences: raw, destination: .folder(out.path)) }
        await Task.yield()   // the export starts and freezes the view (z = 2) before its first suspension
        try doc.setZ(4)   // changes after the call must not leak into the names or the content
        let result = await task.value
        let outcome = try XCTUnwrap(result)
        XCTAssertEqual(outcome.written.map(\.lastPathComponent).sorted(), ["A_z3_Ch1.tif", "A_z3_Ch2.tif"])
        XCTAssertEqual(store.menu.recent, [DestinationMenuModel.resolved(out.path)])

        let gone = dir.appendingPathComponent("gone")
        var menu = store.menu
        menu.note(gone.path)
        store.menu = menu
        store.lastDestination = .folder(gone.path)
        let failed = await controller.export(doc, preferences: raw, destination: .folder(gone.path))
        XCTAssertNil(failed)
        XCTAssertEqual(controller.failure, .cannotWriteFolder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path), "not re-created")
        XCTAssertFalse(store.menu.recent.contains(DestinationMenuModel.normalize(gone.path)), "dropped from recents")
        XCTAssertEqual(store.lastDestination, .defaultFolder)
        XCTAssertNil(store.defaultFolderPath, "the default folder is never changed by an export")
    }

    func testNormalizeIsLexical() {
        typealias M = DestinationMenuModel
        XCTAssertEqual(M.normalize("/Users/lab/A/"), "/Users/lab/A")
        XCTAssertEqual(M.normalize("/Users//lab/./B/../A"), "/Users/lab/A")
        XCTAssertEqual(M.normalize("/../x"), "/x")
        XCTAssertEqual(M.normalize("/"), "/")
        XCTAssertEqual(M.normalize("~/Pictures"), NSHomeDirectory() + "/Pictures")
        // No file system: /private/var stays as written (resolution happens off the main actor).
        XCTAssertEqual(M.normalize("/private/var/x"), "/private/var/x")
        XCTAssertEqual(M.normalize("/var/x"), "/var/x")
        XCTAssertEqual(M.normalize("/Volumes/Not Mounted/exports/"), "/Volumes/Not Mounted/exports")
    }

    @MainActor
    func testPrivateVarAndVarAreOneRecentFolder() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ExportSettingsStore(defaults: defaults, fallbackFolder: dir.appendingPathComponent("Odak Exports"))
        let controller = ExportController(store: store)
        let doc = try await openDocument()
        let out = dir.appendingPathComponent("aliased")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let path = out.path
        let alias: String
        if path.hasPrefix("/private/var/") {
            alias = String(path.dropFirst("/private".count))
        } else if path.hasPrefix("/var/") {
            alias = "/private" + path
        } else {
            throw XCTSkip("temporary folder is not under /var: \(path)")
        }
        var raw = ExportPreferences()
        raw.kind = .raw
        let viaPath = await controller.export(doc, preferences: raw, destination: .folder(path))
        XCTAssertNotNil(viaPath)
        let viaAlias = await controller.export(doc, preferences: raw, destination: .folder(alias + "/"))
        XCTAssertNotNil(viaAlias)
        XCTAssertEqual(store.menu.recent.count, 1, "one folder, one entry: \(store.menu.recent)")
        XCTAssertEqual(store.menu.recent, [DestinationMenuModel.resolved(path)])
        XCTAssertEqual(DestinationMenuModel.resolved(alias), DestinationMenuModel.resolved(path))

        // The default folder spelled the other way is still the default folder: no recent slot.
        store.defaultFolderPath = alias
        let viaDefault = await controller.export(doc, preferences: raw, destination: .folder(path))
        XCTAssertNotNil(viaDefault)
        XCTAssertEqual(store.lastDestination, .defaultFolder)
        XCTAssertEqual(store.menu.recent.count, 1)
    }

    func testPresetsReadTheDefaultsAtClickTime() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ExportSettingsStore(defaults: defaults, fallbackFolder: dir.appendingPathComponent("Odak Exports"))
        XCTAssertTrue(ExportTab.presetPreferences(.jpeg1x, store: store).embedMetadata)
        // Settings ▸ Export changes while the inspector is open: the next click sees it.
        var changed = store.defaultPreferences
        changed.embedMetadata = false
        changed.quality = 0.7
        changed.template = NamingTemplate(pattern: "{series}")
        store.defaultPreferences = changed
        for preset in ExportPreset.allCases {
            let prefs = ExportTab.presetPreferences(preset, store: store)
            XCTAssertFalse(prefs.embedMetadata, "\(preset)")
            XCTAssertFalse(prefs.options.embedMetadata, "\(preset)")
            XCTAssertEqual(prefs.template.pattern, "{series}", "\(preset)")
            XCTAssertEqual(prefs, preset.apply(to: changed), "\(preset)")
        }
        XCTAssertEqual(ExportTab.presetPreferences(.jpeg1x, store: store).quality, 0.7)
    }

    func testSettingsExportTabTitle() {
        XCTAssertEqual(L10n(code: "en")["Export (Settings tab)"], "Export")
        XCTAssertEqual(L10n(code: "tr")["Export (Settings tab)"], "Dışa Aktarma")
        XCTAssertEqual(L10n(code: "tr")["Raw TIFF · visible channels"], "Ham TIFF · görünür kanallar")
    }

    @MainActor
    func testFirstExportCreatesTheFallbackFolderAndRecentsNeverChangeTheDefault() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let fallback = dir.appendingPathComponent("Pictures/Odak Exports")
        let store = ExportSettingsStore(defaults: defaults, fallbackFolder: fallback)
        let controller = ExportController(store: store)
        let doc = try await openDocument()
        var raw = ExportPreferences()
        raw.kind = .raw
        raw.template = NamingTemplate(pattern: "{series}_{mode}")

        XCTAssertFalse(FileManager.default.fileExists(atPath: fallback.path))
        let firstResult = await controller.export(doc, preferences: raw, destination: .defaultFolder)
        let first = try XCTUnwrap(firstResult)
        XCTAssertEqual(first.written.map { $0.deletingLastPathComponent().standardizedFileURL.path },
                       [fallback.standardizedFileURL.path], "created lazily and written into")
        XCTAssertEqual(store.lastPreferences, raw)
        XCTAssertEqual(store.lastDestination, .defaultFolder)
        XCTAssertEqual(store.menu.recent, [], "the default folder takes no recent slot")

        // Using other folders fills the recents (newest first, at most 3) and never moves the default.
        var used: [String] = []
        for name in ["a", "b", "c", "d"] {
            let folder = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let result = await controller.export(doc, preferences: raw, destination: .folder(folder.path))
            XCTAssertNotNil(result, name)
            used.insert(DestinationMenuModel.resolved(folder.path), at: 0)
        }
        XCTAssertEqual(store.menu.recent, Array(used.prefix(3)))
        XCTAssertNil(store.defaultFolderPath)
        XCTAssertEqual(store.lastDestination, .folder(used[0]))

        // A default folder set in Settings that has gone missing is reported, not re-created or replaced.
        let missing = dir.appendingPathComponent("missing")
        store.defaultFolderPath = missing.path
        let missingResult = await controller.export(doc, preferences: raw, destination: .defaultFolder)
        XCTAssertNil(missingResult)
        XCTAssertEqual(controller.failure, .cannotWriteFolder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertEqual(store.defaultFolderPath, DestinationMenuModel.normalize(missing.path))
    }

    func testMaxProjectionHistogramIsTheHistogramOfThePerPixelMaximum() throws {
        let url = dir.appendingPathComponent("mip.lif")
        try SyntheticLIFFile.write([SyntheticLIFFile.Series(name: "M", width: 20, height: 10, channels: 2, depth: 4)],
                                   to: url)
        let file = try LIFFile(url: url)
        for c in 0..<2 {
            var expected = [Int](repeating: 0, count: 256)
            for y in 0..<10 {
                for x in 0..<20 {
                    let v = (0..<4).map { SyntheticLIFFile.value(c: c, z: $0, x: x, y: y, bits: 8) }.max()!
                    expected[v] += 1
                }
            }
            XCTAssertEqual(try HistogramStore.maxProjectionHistogram(file, series: 0, channel: c), expected)
        }
    }

    @MainActor
    func testHistogramStoreProjectionAndFailures() async throws {
        let url = dir.appendingPathComponent("hist.lif")
        try SyntheticLIFFile.write([
            SyntheticLIFFile.Series(name: "M", width: 20, height: 10, channels: 2, depth: 4),
            SyntheticLIFFile.Series(name: "broken", width: 8, height: 8, channels: 1, depth: 1, missingBlock: true),
        ], to: url)
        let file = try LIFFile(url: url)
        let store = HistogramStore()
        await store.load(file: file, plane: HistogramStore.Plane(series: 0, z: 1, projected: true))
        XCTAssertFalse(store.isComputingProjection)
        let mip = try HistogramStore.maxProjectionHistogram(file, series: 0, channel: 0)
        XCTAssertEqual(store.bins[0], mip, "the projected image's histogram is shown")
        XCTAssertEqual(store.cached(.init(series: 0, channel: 0, z: HistogramStore.projectionZ)), mip)
        XCTAssertNotEqual(store.bins[0], try file.histogram(series: 0, channel: 0, z: 1))

        await store.load(file: file, plane: HistogramStore.Plane(series: 1, z: 0))
        XCTAssertEqual(store.bins[0], [], "a failed histogram shows empty")
        XCTAssertNil(store.cached(.init(series: 1, channel: 0, z: 0)), "and is not cached")
    }

    @MainActor
    func testColourPanelRouteIsDroppedWithItsCardOrDocument() async throws {
        let doc = try await openDocument(depth: 1)
        let bridge = ColourPanelBridge.shared
        let owner = UUID()
        bridge.open(owner: owner, document: doc, initial: .red) { _ in }
        XCTAssertTrue(bridge.isRouted)
        bridge.release(owner: UUID())
        XCTAssertTrue(bridge.isRouted, "another card leaving changes nothing")
        bridge.release(owner: owner)
        XCTAssertFalse(bridge.isRouted)
        bridge.open(owner: owner, document: doc, initial: .red) { _ in }
        bridge.release(document: doc)
        XCTAssertFalse(bridge.isRouted)
        NSColorPanel.shared.orderOut(nil)
    }
}
