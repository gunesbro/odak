# Odak — LIF Viewer for macOS Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A native macOS app that opens Leica `.lif` files, shows any series with per-channel contrast/colour/visibility and Z navigation (incl. max projection), exports JPEG/PNG/TIFF, and exposes all of it to AI agents through an embedded MCP server.

**Architecture:** One SwiftPM package with four library/executable targets: `LIFKit` (format reader, pure Swift, mmap), `LIFRender` (Metal composite + projection + ImageIO export), `LIFMCP` (loopback streamable-HTTP JSON-RPC server implementing MCP), and the `Odak` SwiftUI app that owns a `ViewerState` both the UI and MCP drive. A tiny `odak-mcp` stdio bridge forwards stdio clients to the HTTP port and launches the app. A script wraps the built executable into an ad-hoc-signed `.app`.

**Tech Stack:** Swift 5.10+, SwiftPM, SwiftUI, Metal (+ MetalKit), ImageIO/CoreGraphics, Network.framework (`NWListener`), XCTest. macOS 14+, Apple silicon. No third-party dependencies.

**Spec:** `docs/superpowers/specs/2026-12-06-lif-viewer-design.md`

**Build host:** This must be built on a Mac with Xcode 15+ command-line tools (Metal compiler needs the full Xcode). All commands below run from the repo root on that Mac. The real test file `20261201_sample experiment.lif` (192 MB) is referenced via the env var `LIF_SAMPLE`; tests that need it skip when it is unset.

## Global Constraints

- macOS 14+ only; Apple silicon primary (Intel must compile, untested).
- No App Sandbox; ad hoc code signing (`codesign --sign -`).
- Never modify a `.lif`; sidecar settings go to `<name>.lif.odak.json` next to the file.
- Whole files are never read into memory: mmap only, pages touched on demand.
- Contrast/gamma are applied at render time to raw samples; raw data unchanged.
- MCP server binds `127.0.0.1` only, default port `7421`, configurable; validates `Host`/`Origin`; can be disabled in Settings.
- Default channel display: all visible, LUT from `LUTName` (fallback red/green/blue by index), min 0, max = 2^bits−1, gamma 1.0.
- Export defaults: JPEG quality 90, composite, scale bar on, 1× native resolution; export always renders the full plane regardless of zoom/pan.
- Scale bar: length from 1-2-5 sequence ≈ 1/8 of image width, white with black outline, bottom-right, label in µm.
- Rendered per-channel export defaults to greyscale with a "tinted with LUT" option. Raw TIFF export: native bit depth, no contrast, no scale bar, pixel size in TIFF resolution tags + ImageJ description.
- Performance targets: open 2 GB file < 1 s; Z slider 60 fps at 1024² × 3 ch.
- UI strings via String Catalog `Localizable.xcstrings`, English default + Turkish; Settings ▸ Language picker (System / English / Türkçe). MCP names and error messages stay English.
- Performance & resource discipline (owner request): no work on the main thread that can block > 16 ms — file parsing, histogram, projection, export and MCP handling run on background executors (`Task.detached` / actors) and publish results to `MainActor`; GPU memory bounded (per-chunk uploads, LRU texture caches with a byte cost cap, default 512 MB); CPU caches sized by cost not count; no busy polling, no timers faster than needed; release builds `-O` with whole-module optimisation and `-Osize` evaluated for the app target; no third-party dependencies (binary size); app bundle target < 15 MB; Task 13 measures with Instruments (Time Profiler, Allocations) and records idle CPU ≈ 0 %, RSS after opening a 2 GB file < 400 MB, Z scrub ≥ 55 fps.
- Commit after every task; conventional commit messages.

## Review Focus

1. Series without a Z dimension (single plane): `set_z` to anything but 0 must return an MCP error, never crash; UI hides the Z slider. → test in Task 4 and Task 12.
2. 16-bit and RGB-tagged (`ChannelTag` 1–3) channels: planes must decode with 2 bytes/sample and RGB channels must get red/green/blue LUTs. → test in Task 3 and Task 4.
3. Duplicate / whitespace-padded series names (`"rfp gfp lc3 "`, `"rfp gfp lc3  1"`): series are addressed by index, names are display-only. → test in Task 3 and Task 12.
4. XML elements with `Memory Size="0"` or a memory block missing from the file (LAS X writes empty blocks for folders/settings): must be skipped, not crash, and a series whose block is truncated must be reported as unreadable while the rest open. → test in Task 2 and Task 4.
5. Bad paths over MCP (`open_file` on a non-`.lif`, `export_image` to an unwritable directory): JSON-RPC error with a human message, app keeps running. → test in Task 12.

---

## File structure

```
Package.swift
Sources/
  LIFKit/
    LIFContainer.swift      # binary container: header XML + memory block index
    LIFXMLParser.swift      # XML -> [LIFSeries]
    LIFModels.swift         # LIFSeries, LIFChannel, LIFDimension, LIFMetadata
    LIFFile.swift           # public entry: open, series, plane(), histogram()
    LIFPlane.swift          # view onto mapped bytes (8/16-bit)
    LIFErrors.swift
  LIFRender/
    Shaders.metal           # composite fragment + max-projection compute
    ChannelSettings.swift   # per-channel display settings + LUT presets
    CompositeRenderer.swift # planes -> MTLTexture -> CGImage
    ProjectionCache.swift
    ScaleBar.swift          # 1-2-5 length picker + CG drawing
    ImageExporter.swift     # rendered JPEG/PNG/TIFF + raw TIFF
  LIFMCP/
    JSONRPC.swift           # request/response/error codecs
    HTTPServer.swift        # NWListener loopback server, Host/Origin check
    MCPServer.swift         # initialize/tools/resources dispatch
    MCPTools.swift          # tool schemas + handler protocol (LIFMCPHost)
  Odak/
    OdakApp.swift      # @main, menus, shortcuts, settings scene
    ViewerState.swift       # ObservableObject: documents, series, channels, z
    Sidecar.swift           # persist settings next to .lif
    Views/
      MainWindow.swift      # NavigationSplitView layout
      SeriesList.swift
      ImageCanvas.swift     # MTKView wrapper, zoom/pan, overlays, readout
      ChannelPanel.swift
      ZBar.swift
      MetadataInspector.swift
      ExportSheet.swift
      SettingsView.swift    # MCP port/enable/URL/snippets
    MCPBridge.swift         # ViewerState as LIFMCPHost
  odak-mcp/
    main.swift              # stdio <-> HTTP bridge, launches app
Tests/
  LIFKitTests/  (SyntheticLIF.swift builds test files)
  LIFRenderTests/
  LIFMCPTests/
  OdakTests/
Scripts/
  make-app.sh               # assemble Odak.app, Info.plist, codesign
  gen-large-lif.swift       # synthetic 2 GB file for perf checks
README.md
```

---

### Task 1: Package scaffold

**Files:**
- Create: `Package.swift`, one placeholder source file per target above (empty `enum` per module), `Tests/LIFKitTests/SmokeTests.swift`, `.gitignore`, `README.md` (one paragraph + build commands).

**Interfaces:**
- Produces: targets `LIFKit`, `LIFRender` (depends LIFKit), `LIFMCP` (no deps), executables `Odak` (depends all three) and `odak-mcp`; test targets per library plus `OdakTests`. `platforms: [.macOS(.v14)]`, `swift-tools-version: 5.10`. `LIFRender` declares `resources: [.process("Shaders.metal")]`.

- [ ] **Step 1: Write failing smoke test** `Tests/LIFKitTests/SmokeTests.swift`: `testModuleLinks()` asserts `LIFKit.version == "0.1.0"`.
- [ ] **Step 2: Run** `swift test --filter SmokeTests` → FAIL (no such symbol).
- [ ] **Step 3: Write `Package.swift` and placeholders**, `public enum LIFKit { public static let version = "0.1.0" }`.
- [ ] **Step 4: Run** `swift build && swift test --filter SmokeTests` → both succeed.
- [ ] **Step 5: Commit** `git init && git add -A && git commit -m "chore: scaffold Odak package"`.

---

### Task 2: LIF container parsing

**Files:**
- Create: `Sources/LIFKit/LIFContainer.swift`, `Sources/LIFKit/LIFErrors.swift`
- Test: `Tests/LIFKitTests/SyntheticLIF.swift`, `Tests/LIFKitTests/LIFContainerTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct LIFMemoryBlock: Equatable { public let name: String; public let offset: Int; public let size: Int }
  public struct LIFContainer {
      public let headerXML: String
      public let blocks: [String: LIFMemoryBlock]   // keyed by block name
      public static func parse(_ data: Data) throws -> LIFContainer
  }
  public enum LIFError: Error, Equatable { case notALIF, truncated(at: Int), badBlockHeader(at: Int), missingBlock(String), badXML(String), outOfRange(String) }
  ```
- Test helper: `SyntheticLIF.make(xml: String, blocks: [(name: String, bytes: Data)]) -> Data` writing the exact layout from the spec: `Int32(0x70)`, `Int32(blockLen)`, `0x2a`, `Int32(nChars)`, UTF-16LE XML; then per block `0x70`, `Int32`, `0x2a`, `Int64(size)`, `0x2a`, `Int32(nChars)`, UTF-16LE name, bytes.

- [ ] **Step 1: Write failing tests**
  - `testParsesHeaderAndBlocks`: two blocks ("MemBlock_1" 16 bytes, "MemBlock_2" 0 bytes) → `headerXML` equals input, `blocks["MemBlock_1"]?.size == 16`, `offset` points at first payload byte, zero-size block present with `size == 0`.
  - `testRejectsNonLIF`: `Data("hello".utf8)` → throws `.notALIF`.
  - `testTruncatedBlockReported`: cut synthetic data 5 bytes before end → throws `.truncated(at:)`.
- [ ] **Step 2: Run** `swift test --filter LIFContainerTests` → FAIL.
- [ ] **Step 3: Implement `LIFContainer.parse`** reading little-endian with bounds checks; stop at EOF; payload offsets recorded, payload bytes not copied.
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(lifkit): parse LIF container and memory block index`.

---

### Task 3: XML → series model

**Files:**
- Create: `Sources/LIFKit/LIFModels.swift`, `Sources/LIFKit/LIFXMLParser.swift`
- Test: `Tests/LIFKitTests/LIFXMLParserTests.swift`, fixture `Tests/LIFKitTests/Fixtures/sp8-header-excerpt.xml` (one `Element` subtree copied from the real header: 3 channels, X/Y/Z dims; fixture is data, not Leica code)

**Interfaces:**
- Produces:
  ```swift
  public enum LIFDimensionID: Int { case x = 1, y = 2, z = 3, t = 4, lambda = 5, rotation = 6, xt = 7, tslice = 8, mosaic = 10 }
  public struct LIFDimension: Equatable { public let id: LIFDimensionID; public let count: Int; public let length: Double /* metres, whole axis */; public let bytesInc: Int }
  public struct LIFChannel: Equatable { public let index: Int; public let bitDepth: Int /* 8,12,16 */; public let bytesPerSample: Int; public let bytesInc: Int; public let tag: Int /* 0 grey,1 R,2 G,3 B */; public let lutName: String; public let defaultLUT: LUTPreset }
  public enum LUTPreset: String, CaseIterable, Codable { case red, green, blue, cyan, magenta, yellow, grey }
  public struct LIFMetadata: Equatable, Codable { public var objective: String?; public var magnification: Double?; public var numericalAperture: Double?; public var zoom: Double?; public var pinholeAiry: Double?; public var lasers: [String]; public var systemType: String?; public var microscopeModel: String?; public var acquisitionDate: Date? }
  public struct LIFSeries: Identifiable, Equatable {
      public let id: Int; public let name: String; public let path: [String] /* folder names */
      public let memoryBlockName: String; public let memorySize: Int
      public let width: Int; public let height: Int; public let depth: Int /* Z, ≥1 */; public let frames: Int /* T, ≥1 */; public let tiles: Int
      public let channels: [LIFChannel]; public let dimensions: [LIFDimension]
      public let pixelSizeMicrons: (x: Double, y: Double); public let zStepMicrons: Double?
      public let metadata: LIFMetadata
  }
  public enum LIFXMLParser { public static func series(from xml: String) throws -> [LIFSeries] }
  ```
- Rules: pixel size = `length / (count − 1)` in µm (Leica `Length` spans first-to-last pixel centre); `depth = count` of dim 3 else 1; `defaultLUT` from `lutName` lowercase match, else tag 1/2/3 → red/green/blue, else by channel index red/green/blue/cyan/magenta/yellow/grey cycling; only `Element`s with `Data/Image` become series; traverse `Children/Element` recursively keeping folder path; `id` = order of appearance.

- [ ] **Step 1: Write failing tests**
  - `testParsesRealExcerpt`: fixture → 1 series, `width == 1024`, `height == 1024`, `depth == 5`, `channels.count == 3`, bit depths all 8, `channels.map(\.defaultLUT) == [.blue,.green,.red]`, `pixelSizeMicrons.x ≈ 0.1420` (±0.001), `zStepMicrons ≈ 3.648` (±0.01), `metadata.objective` contains `"40x/1.30"`, `metadata.systemType == "TCS SP8"`.
  - `testSinglePlaneHasDepthOne`: synthetic XML without dim 3 → `depth == 1`, `zStepMicrons == nil`.
  - `testSixteenBitAndRGBTags`: synthetic channels `Resolution="16"` tags 1,2,3 → `bytesPerSample == 2`, LUTs red/green/blue.
  - `testDuplicateNamesGetDistinctIDs`: two elements both named `"rfp gfp lc3 "` → ids 0 and 1, names preserved verbatim.
  - `testNestedCollectionsKeepPath`: element inside `Children` of folder "Day14" → `path == ["Day14"]`.
  - `testSkipsElementsWithoutImage`: folder elements with `Memory Size="0"` produce no series.
- [ ] **Step 2: Run** `swift test --filter LIFXMLParserTests` → FAIL.
- [ ] **Step 3: Implement parser** with `XMLParser` (Foundation, SAX) or `XMLDocument`; builder's choice. Parse `ATLConfocalSettingDefinition` attributes `ObjectiveName, Magnification, NumericalAperture, Zoom, Pinhole`/`PinholeAiry`, `SystemTypeName`, and `LaserName` list for metadata; tolerate absence.
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(lifkit): parse LIF XML into series models`.

---

### Task 4: LIFFile: mmap, plane access, histogram

**Files:**
- Create: `Sources/LIFKit/LIFFile.swift`, `Sources/LIFKit/LIFPlane.swift`
- Test: `Tests/LIFKitTests/LIFFileTests.swift`

**Interfaces:**
- Consumes: Tasks 2–3.
- Produces:
  ```swift
  public final class LIFFile {
      public let url: URL; public let series: [LIFSeries]; public let unreadable: [Int: LIFError]
      public init(url: URL) throws            // mmap (Data(contentsOf:options:.alwaysMapped)), parse header, validate blocks
      public func plane(series: Int, channel: Int, z: Int, t: Int = 0) throws -> LIFPlane
      public func histogram(series: Int, channel: Int, z: Int, t: Int = 0) throws -> [Int] // 256 bins; 16-bit binned by >> (bits-8)
      public func autoContrast(series: Int, channel: Int, z: Int, lowPercentile: Double = 0.1, highPercentile: Double = 99.9) throws -> (min: Int, max: Int)
  }
  public struct LIFPlane { public let width: Int; public let height: Int; public let bytesPerSample: Int; public let bitDepth: Int; public let rowBytes: Int; public let data: Data /* slice of mapped file, no copy */
      public func sample(x: Int, y: Int) -> Int }
  ```
- Offset rule: `blockOffset + channel.bytesInc + z * dimZ.bytesInc + t * dimT.bytesInc`; row stride = `dimY.bytesInc`; a series whose block is missing or smaller than required goes to `unreadable`, not thrown from `init`.

- [ ] **Step 1: Write failing tests** (synthetic file via `SyntheticLIF` + XML from Task 3 tests, 4×3 px, 2 channels, Z=2, 8-bit, deterministic ramp values)
  - `testPlaneSamples`: `plane(series:0, channel:1, z:1).sample(x:3,y:2)` equals the value written there.
  - `testZOutOfRangeThrows`: `z: 2` → `.outOfRange`.
  - `testSinglePlaneSeriesOnlyZ0`: series with depth 1, `z: 1` → `.outOfRange`.
  - `testSixteenBitSample`: 16-bit synthetic → `sample` returns 4095 where written.
  - `testTruncatedBlockMarksSeriesUnreadable`: XML declares 1 MB but block holds 100 bytes → `unreadable[0] != nil`, other series still readable.
  - `testHistogramAndAutoContrast`: plane of values 0…255 → histogram all ones; `autoContrast` → `(min: 0, max: 255)` within ±1.
  - `testOpensRealSampleIfPresent`: skip unless `ProcessInfo.processInfo.environment["LIF_SAMPLE"]`; asserts `series.count == 29`, series 0 `depth == 5`, `unreadable.isEmpty`, and `init` takes < 1.0 s (`measure` or `Date` diff).
- [ ] **Step 2: Run** `swift test --filter LIFFileTests` → FAIL.
- [ ] **Step 3: Implement** `LIFFile`, `LIFPlane` (use `Data.subdata` is a copy — use `data[range]` slice sharing storage, or keep `UnsafeRawBufferPointer` via `withUnsafeBytes` in `sample`; builder's choice but no copies of whole planes).
- [ ] **Step 4: Run** → PASS (incl. `LIF_SAMPLE="/path/20261201_sample experiment.lif" swift test --filter LIFFileTests`).
- [ ] **Step 5: Commit** `feat(lifkit): memory-mapped plane access and histograms`.

---

### Task 5: Metal composite renderer

**Files:**
- Create: `Sources/LIFRender/Shaders.metal`, `Sources/LIFRender/ChannelSettings.swift`, `Sources/LIFRender/CompositeRenderer.swift`
- Test: `Tests/LIFRenderTests/CompositeRendererTests.swift`

**Interfaces:**
- Consumes: `LIFPlane`, `LUTPreset`.
- Produces:
  ```swift
  public struct ChannelSettings: Codable, Equatable { public var visible = true; public var lut: LUTPreset; public var customColor: SIMD3<Float>? = nil; public var min: Int = 0; public var max: Int; public var gamma: Float = 1.0
      public var color: SIMD3<Float> { customColor ?? lut.rgb } }
  extension LUTPreset { public var rgb: SIMD3<Float> } // red(1,0,0) green(0,1,0) blue(0,0,1) cyan(0,1,1) magenta(1,0,1) yellow(1,1,0) grey(1,1,1)
  public final class CompositeRenderer {
      public init(device: MTLDevice = MTLCreateSystemDefaultDevice()!) throws
      public func upload(_ plane: LIFPlane) -> MTLTexture        // r8Unorm or r16Unorm
      public func composite(textures: [MTLTexture], settings: [ChannelSettings], bitDepth: Int, into target: MTLTexture) // rgba8Unorm target, sRGB written
      public func render(textures: [MTLTexture], settings: [ChannelSettings], bitDepth: Int, width: Int, height: Int, scale: Int = 1) -> CGImage
  }
  ```
- Shader maths per channel: `v = clamp((sample − min)/(max − min), 0, 1)`; `v = pow(v, 1/gamma)`; `rgb += v * color` for visible channels; final `clamp(rgb, 0, 1)`. Shader compiled from `Bundle.module` default library.

- [ ] **Step 1: Write failing tests**
  - `testSingleChannelFullScaleIsPureColor`: 2×2 plane all 255, settings red → every pixel `(255,0,0,255)`.
  - `testMinMaxStretch`: value 128, min 128 max 255 → 0; value 255 → 255.
  - `testHiddenChannelContributesNothing`: red visible=false + green 255 → `(0,255,0)`.
  - `testAdditiveClamp`: red 255 + yellow 255 → `(255,255,0)` not overflowed.
  - `testGamma`: value 64/255, gamma 2 → ≈ 128 (±2).
  - `testSixteenBitUsesBitDepthMax`: 16-bit plane value 4095 with bitDepth 12, max 4095 → 255.
  - `testScale2DoublesSize`: `render(... scale: 2)` → `CGImage` 4×4.
- [ ] **Step 2: Run** `swift test --filter CompositeRendererTests` → FAIL.
- [ ] **Step 3: Implement** shaders and renderer (compute kernel writing to the target texture is simplest; fragment+fullscreen quad also fine). CGImage via `getBytes` → `CGDataProvider`, colour space sRGB.
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(render): Metal channel compositing`.

---

### Task 6: Max projection + cache

**Files:**
- Create: `Sources/LIFRender/ProjectionCache.swift`; add kernel `maxProject` to `Shaders.metal`
- Test: `Tests/LIFRenderTests/ProjectionTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public final class ProjectionCache {
      public init(renderer: CompositeRenderer)
      public func maxProjection(file: LIFFile, series: Int, channel: Int, t: Int = 0) throws -> MTLTexture // cached by (file.url, series, channel, t)
      public func invalidate(file: LIFFile)
  }
  ```
- Kernel: reduces N uploaded slice textures (or a texture2d_array) to one per-channel max texture; chunked if N > 64.

- [ ] **Step 1: Write failing tests**
  - `testMaxAcrossZ`: synthetic Z=3 planes with per-pixel values (10, 200, 50) → projected sample 200.
  - `testCacheReturnsSameTexture`: two calls → identical `ObjectIdentifier`.
  - `testProjectionSkipsHiddenChannelsAtCompositeNotAtProjection`: projection computed per channel regardless of visibility (visibility applied in composite).
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(render): max intensity projection with cache`.

---

### Task 7: Scale bar and image export

**Files:**
- Create: `Sources/LIFRender/ScaleBar.swift`, `Sources/LIFRender/ImageExporter.swift`
- Test: `Tests/LIFRenderTests/ScaleBarTests.swift`, `Tests/LIFRenderTests/ImageExporterTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum ScaleBar {
      public static func niceLengthMicrons(imageWidthMicrons: Double) -> Double // 1-2-5 sequence, nearest to width/8
      public static func draw(on image: CGImage, pixelSizeMicrons: Double, lengthMicrons: Double? = nil) -> CGImage
  }
  public enum ExportFormat: String, Codable, CaseIterable { case jpeg, png, tiff8, tiffRaw }
  public struct ExportOptions: Codable, Equatable { public var format: ExportFormat = .jpeg; public var jpegQuality: Double = 0.9; public var scaleBar = true; public var scale = 1; public var channels: ExportChannels = .composite; public var tintSeparateChannels = false }
  public enum ExportChannels: Codable, Equatable { case composite, separate /* one file per visible channel */ }
  public struct ExportDescription: Codable { public var seriesName: String; public var objective: String?; public var pixelSizeMicrons: Double; public var zStepMicrons: Double?; public var channelNames: [String] }
  public enum ImageExporter {
      public static func writeRendered(_ image: CGImage, to url: URL, format: ExportFormat, quality: Double, description: ExportDescription) throws
      public static func writeRawTIFF(planes: [LIFPlane], to url: URL, description: ExportDescription) throws // multi-page, native depth, XResolution/YResolution in µm⁻¹ (ResolutionUnit none) + ImageJ description "ImageJ=1.54\nimages=N\nchannels=N\nunit=micron\nspacing=…"
      public static func outputURLs(base: URL, options: ExportOptions, channelNames: [String]) -> [URL] // composite → base; separate → base-<channel>.ext
  }
  ```

- [ ] **Step 1: Write failing tests**
  - `testNiceLength`: width 145.3 µm → 20 µm; width 387.5 → 50; width 1000 → 100 (width/8 = 125 → nearest 1-2-5 is 100).
  - `testScaleBarDrawsBottomRight`: 256×256 white image, pixel 1 µm → bar pixels (white with black outline) exist in bottom-right 64×32 region; top-left unchanged.
  - `testJPEGRoundTrip`: write JPEG → `CGImageSource` reads back same size, `kCGImagePropertyExifDictionary`/`ImageDescription` contains series name.
  - `testPNGLossless`: pixel values identical after round trip.
  - `testRawTIFF16Bit`: two 16-bit planes → file has 2 pages, 16 bits/sample, XResolution ≈ 1/pixelSize, description contains `unit=micron`.
  - `testSeparateChannelFilenames`: base `a.jpg`, channels ["DAPI","GFP"] → `a-DAPI.jpg`, `a-GFP.jpg`.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement** with ImageIO (`CGImageDestination`; raw TIFF pages as grey 16-bit `CGImage`s with `kCGImagePropertyTIFFDictionary`). **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(render): scale bar and JPEG/PNG/TIFF export`.

---

### Task 8: ViewerState and sidecar persistence

**Files:**
- Create: `Sources/Odak/ViewerState.swift`, `Sources/Odak/Sidecar.swift`
- Test: `Tests/OdakTests/ViewerStateTests.swift` (test target depends on an internal `OdakCore` library target holding these two files, so the executable's code is testable — add that target in `Package.swift`).

**Interfaces:**
- Consumes: `LIFFile`, `ChannelSettings`, `ExportOptions`, `CompositeRenderer`, `ProjectionCache`, `ImageExporter`.
- Produces:
  ```swift
  public enum ProjectionMode: String, Codable { case none, max }
  public struct DocumentID: Hashable, Codable { public let raw: Int }
  @MainActor public final class OpenDocument: ObservableObject, Identifiable {
      public let id: DocumentID; public let file: LIFFile
      @Published public var selectedSeries: Int
      @Published public var z: Int; @Published public var t: Int
      @Published public var projection: ProjectionMode
      @Published public var channelSettings: [Int: [ChannelSettings]]   // per series
      @Published public var zoom: CGFloat; @Published public var pan: CGPoint
      public var currentSettings: [ChannelSettings] { get set }
      public func selectSeries(_ i: Int) throws; public func setZ(_ z: Int) throws
      public func setChannel(_ c: Int, visible: Bool?, lut: LUTPreset?, customColor: SIMD3<Float>?, min: Int?, max: Int?, gamma: Float?) throws
      public func autoContrast(channel: Int?, low: Double, high: Double) throws
      public func renderCurrent(scale: Int = 1) throws -> CGImage          // full plane, respects projection
      public func export(to url: URL, options: ExportOptions) throws -> [URL]
      public func stateSnapshot() -> DocumentState                          // Codable summary for MCP get_state
  }
  @MainActor public final class ViewerState: ObservableObject {
      public static let shared: ViewerState
      @Published public private(set) var documents: [OpenDocument]; @Published public var frontmost: DocumentID?
      public func open(url: URL) throws -> OpenDocument   // rejects non-.lif with LIFError.notALIF
      public func close(_ id: DocumentID)
      public func document(_ id: DocumentID?) throws -> OpenDocument  // nil → frontmost; throws if none
  }
  public struct DocumentState: Codable, Equatable { … series, z, depth, projection, channels: [ChannelSettings], zoom }
  enum Sidecar { static func url(for lif: URL) -> URL; static func load(for: URL) -> [Int: [ChannelSettings]]?; static func save(_: [Int: [ChannelSettings]], for: URL) throws }
  ```
- Behaviour: `selectSeries` resets `z` to `depth/2` and `projection` to `.none`, initialises settings from `LIFChannel.defaultLUT` and bit depth unless sidecar/session has them; `setZ` throws `LIFError.outOfRange` when `z ≥ depth`; `setChannel` clamps `min < max` within `0…2^bits−1`, gamma `0.1…5`; settings changes debounce-save the sidecar (500 ms).

- [ ] **Step 1: Write failing tests** (synthetic file on disk in a temp dir)
  - `testOpenRejectsNonLIF`, `testDefaultsOnSelect` (all visible, LUTs from XML, max 255, z == depth/2), `testSetZOutOfRange`, `testSetChannelClamps` (min 300 on 8-bit → 254 with max 255), `testAutoContrastAll`, `testSidecarRoundTrip` (change gamma, save, reopen → gamma restored, `.lif` mtime unchanged), `testRenderCurrentSizeMatchesSeries`, `testExportCompositeWritesOneFile`, `testExportSeparateWritesPerVisibleChannel`.
- [ ] **Step 2: Run** `swift test --filter ViewerStateTests` → FAIL. **Step 3: Implement.** **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(app): viewer state model and sidecar settings`.

---

### Task 9: SwiftUI app shell and views

**Files:**
- Create: `Sources/Odak/OdakApp.swift`, `Sources/Odak/Views/{MainWindow,SeriesList,ImageCanvas,ChannelPanel,ZBar,MetadataInspector,ExportSheet}.swift`

**Interfaces:**
- Consumes: `ViewerState`, `OpenDocument`, `CompositeRenderer`, `ProjectionCache`.
- UI contract (from spec): `NavigationSplitView` — sidebar `SeriesList` (name, `W×H×Z` badge, lazily rendered 64 px thumbnail of middle Z); detail `ImageCanvas` (`MTKView` via `NSViewRepresentable`, scroll-to-zoom, drag-to-pan, ⌘0 fit, scale bar overlay, bottom-left readout `x, y: ch0 v0 | ch1 v1 …`), trailing inspector `ChannelPanel` (per channel: checkbox, colour menu of `LUTPreset` + custom `ColorPicker`, range slider over live histogram, gamma slider 0.1–5, "Auto" button), bottom `ZBar` (slider 0…depth−1 with `z+1/depth` and µm, hidden when depth == 1; "Max projection" toggle; T slider only if frames > 1, disabled), toolbar buttons Metadata (toggles `MetadataInspector` popover) and Export (`ExportSheet` with `ExportOptions` controls and `NSSavePanel`). Menus: File ▸ Open ⌘O, Export… ⌘E; View ▸ Channel 1…9 ⌘1–⌘9, Previous/Next slice ←/→, Max projection M, Metadata ⌘I.
- Slider UX (owner request): min/max handles drawn ON the histogram (excluded range dimmed), editable numeric fields for min, max, gamma and Z index; gamma slider log-scaled 0.1–5 with a detent at 1.0; arrow keys ±1, ⇧+arrow ±10, ⌥-drag fine control, double-click resets to default; live value bubble while dragging. Reference mockup: Design canvas https://claude.ai/artifact/GD7KEVUnwfT3G5TTyg8srJ (English default, `lang` tweak).
- Canvas draws the full plane via `CompositeRenderer.composite` into the drawable each frame change only (`enableSetNeedsDisplay = true`), applying zoom/pan as a vertex transform; cache uploaded textures per (series, z) in an LRU of 32 to hit 60 fps.

- [ ] **Step 1: Build the shell** with real data wiring; no new unit tests (UI), but `swift build` must stay green and `ViewerStateTests` must still pass.
- [ ] **Step 2: Manual check** — `swift run Odak`, open `$LIF_SAMPLE`: 29 series listed; series 0 shows 3-colour composite; toggling channel 1 removes green; dragging Z updates smoothly; Max projection brightens; Export ⌘E writes a JPEG with scale bar to Desktop. Take a screenshot (`screencapture -w`) and keep it in `docs/screenshots/` for the review.
- [ ] **Step 3: Commit** `feat(app): SwiftUI viewer window, channel panel, Z bar, export sheet`.

---

### Task 10: MCP transport — JSON-RPC over loopback HTTP

**Files:**
- Create: `Sources/LIFMCP/JSONRPC.swift`, `Sources/LIFMCP/HTTPServer.swift`, `Sources/LIFMCP/MCPServer.swift`, `Sources/LIFMCP/MCPTools.swift`
- Test: `Tests/LIFMCPTests/HTTPServerTests.swift`, `Tests/LIFMCPTests/MCPServerTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct JSONValue: Codable, Equatable { … } // enum-backed any-JSON
  public struct ToolSpec { public let name: String; public let description: String; public let inputSchema: JSONValue }
  public struct ToolResult { public var content: [ToolContent]; public var isError = false }
  public enum ToolContent { case text(String), image(pngData: Data) }
  public protocol LIFMCPHost: AnyObject { var tools: [ToolSpec] { get }; func call(tool: String, arguments: JSONValue) async throws -> ToolResult
      func listResources() async -> [(uri: String, name: String, mimeType: String)]; func readResource(uri: String) async throws -> String }
  public struct MCPError: Error { public let code: Int; public let message: String } // -32602 invalid params, -32601 unknown tool, -32000 app error
  public final class MCPServer { public init(host: LIFMCPHost, serverName: String = "Odak", version: String)
      public func handle(_ requestBody: Data) async -> Data? /* nil for notifications */ }
  public final class HTTPServer { public init(port: UInt16, allowedHosts: Set<String> = ["127.0.0.1", "localhost"], handler: @escaping (Data) async -> Data?) 
      public func start() throws; public func stop(); public var isRunning: Bool; public var boundPort: UInt16 }
  ```
- Protocol: MCP streamable HTTP, JSON responses only (no SSE in v1): `POST /mcp` with JSON-RPC body → `200 application/json` or `202` for notifications; `GET /mcp` → `405`; any other path `404`; `Host` header not in `allowedHosts(:port)` or `Origin` present and not `http://127.0.0.1:*`/`http://localhost:*` → `403`. Methods: `initialize` (protocolVersion `"2025-06-18"`, capabilities `tools`, `resources`), `notifications/initialized`, `ping`, `tools/list`, `tools/call`, `resources/list`, `resources/read`.

- [ ] **Step 1: Write failing tests** with a `FakeHost` (one tool `echo`)
  - `testInitializeReturnsCapabilities`, `testToolsListIncludesEcho`, `testToolsCallEcho`, `testUnknownToolIsJSONRPCError(-32601)`, `testHostCallsThrowBecomeIsErrorResult` (MCPError → `isError: true` content text), `testHTTPPostRoundTrip` (start on port 0 → `boundPort`; `URLSession` POST initialize → 200 + JSON), `testBadHostHeaderRejected` (Host `evil.com` → 403), `testBadOriginRejected`, `testGetIs405`, `testNotificationIs202`.
- [ ] **Step 2: Run** `swift test --filter LIFMCPTests` → FAIL. **Step 3: Implement** (`NWListener` on `.ipv4 127.0.0.1`; minimal HTTP/1.1 parser: request line, headers, `Content-Length` body; keep-alive optional). **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(mcp): loopback HTTP JSON-RPC MCP server`.

---

### Task 11: MCP tools wired to ViewerState

**Files:**
- Create: `Sources/Odak/MCPBridge.swift` (in `OdakCore`), tool schemas in `Sources/Odak/MCPToolSpecs.swift`
- Test: `Tests/OdakTests/MCPBridgeTests.swift`

**Interfaces:**
- Consumes: `LIFMCPHost`, `ViewerState`, `OpenDocument`.
- Produces: `final class ViewerMCPHost: LIFMCPHost` with exactly these tools and argument names (all optional unless noted):
  - `list_documents()` → `{documents:[{id, path, series_count, frontmost}]}`
  - `open_file(path*)` → `{document, series:[…]}`; errors: not found, not a `.lif`.
  - `list_series(document)` → `[{index, name, path, width, height, depth, frames, channels:[{index, lut, bit_depth}], pixel_size_um:{x,y}, z_step_um}]`
  - `select_series(document, series*)`
  - `get_state(document)` → `DocumentState` JSON
  - `set_channel(document, channel*, visible, color /* preset name or "#rrggbb" */, min, max, gamma)`
  - `auto_contrast(document, channel /* int or "all", default all */, low_pct=0.1, high_pct=99.9)`
  - `set_z(document, z*)`; `set_projection(document, mode* "none"|"max")`
  - `get_histogram(document, channel*)` → `{bins:[256 ints]}`
  - `get_snapshot(document, max_px=1024)` → image content PNG of the viewport (zoom/pan/overlays); when no window is visible, falls back to full plane downscaled.
  - `export_image(document, path*, format="jpeg", quality=90, scale_bar=true, channels="composite"|"separate", tint_separate=false, scale=1)` → `{files:[paths], bytes}`
  - `get_metadata(document, series)` → `LIFMetadata` + pixel size + Z step
  - Resources: `lif://{document}/{series}/metadata` (JSON).
  - All tool results also include `"state": DocumentState` text for state-changing tools so agents see the effect without a second call.
  - Every handler hops to `MainActor`; UI updates through `@Published` automatically.

- [ ] **Step 1: Write failing tests** (synthetic file; `ViewerState` fresh instance per test)
  - `testOpenFileThenListSeries`, `testSetChannelChangesState` (visible false → `get_state` shows it), `testSetZOutOfRangeIsError` (depth 1, z 1 → `isError`, message mentions `depth`), `testSeriesAddressedByIndexNotName` (two identically named series; `select_series 1` selects id 1), `testExportToUnwritableDirIsError` (`/nonexistent/x.jpg` → `isError`, app state unchanged), `testExportWritesJPEG` (temp dir → file exists, > 1 KB), `testSnapshotIsPNG` (first 8 bytes PNG signature), `testAutoContrastAll`, `testOpenNonLIFIsError`, `testToolsListMatchesSpecNames` (exact set of 13 names).
- [ ] **Step 2: Run** `swift test --filter MCPBridgeTests` → FAIL. **Step 3: Implement.** **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(app): expose viewer operations as MCP tools`.

---

### Task 12: Server lifecycle, Settings pane, stdio bridge

**Files:**
- Create: `Sources/Odak/Views/SettingsView.swift`, `Sources/Odak/MCPController.swift` (in core), `Sources/odak-mcp/main.swift`
- Modify: `Sources/Odak/OdakApp.swift` (start server at launch, toolbar indicator)
- Test: `Tests/OdakTests/MCPControllerTests.swift`, `Tests/LIFMCPTests/StdioBridgeTests.swift`

**Interfaces:**
- Produces:
  ```swift
  @MainActor public final class MCPController: ObservableObject { public static let shared: MCPController
      @AppStorage("mcp.enabled") public var enabled = true; @AppStorage("mcp.port") public var port = 7421
      @Published public private(set) var isRunning: Bool; @Published public private(set) var clientCount: Int; @Published public private(set) var lastError: String?
      public var endpointURL: URL { "http://127.0.0.1:\(port)/mcp" }
      public func start(); public func stop(); public func restart()
      public func configSnippet(for client: MCPClientKind) -> String } // .claudeDesktop (stdio bridge path), .claudeCode (`claude mcp add --transport http odak <url>`), .cursor (JSON url), .generic
  ```
- Settings pane (⌘,): Enable toggle, port field (restart on commit, error shown inline if the port is busy), endpoint URL with Copy, three snippet boxes with Copy. Toolbar: small dot — green running, grey disabled, red error; tooltip shows URL and client count (count = distinct connections seen in last 60 s).
- `odak-mcp` (stdio): reads newline-delimited JSON-RPC from stdin; on first message, if `GET http://127.0.0.1:<port>/mcp` is unreachable, launches the app (`open -b com.odak.app` else the sibling `../MacOS/Odak`), polls up to 10 s; forwards each request via POST, writes response line to stdout; notifications forwarded without reply; flags `--port`, `--no-launch`. Exit 0 on EOF.

- [ ] **Step 1: Write failing tests**
  - `testControllerStartsOnFreePortAndStops`, `testPortConflictSetsLastError` (occupy a port first), `testSnippetsContainURL`.
  - `testBridgeForwardsRequest`: start `HTTPServer` with `FakeHost` on port 0; spawn the built `odak-mcp --port N --no-launch` via `Process`, write `initialize` line, read a line, assert JSON `result.serverInfo.name == "Odak"`.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** → PASS.
- [ ] **Step 5: Manual check:** `claude mcp add --transport http odak http://127.0.0.1:7421/mcp` then in Claude Code: "open <LIF_SAMPLE>, hide channel 1, set max projection, export JPEG to ~/Desktop/test.jpg" → window updates live, file appears.
- [ ] **Step 6: Commit** `feat(app): MCP settings, status indicator, stdio bridge`.

---

### Task 13: App bundle, signing, README, large-file check

**Files:**
- Create: `Scripts/make-app.sh`, `Scripts/gen-large-lif.swift`, `Resources/Info.plist` (bundle id `com.odak.app`, `CFBundleDocumentTypes` for `.lif` with UTI `com.leica-microsystems.lif` declared as imported type, `LSMinimumSystemVersion 14.0`), `Resources/AppIcon.icns` (simple generated icon is fine)
- Modify: `README.md` (build, run, connect agents, limitations)

- [ ] **Step 1: Write `make-app.sh`**: `swift build -c release`, assemble `build/Odak.app/Contents/{MacOS/Odak,MacOS/odak-mcp,Resources/*,Info.plist}`, copy `LIFRender_LIFRender.bundle` (SwiftPM resource bundle) into `Contents/Resources`, `codesign --force --deep --sign - build/Odak.app`.
- [ ] **Step 2: Verify** `./Scripts/make-app.sh && open build/Odak.app` launches; double-clicking a `.lif` in Finder opens it; `codesign -dv build/Odak.app` shows adhoc.
- [ ] **Step 3: Write `gen-large-lif.swift`** (`swift Scripts/gen-large-lif.swift out.lif --gb 2`): 60 series × 1024² × 3 ch × 12 Z, 8-bit noise pattern.
- [ ] **Step 4: Verify performance**: open the 2 GB file in the app — time to series list < 1 s (log it); scrub Z while watching Xcode Instruments or the `MTKView` frame counter ≥ 55 fps; `footprint $(pgrep Odak)` stays < 1 GB. Record numbers in README "Performance" section; mark "unverified on owner's real 1.5 GB file" until the owner supplies one.
- [ ] **Step 5: README** sections: What it is, Build, Run, Connect an agent (three snippets), Tools list, Known limitations (no T/tiles, no measurements, Intel untested), Licence of the project (owner to choose; default MIT placeholder).
- [ ] **Step 6: Commit** `chore: app bundle script, large-file generator, README`.

---

## Self-review notes

- Tasks 14–16 added 2026-12-06 after owner approval of the power-UX list and the format question (see spec amendments).
- Spec coverage: goals 1–6 → Tasks 2–4 (open/list), 5 + 8 + 9 (channels), 6 + 9 (Z/projection), 7 + 8 (export), 10–12 (MCP incl. snapshot/state), 9 + 13 (native app). Non-goals untouched. Sidecar → Task 8. Scale bar rules → Task 7. Host/Origin validation → Task 10. Stdio bridge → Task 12. Performance targets → Task 4 (open time) and Task 13.
- Review Focus items 1–5 each have named tests in Tasks 2, 3, 4, 11.
- Names used consistently: `LIFFile.plane(series:channel:z:t:)`, `ChannelSettings`, `OpenDocument.setChannel`, `ExportOptions`, `LIFMCPHost`, `MCPController`.

---

### Task 14: Power UX — clipping overlay, palettes, solo, undo, zero-friction open

**Files:**
- Modify: `Sources/LIFRender/Shaders.metal`, `Sources/LIFRender/CompositeRenderer.swift`, `Sources/LIFRender/ChannelSettings.swift`
- Modify: `Sources/OdakCore/ViewerState.swift`; Create: `Sources/OdakCore/UndoStack.swift`, `Sources/OdakCore/Palettes.swift`
- Modify: `Sources/Odak/Views/ChannelPanel.swift`, `ImageCanvas.swift`, `LIFViewerApp.swift` (menu items + shortcuts)
- Test: `Tests/LIFRenderTests/ClippingOverlayTests.swift`, `Tests/OdakCoreTests/PowerUXTests.swift`

**Interfaces:**
- Consumes: Task 5/6/8 APIs.
- Produces:
  ```swift
  public struct RenderOptions: Equatable, Codable { public var clippingOverlay = false }  // passed to composite/render
  // CompositeRenderer.composite/render gain `options: RenderOptions = .init()`
  public enum Palette: String, CaseIterable, Codable { case rgb, publicationSafe /* magenta, green, cyan, yellow */, grey }
  extension OpenDocument {
      public var clippingOverlay: Bool { get set }
      public func applyPalette(_ p: Palette)                  // sets lut per visible channel index
      public func soloChannel(_ c: Int)                       // toggles solo; restores previous visibility set
      public func undo(); public func redo(); public var canUndo: Bool { get }; public var canRedo: Bool { get }
  }
  ```
- Overlay shader rule: for visible channel i, if `s < min` → pixel = (0,0,1); if `s >= max` → pixel = (1,0,0); overlay wins over composite; applies only when `options.clippingOverlay`.
- Undo: `UndoStack<DocumentState>` (bounded to 200), pushed on every settings mutation via one choke point (`mutateSettings(_:)`); slider drags coalesce (push once on drag end: UI calls `beginBatch()/endBatch()`).
- Zero-friction open: in `ViewerState.open`, after `selectSeries(0)`, if no sidecar → `autoContrast(channel: nil, 0.1, 99.9)` once and record `autoApplied = true` in the sidecar so it is not reapplied.

- [ ] **Step 1: Write failing tests** — `testClippingOverlayColours` (8-bit plane values 0, 128, 255 with min 10, max 200 → (0,0,255), composite colour, (255,0,0)); `testOverlayOffIsPlainComposite`; `testPublicationSafePaletteMapsMagentaGreenCyan` (3 channels → [.magenta,.green,.cyan]); `testSoloThenRestore` (hide ch0, solo ch2 → only ch2 visible; solo ch2 again → visibility back to [false,true,true]); `testUndoRedoSettings` (gamma 1→2→undo→1→redo→2); `testUndoCoalescesBatch`; `testOpenAppliesAutoContrastOnce` (synthetic ramp → min/max changed from defaults; reopen with sidecar → not reapplied).
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat: clipping overlay, palettes, channel solo, undo, auto-contrast on open`.

---

### Task 15: Command registry + ⌘K command palette (shared with MCP)

**Files:**
- Create: `Sources/OdakCore/CommandRegistry.swift`, `Sources/Odak/Views/CommandPalette.swift`
- Modify: `Sources/OdakCore/MCPBridge.swift` (tools are built from the registry), `Sources/Odak/LIFViewerApp.swift` (⌘K, menus from registry)
- Test: `Tests/OdakCoreTests/CommandRegistryTests.swift`

**Interfaces:**
  ```swift
  public struct Command: Identifiable { public let id: String /* e.g. "channel.toggle" */; public let title: String /* localized */; public let keywords: [String]; public let shortcut: KeyboardShortcut?; public let arguments: [CommandArgument]; public let run: (CommandContext, [String: JSONValue]) async throws -> JSONValue }
  public struct CommandArgument { public let name: String; public let type: ArgType; public let required: Bool; public let description: String }
  public final class CommandRegistry { public static let shared: CommandRegistry; public func register(_ c: Command); public func search(_ query: String, limit: Int = 12) -> [Command] /* fuzzy: subsequence match on title+keywords, ranked */; public var all: [Command] }
  ```
- Every MCP tool from Task 11 becomes a `Command` (same name, same argument schema); `ViewerMCPHost.tools` is derived from the registry (one source of truth). Palette entries with required arguments prompt inline (e.g. "set_z" → number field) and also accept inline syntax `set_z 3`.
- Palette UI: sheet over the window, search field autofocused, ↑↓ + ⏎, shows shortcut and a one-line description; Esc closes; results in < 16 ms for 200 commands.

- [ ] **Step 1: Write failing tests** — `testRegistryContainsAllMCPTools` (names match Task 11's 13 tools + new `solo_channel`, `set_overlay`, `apply_palette`, `undo`, `redo`), `testFuzzySearchRanksPrefixFirst` ("max" → `set_projection` first), `testInlineArgumentParsing` ("set_z 3" → tool set_z, z=3), `testToolsListDerivedFromRegistry` (MCP `tools/list` equals registry count).
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** → PASS. **Step 5: Commit** `feat: command registry and ⌘K palette shared with MCP`.

---

### Task 16: `.lof` reader extension — DEFERRED to v1.1 (owner has no sample file; 2026-12-06)

- `LIFFile.init(url:)` accepts `.lof`: detect by extension or magic; a `.lof` is one memory block + XML describing a single image. Reuse `LIFContainer`/`LIFXMLParser`; add `LIFFileTests.testOpensLOF` against a synthetic `.lof` built to match the sample's layout (document the layout in `docs/formats/lof.md` after inspecting the sample with a hex dump). Register the UTI in `Info.plist` (Task 13). If no sample arrives before Task 13, ship v1 without it and leave this task open.

---

### Task 17: Export destination, naming templates, batch export

**Files:**
- Create: `Sources/OdakCore/ExportDestination.swift` (destination model, recent folders in `UserDefaults`, template expansion, conflict policy), `Sources/OdakCore/BatchExportJob.swift` (actor-based job queue), `Sources/Odak/Views/BatchExportSheet.swift`, `Sources/Odak/Views/ExportProgressPanel.swift`
- Modify: `Sources/Odak/Views/ExportSheet.swift`, `SeriesList.swift` (multi-select), `Sources/OdakCore/MCPBridge.swift` / command registry (`export_batch`, `get_job`, `cancel_job`)
- Test: `Tests/OdakCoreTests/ExportDestinationTests.swift`, `Tests/OdakCoreTests/BatchExportJobTests.swift`

**Interfaces:**
  ```swift
  public enum ConflictPolicy: String, Codable { case addNumber, replace, skip }
  public struct NamingTemplate: Codable, Equatable { public var pattern: String /* default "{series}_{mode}" */
      public func expand(series: String, channel: String?, mode: String, date: Date) -> String /* sanitised: / : and control chars → "-" */ }
  public func resolveConflict(_ url: URL, policy: ConflictPolicy, fileManager: FileManager = .default) -> URL? // nil = skip
  public struct BatchItem: Identifiable, Codable { public let id: UUID; public let file: URL; public let series: Int; public var status: Status /* queued, running, done([URL]), failed(String), skipped */ }
  public actor BatchExportJob { public init(items: [BatchItem], options: ExportOptions, settingsSource: SettingsSource /* .perSeries | .applyCurrent([ChannelSettings]) */, destination: URL, template: NamingTemplate, conflict: ConflictPolicy, maxConcurrent: Int = 2)
      public func start(); public func pause(); public func resume(); public func cancel()
      public var progress: (done: Int, total: Int, failed: Int) { get }; public nonisolated var updates: AsyncStream<BatchItem> { get } }
  ```
- Rules: renderer shared; at most `maxConcurrent` series in flight; each item opens its file lazily and releases planes after writing; cancellation stops after the current plane; failures never abort the batch; job state survives the sheet closing (panel reopens from toolbar).

- [ ] **Step 1: Write failing tests** — `testTemplateExpansionAndSanitising` (`{series}_{channel}` with series "rfp gfp lc3 " and channel "Ch1/DAPI" → "rfp gfp lc3_Ch1-DAPI"), `testConflictAddNumber` (existing a.jpg → a 2.jpg), `testConflictSkipReturnsNil`, `testBatchExportsAllAndReportsFailures` (3 synthetic series, one truncated → 2 done, 1 failed with reason, files exist), `testBatchCancelStopsQueue`, `testBatchRespectsConcurrency` (instrumented counter never > 2), `testApplyCurrentSettingsChannelMismatchFallsBack`.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat: export destinations, naming templates and background batch export`.

---

### Task 9c: Owner-requested export refinements (after 9b)

- `LIFRender.ExportOptions.embedMetadata: Bool = true` honoured by `ImageExporter` (rendered and raw; raw keeps the ImageJ calibration description because it is functional, but drops the JSON/EXIF description) + tests.
- Export sheet "Embed metadata" checkbox enabled and persisted.
- Settings ▸ Export tab (defaults for format, quality, size, channels, scale bar, embed metadata, naming template, conflict policy, default folder); export sheet initialises from these defaults; last-used sheet options remain separate for ⌘E.
- Default folder vs recents split: `export.defaultFolder` (Settings only) and `export.recentFolders` (max 3, updated on export); Destination menu: Default folder, Same folder as the .lif, recents, Choose…; tests for the menu model.
- Snapshots for Settings ▸ Export (en/tr × light/dark).
