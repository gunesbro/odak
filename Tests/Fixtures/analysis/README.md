# Analysis validation fixtures

Synthetic images (owner decision: synthetic only) on which Odak's analysis is compared with the real reference
tools: the auto-QC counter macro in ImageJ 1.54f (puncta) and CellProfiler 4.2.8 (nuclei and cells).
`.github/workflows/validate-analysis.yml` runs all three; `ReferenceValidationTests` (regular CI, Linux and macOS)
compares Odak with the committed reference outputs in `expected/`.

## Fixtures

| name | size | pixel | cells | auto-QC parameters (spotSize µm, peakNstd, redMinimumSD, rThresh) | what it exercises |
|---|---|---|---|---|---|
| `sparse` | 192×192 | 0.5 µm | 4 | 0.5, 2, 1, 2 | separated cells, few bright puncta |
| `dense` | 192×192 | 0.5 µm | 9 | 0.45, 1.5, 1.5, 1.8 | touching cells on a grid, many close puncta, non-default parameters (σ₁ 0.9 px, σ₂ 4.5 px) |
| `touching` | 192×192 | 0.5 µm | 7 | 0.5, 2, 1, 2 | touching nuclei (declumping), nuclei crossing the left and bottom borders |
| `dimnoisy` | 192×192 | 1 µm | 16 | 1, 2.5, 1.75, 2 | dim, noisy; nucleus diameter 8–40 px (full-resolution maxima path) |

Puncta cycle through red-only, yellow, R/G ≈ 2, and dim (placed in the outer cytoplasm: black or undetected). All four are made by
`odak-analyze generate <dir>` (`Sources/odak-analyze/FixtureGenerator.swift`; only +, −, ×, ÷, sqrt, then rounded
to UInt16, so the bytes are the same on every platform); the workflow checks that the committed files are exactly
what it generates.

## Format (`<name>/`)

- `manifest.json` — `format` = `odak-analysis-fixture/1`, `width`, `height`, `pixelSizeMicrons` (square pixels), the
  plane and label file names, `puncta` (auto-QC parameters: `spotSizeMicrons`, `peakNstd`, `redMinimumSD`,
  `rThresh`), `segmentation` (`nucleusDiameterMicrons` [8, 40], `nucleusDiameterPixels` = µm ÷ pixel size rounded
  half away from zero, `propagationLambda` 0.05, `discardBorderNuclei`), `imagej` (channel order) and `cellprofiler`
  (file names).
- `red.u16`, `green.u16`, `nuclei.u16` — raw planes: `width × height` little-endian UInt16, row-major, no header.
- `cells.rle` — the cell ROIs (ground-truth cells) as a label image in run-length text: a header line
  `# odak-labels/1 <width> <height>`, then one line `y x length label` per horizontal run of one non-zero label, in
  raster order. The same format is used for every label image here (Odak's and CellProfiler's nuclei and cells).
- `imagej.tif` — the same planes as an ImageJ hyperstack: 16-bit, 3 channels (1 green, 2 red, 3 nuclei: the macro's
  defaults grnCh = 1, redCh = 2), `ImageJ=1.54f … channels=3 mode=composite unit=micron` in the ImageDescription,
  X/YResolution = 10⁶/pixel-size ÷ 10⁶ (the generator checks that ImageJ's `1 / (num / den)` gives the pixel size
  back exactly; the driver checks it again in ImageJ).
- `cellprofiler/dapi.tif`, `rfp.tif`, `gfp.tif` — the planes as plain single-plane 16-bit TIFFs.

## Tools

- `autoqc_driver.ijm` — runs the macro headless on one fixture (see its header). It opens `imagej.tif` and checks it is
  a CompositeImage in Composite mode (only then does the macro's `run("Median...", "radius=1")` filter every channel)
  with the exact calibration; builds one ROI per label from `cells.rle` with `setThreshold(k, k)` + "Create
  Selection" (ThresholdToSelection: a traced outline) and checks for every ROI that its bounds equal the label's tight
  box and that `Roi.contains` equals the label mask pixel by pixel; runs the macro; reads the per-cell rows from its
  Results table and the classified spots from the point selections the macro adds to its overlay (black, red, yellow
  per cell), with R and G from the macro's own median-filtered copy.
- `patch_autoqc.sh` + `autoqc_dialog_replacement.ijm` — the macro is run **unmodified except for its Dialog block**:
  lines 41–56 (`Dialog.create` … `rThresh = Dialog.getNumber();`) are replaced by assignments parsed from the
  driver's argument. The script checks the original's sha256 (`6dfcc235…`), the replaced block's sha256, and that
  every other line of the patched copy is byte-identical to the original. Exporting the spots after the macro (from
  its overlay) instead of adding lines inside its loop keeps its analysis code untouched; the driver uses a real ROI
  Manager (created before batch mode) because each macro interpreter gets its own hidden batch-mode ROI Manager.
- `cells.cppipe` — CellProfiler 4.2.8 pipeline (module revisions of 4.2.8): NamesAndTypes (intensity from the image
  metadata, i.e. ÷ 65535), cytoplasm image built in the pipeline = RescaleIntensity "Divide by the image's maximum"
  on RFP and GFP → ImageMath Average → Smooth "Gaussian Filter" artifact diameter 2.35 px (σ = 1 px);
  IdentifyPrimaryObjects (advanced settings; Global Otsu two classes, smoothing scale 1.3488, correction 1, bounds
  0–1, no log transform; declump Intensity / dividing lines Intensity, automatic smoothing and suppression,
  lower-resolution maxima on; fill holes after both; discard outside the diameter range and touching the border;
  diameter range in whole pixels, written per fixture by the workflow); IdentifySecondaryObjects Propagation
  λ 0.05, Global Otsu two classes, smoothing scale 0, fill holes; label images saved as integer TIFFs (plus the
  cytoplasm and loaded DAPI images as .npy for diagnosis).
- `compare.py` — the gates (spec, "Equivalence gate" and "Validation"), the report, and the reference outputs for
  `expected/`.

## `expected/` provenance

`expected/<name>/fiji-spots.csv`, `fiji-cells.csv` (ImageJ 1.54f + autoQC_counter.ijm @ 3af7b6a via the driver)
and `cp-nuclei.rle`, `cp-cells.rle` (CellProfiler 4.2.8, `cells.cppipe`) are copied verbatim from the log of the
`compare` job of validate-analysis.yml (between `----- BEGIN expected/… -----` / `----- END … -----` markers); the
run id is recorded in `expected/README.md`. The workflow fails if the committed files differ from a new run's.
