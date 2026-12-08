# Analysis validation fixtures

Synthetic images (owner decision: synthetic only) on which Odak's analysis is compared with the real reference
tools: the auto-QC counter macro in ImageJ 1.54f (puncta) and CellProfiler 4.2.8 (nuclei and cells).
`.github/workflows/validate-analysis.yml` runs all three; `ReferenceValidationTests` (regular CI, Linux and macOS)
compares Odak with the committed reference outputs in `expected/`.

## Fixtures

| name | size | pixel | cells | auto-QC parameters (spotSize µm, peakNstd, redMinimumSD, rThresh) | what it exercises |
|---|---|---|---|---|---|
| `sparse` | 192×192 | 0.5 µm | 4 | 0.5, 2, 1, 2 | separated cells, few bright puncta |
| `dense` | 192×192 | 0.5 µm | 9 | 0.45, 1.5, 1.5, 1.8 | nine separate cells on a grid (they do not touch), many close puncta, non-default parameters (σ₁ 0.9 px, σ₂ 4.5 px) |
| `touching` | 192×192 | 0.5 µm | 7 | 0.5, 2, 1, 2 | one touching nucleus pair and cell pair (declumping), nuclei crossing the left and bottom borders |
| `dimnoisy` | 192×192 | 1 µm | 16 | 1, 2.5, 1.75, 2 | dim, noisy; nucleus diameter 8–40 px (full-resolution maxima path) |
| `packed` | 224×224 | 0.5 µm | 14 | 0.5, 2, 1, 2 − 1 ulp | rows of touching nuclei and cells (6 touching nucleus pairs), a ring nucleus (hole filling), one too small and one too large nucleus (size filter), nuclei crossing the left and right borders; one R = 2·G plateau per cell (R > G·rThresh by one ulp) |
| `edges` | 192×192 | 0.5 µm | 6 | 0.5, 2, 1, 2 + 1 ulp | engineered maxima (`engineered.csv`): on / 1 px inside / 1 px outside an ROI edge, both sides of a boundary between touching cells, R = 2·G (1 ulp below G·rThresh), 2·G ± 1, R = ⌊redMinimum⌋ and ⌈redMinimum⌉, 25 black plateaus; cell 3 has no maxima (not the first cell: the macro fails if the first cell has none); cell 6 crosses the right border |
| `sp8` | 320×320 | 0.14204545454545456 µm | 4 | 0.1, 2, 1, 2 (the macro's defaults) | a realistic SP8 40× pixel (not a dyadic fraction), σ₁ ≈ 0.704 px, nucleus range 56–282 px |
| `chain` | 192×192 | 0.5 µm | 6 | 0.5, 2, 1, 2 | end to end: `punctaCells` = `segmentation` — the macro gets CellProfiler's cells from the same workflow run, Odak counts in its own segmented cells |
| `real8-clipped` | 512×512, **8-bit** | 0.1419 µm | 4 | 0.1, 2, 1, 2 (defaults) | real-like: red and blue background clipped at 0 (median 0), no red noise above the black level, dim DAPI (low Otsu threshold), dim green, DAPI debris; engineered R = 2·G / 2·G ± 1 plateaus and flat (even-sized, mirror-symmetric) plateaus at 200 |
| `real8-saturated` | 512×512, **8-bit** | 0.1419 µm | 6 | 0.1, 2, 1, 2 (defaults) | real-like: red background ≈ 13 with noise SD ≈ 9, many saturated red plateaus, saturated DAPI, a merged group of three nuclei, debris; engineered ratio plateaus, 255 with G = 127 / 128, a 5×5 and two flat plateaus at 255 |
| `real8-dense` | 512×512, **8-bit** | 0.1419 µm | 6 | 0.1, 2, 1, 2 (defaults) | real-like: very dense puncta (≈ 700 maxima in 512², ≈ 2800 per 1024²), saturated red and DAPI, touching cells, debris; engineered ratio and saturated plateaus, a flat plateau at 255 |
| `real8-clump` | 768×768, **8-bit** | 0.1419 µm | 8 | 0.1, 2, 1, 2 (defaults) | a clump of five 17–21 µm nuclei, 48 µm across (larger than the 40 µm maximum: only declumping keeps them), whose DAPI saturates beyond the cores so the declumping dividing lines run through flat 255 plateaus (CellProfiler splits the 47 µm clump into 13 objects; 1907 of its 2031 dividing-line pixels are 255); a mirror-symmetric pair of untextured saturated nuclei touching on a symmetry axis (an exact watershed tie; split into 4); engineered ratio and saturated plateaus (best effort: 4 of 8 cells have room). Odak matches only because it rounds CellProfiler's float32 intermediates (`Segmentation.nuclei(…, rawMaximum:)`); in Double it finds 16 nuclei |
| `real12-clump` | 768×768, 16-bit samples (12-bit data) | 0.1419 µm | 8 | 0.1, 2, 1, 2 (defaults) | `real8-clump` as 12-bit data in 16-bit samples: every sample v → round(v·4095/255), so saturation is at 4095 and CellProfiler (uint16 ÷ 65535) sees saturated plateaus at 4095/65535 in float32, not 1.0 — the scale the app uses for 12-bit Leica data. Manifest `"bitDepth": 16` |

The `real8-*` fixtures follow typical properties of 8-bit confocal tandem mRFP-GFP-LC3 data at a 40× pixel of
0.1419 µm (only aggregate statistics were used, no image data): background clipped at the black level (median 0 in
blue and often in red, a few grey levels in green, around 10–15 in red otherwise, with red high-pass noise SD up to
≈ 9); red p99 roughly 100–200 with from a handful to a few thousand saturated pixels per 1024² image; DAPI p99
roughly 40–190 with up to ~1–2 thousand saturated pixels and low Otsu thresholds (roughly 10–70 grey levels); dim
green (p99 ≲ 55; G/R ≈ 0.1–0.2 at red spots, so with rThresh = 2 almost all spots are red); thousands of DoG maxima
per 1024² image; nuclei of about 11–25 µm with touching and merged groups (merged blobs well above 40 µm), plus DAPI
debris of 2–8 µm. The first three scenes are 512², `real8-clump` 768²; `odak-analyze generate` prints each one's
percentiles, saturated-pixel counts and engineered-plateau counts (placed / asked for: placement is best effort, one of
each per cell where there is room). Every value is
planted (no LIFAnalysis code is used to build them, unlike `edges`), so they only change when the generator does.
Engineered plateaus there (`engineered.csv`; with rThresh = 2): R = 2·G (150/75, yellow), 2·G + 1 (red), 2·G − 1
(yellow); R = 255 with G = 127 (red: 255 > 254) and G = 128 (yellow: 255 ≤ 256); a 5×5 plateau at 255; and `flatPlateau`
— a 4×4 or 6×4 plateau (x, y = its top-left pixel) in the middle of a 40 px wide square of constant value, so that
after the median and the DoG (ImageJ's kernel reaches ≤ 17 px at σ₂ ≈ 3.52 px) everything is mirror-symmetric and the
DoG maximum is flat (several pixels of exactly equal value): Find Maxima's plateau handling decides which pixel is the
spot.

Puncta are random Moffat profiles cycling through red-only, yellow, R/G ≈ 2 and dim (outer cytoplasm), plus, in
`packed` and `edges`, engineered 3×3 plateaus: after the 3×3 median the plateau's centre keeps exactly the planted R
and G, so the values at the maximum are known integers. Values that depend on redMinimum are set by iterating Odak's
detection while the image is built (inputs only; the references measure them independently). With integer samples R
can be within one unit, not a few ulps, of a non-integer redMinimum; for G·rThresh the one-ulp cases come from
rThresh = 2 ± 1 ulp. All fixtures are made by
`odak-analyze generate <dir>` (`Sources/odak-analyze/FixtureGenerator.swift`; only +, −, ×, ÷, sqrt, then rounded
to UInt16, so the bytes are the same on every platform); the workflow checks that the committed files are exactly
what it generates.

## Format (`<name>/`)

- `manifest.json` — `format` = `odak-analysis-fixture/1`, `width`, `height`, `pixelSizeMicrons` (square pixels), the
  plane and label file names, `puncta` (auto-QC parameters: `spotSizeMicrons`, `peakNstd`, `redMinimumSD`,
  `rThresh`), `segmentation` (`nucleusDiameterMicrons` [8, 40], `nucleusDiameterPixels` = µm ÷ pixel size rounded
  half away from zero, `propagationLambda` 0.05, `discardBorderNuclei`), `imagej` (channel order) and `cellprofiler`
  (file names).
- `bitDepth` (optional) — absent for the original 16-bit fixtures; `8` for the `real8-*` fixtures, whose planes are
  `red.u8`, `green.u8`, `nuclei.u8` (one byte per sample) and whose `imagej.tif` and CellProfiler TIFFs are 8-bit
  (Bio-Formats then reports uint8 and CellProfiler divides by 255); `16` for `real12-clump` (u16 planes). A fixture
  whose manifest states `bitDepth` does not commit its `imagej.tif`.
- `red.u16`, `green.u16`, `nuclei.u16` — raw planes: `width × height` little-endian UInt16, row-major, no header.
- `cells.rle` — the cell ROIs (ground-truth cells) as a label image in run-length text: a header line
  `# odak-labels/1 <width> <height>`, then one line `y x length label` per horizontal run of one non-zero label, in
  raster order. The same format is used for every label image here (Odak's and CellProfiler's nuclei and cells).
- `imagej.tif` — the same planes as an ImageJ hyperstack (not committed when the manifest states `bitDepth`: `generate` writes it,
  the workflow uses the generated one and checks every committed file): 16-bit (8-bit for `bitDepth` 8; the driver
  checks the depth), 3 channels (1 green, 2 red, 3 nuclei: the macro's
  defaults grnCh = 1, redCh = 2), `ImageJ=1.54f … channels=3 mode=composite unit=micron` in the ImageDescription,
  X/YResolution = ⌊10⁶/pixel size⌋ ÷ 10⁶, which only approximates most pixel sizes: the driver therefore sets the
  calibration with `setVoxelSize` from the manifest's text and checks `getVoxelSize`/`getPixelSize` return it exactly.
- `engineered.csv` (packed, edges, real8-*) — the planted plateaus (`kind,cell,x,y,red,green`), documentation only.
- `cellprofiler/dapi.tif`, `rfp.tif`, `gfp.tif` — the planes as plain single-plane 16-bit TIFFs. Written by
  `generate` (the workflow uses them) but **not committed**: they hold the same samples as the raw planes.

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

## Gates

`compare.py` (workflow) and `ReferenceValidationTests` (regular CI) apply the spec's gates — auto-QC: same maxima,
R/G and classes except float ties (< 1 % of spots), redMinimum to the table's 3 decimals; CellProfiler: IoU ≥ 0.9 for
≥ 95 % of objects — and on top a **regression lock**: on these fixtures Odak matches the references exactly, so any
departure (a moved pixel, a tie difference, a redMinimum differing in the last bit) fails with "LOCK FAIL" and says
whether the spec gate still passes. `compare.py` also requires (a) the DAPI image CellProfiler loaded
(`cp-dapi-loaded.npy`) to equal float32(raw) / float32(2^bitDepth − 1) exactly, i.e. both tools segment the same
input; (b) CellProfiler's cytoplasm image (`cp-cytoplasm.npy`) to equal Odak's exactly; (c) Odak's two Otsu
thresholds (nuclei, cells) to equal `threshold_otsu` of those images computed in the CellProfiler job's own
environment (`cp-thresholds.txt`). `expected/<name>/cp-cytoplasm.fnv64` (FNV-1a 64 of CellProfiler's float32
cytoplasm samples) and `cp-thresholds.txt` let `ReferenceValidationTests` check (b) and (c) in the regular CI. Odak
reaches this through `IntensityScale.cellProfiler(rawMaximum:)`: the plane loaded as CellProfiler loads it and every
intermediate CellProfiler keeps in float32 rounded to Float (see `Segmentation.nuclei` and `cytoplasmImage`). In `chain` the cells of both sides come from segmentation; the spot comparison is
then meaningful because the cell label images (and numbering) are identical as well. CellArea, X_tl and Y_tl are
computed here from the masks (they validate the ROI transfer, not the app's results table, which Task C builds).

## When it runs

On pushes that touch Sources/LIFAnalysis, Sources/odak-analyze, these fixtures or the workflow (any branch, so a PR's
branch runs it; there is no `pull_request` trigger), on manual dispatch, and monthly (`schedule`) so that a broken
environment — the EOL `python:3.9-bullseye` image, old PyPI sdists (python-javabridge builds from source), Maven
Central — is noticed early. The ImageJ job also runs when the CellProfiler job failed (only `chain`, which needs
CellProfiler's cells, then fails there), so its outputs and logs are uploaded for diagnosis either way. Fallback if the pip route breaks: the official `cellprofiler/cellprofiler:4.2.8` image,
pinned by digest; a run on it must reproduce `expected/` exactly before it replaces the pip route.

## Refreshing `expected/` (only via a PR)

Never edit `expected/` by hand. When a change to the fixtures or the reference environment is intended: push the
branch, let validate-analysis run, and copy the files the `compare` job prints between the `----- BEGIN expected/… -----`
/ `----- END … -----` markers (or the `validation-report` artifact's `reference-expected/`) into `expected/`; record the
run id in `expected/README.md`; open a PR. The workflow fails until the committed files equal the new run's.

## `expected/` provenance

`expected/<name>/fiji-spots.csv`, `fiji-cells.csv` (ImageJ 1.54f + autoQC_counter.ijm @ 3af7b6a via the driver)
and `cp-nuclei.rle`, `cp-cells.rle` (CellProfiler 4.2.8, `cells.cppipe`) are copied verbatim from the log of the
`compare` job of validate-analysis.yml (between `----- BEGIN expected/… -----` / `----- END … -----` markers); the
run id is recorded in `expected/README.md`. The workflow fails if the committed files differ from a new run's.
