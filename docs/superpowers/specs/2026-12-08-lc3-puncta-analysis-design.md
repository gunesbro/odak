# Odak — LC3 puncta analysis (v1.1) — design

Status: approved by owner 2026-12-08 (spec + analysis boards); SplitView board pending · 2026-12-08 · extends `2026-12-06-lif-viewer-design.md` (all of its
global constraints still bind: macOS 14+, Apple silicon, en default + tr, no MainActor blocking,
StrictConcurrency, command registry = menus = ⌘K = MCP, design deviations go to the owner first).

## Intent and why

The owner's lab images autophagic flux with the tandem **mRFP-GFP-LC3** reporter on a Leica SP8 and
currently counts puncta by eye. They don't use Fiji/ImageJ and don't want to. They asked for
colocalisation and quantification inside Odak. For this experiment the result they need is, **per cell,
the number of yellow puncta (RFP+GFP+, autophagosomes) and red-only puncta (RFP+GFP−, autolysosomes)**,
their ratio, and tables across series/conditions. Other experiments will later need protein overlap
(Pearson/Manders) and total intensity — those are v1.2 and must reuse what this builds.

Because the users won't cross-check in another tool, Odak's numbers must come from **published,
recognised methods**, behave like the reference implementations, and say exactly how they were made.

## Goals (v1.1)

1. Find cells automatically when a nuclear channel exists; otherwise let the user mark them
   (click-to-outline, or draw). Every cell is reviewable and correctable before counting.
2. Detect LC3 puncta and classify each as yellow / red-only / black (rejected) per cell, on a single
   Z slice (default: the slice shown).
3. Show the result on the image (cell outlines + numbered labels, coloured puncta markers) so users can
   verify by eye; hover a cell for its counts.
4. Results table per cell (+ per-series summary), CSV export, batch over many series/files.
5. A methods panel: algorithm steps, parameter values, references, and a "Copy methods text" paragraph
   for papers. The same metadata heads every CSV.
6. Agents can run the same analysis through MCP and get the same numbers.
7. Validated against the reference implementations on shared test images in CI.

## Non-goals (v1.1)

- 3D counting (planned option later; design must not preclude it — see "Z").
- Pixel-based colocalisation (Pearson, Manders, Costes), intensity/CTCF measurement, ComDet-style
  two-channel spot matching — v1.2.
- Machine-learning segmentation (Cellpose/StarDist) — not in v1.x.
- Statistics between conditions (t-tests etc.) — users do this in their stats software; Odak exports
  clean tables. A simple descriptive chart is in scope.
- Time-lapse or tiles (still not supported by the viewer).

## Anti-goals

- Numbers that depend on display settings (contrast, gamma, LUT). Analysis reads **raw pixels** only.
- Counting on a max projection by default (merges puncta at different depths, inflates "yellow").
  MIP is not offered as an analysis source in v1.1.
- Hidden magic: every parameter that changes a count is visible, saved, and written to the output.
- Blocking the UI: analysis runs off the MainActor, cancellable, with progress.

## Methods (follow the reference implementations)

### Puncta detection and classification — auto-QC counter

Reference: Singh F., Ball G., Ganley I. (2020) *Semi-automated quantitation of macroautophagy with
the auto-QC counter*, protocols.io, doi:10.17504/protocols.io.bnzamf2e. Reference implementation:
`autoQC_counter.ijm`, github.com/graemeball/autoQC_counter @ `3af7b6a25b8173e0ce12d33d9db3c87af6df0626`
(MIT licence — Odak ports its logic with attribution in the methods text and in `THIRD-PARTY.md`).
Read from that source (it overrides the protocol's prose where they differ):

1. `Median...` **radius = 1 px** (ImageJ RankFilters; at r = 1 the kernel is the full 3×3 square) on
   all channels, fixed — not tied to `spotSize`. (In ImageJ this covers every channel only when the
   image is a CompositeImage in Composite mode; the validation driver opens fixtures that way.)
2. DoG on the **median-filtered red channel**, converted to 32-bit float: Gaussian blur σ₁ = `spotSize`
   (µm, "scaled" → px = µm / pixel size), σ₂ = `spotSize` × 5 (`DoGmultiplier`, fixed), DoG = blur₁ − blur₂.
   ImageJ `GaussianBlur` semantics: accuracy **0.0002** for float images (0.002 is 8-bit/RGB only), edge
   pixels extended (replicate). σ₁, σ₂ and the prominence pass through the macro's number → text →
   number conversion (`IJ.d2s(x, 4, 9)`, e.g. 281.00317… → 281.0032); Odak reproduces it (`MacroNumber`).
3. `peakThresh` = `peakNstd` × SD of the **whole DoG image** (default `peakNstd` = 2).
4. Per cell ROI: `Find Maxima` on the DoG image restricted to the ROI, `prominence = peakThresh`,
   default options (not strict, no "exclude edge maxima", not light background), output = point
   selection. ImageJ 1.54f MaximumFinder semantics: candidates and min/max come from the ROI's
   **bounding rectangle** (no mask), the prominence flood runs over the whole image, and only the final
   points are filtered by the ROI mask (pixel-centre test) — not "whole-image maxima ∩ cell".
5. `redMinimum` = mean + `redMinimumSD` × SD of the **median-filtered red channel inside that cell ROI**
   (the macro's comment says "whole image" but the ROI is selected when it measures — per-cell is what
   the code does; default `redMinimumSD` = 1).
6. For each maximum (integer pixel) read the median-filtered red `R` and green `G`:
   `R < redMinimum` → **black**; else `R > G × rThresh` → **red-only**; else **yellow**
   (strict `>`; `G` = 0 and `R` ≥ `redMinimum` → red-only when `R` > 0, yellow when `R` = `G` = 0; default `rThresh` = 2, `spotSize` = 0.1 µm).
7. Reported per cell: cell area (calibrated), nBlack, nRed, nYellow, and the parameters incl. the
   computed `redMinimum` — Odak's CSV keeps these column names (plus Odak's own extras).
`rThresh` depends on acquisition settings → it is saved per **experiment preset** and kept fixed across
images acquired with the same settings. Pixel values are the raw stored values (8/12/16-bit, no
rescaling); statistics are scale-free (exactly so for power-of-two scaling, up to float ties otherwise), so bit
rescaling doesn't change classes. Square pixels are assumed; non-square pixel sizes are refused with a
clear message.

**Equivalence gate (CI):** on the reference fixtures, Odak's spot set must equal the macro's: same
number of maxima per cell, positions identical (integer px), classes identical — except a spot whose
`R − G·rThresh` or `R − redMinimum` is within 1e-4 relative of zero may differ (float tie), and such
spots must be < 1 % of all spots. Implementation is pure Swift (no Accelerate) in v1.1 so Linux and
macOS produce identical numbers; Accelerate may be added later only behind the same tests.

### Cell segmentation — CellProfiler

References: Carpenter A.E. et al. (2006) *CellProfiler*, Genome Biology 7:R100; Jones T.R., Carpenter A.,
Golland P. (2005) *Voronoi-based segmentation of cells on image manifolds* (CVBIA, LNCS 3765) —
the "Propagation" method. Otsu N. (1979) for thresholding.

- **Nuclei** (`IdentifyPrimaryObjects` equivalent): Gaussian smoothing, global Otsu threshold
  (two-class), hole filling, declumping by intensity with a minimum-diameter based suppression,
  watershed; discard objects outside the typical-diameter range and touching the border (toggle).
- **Cells** (`IdentifySecondaryObjects`, Propagation): grow each nucleus outward over a cytoplasm
  image = RFP + GFP (sum, smoothed), limited by an Otsu foreground mask of that image; propagation
  regularisation `λ` default 0.05 (CellProfiler default). Cells without a nucleus are not created.
- **No nuclear channel**: the user clicks inside a cell → a single-seed propagation from the click on
  the same cytoplasm image, bounded by the foreground mask and a max radius (default 45 µm = 3 × the preset's
  typical nucleus diameter of 15 µm; the pipeline's 8–40 µm is the accepted *range*, 15 µm the typical value); or draws a polygon / freehand outline. auto-QC itself
  requires user-drawn cells, so this mode is a faithful baseline. This mode is Odak's own and is not
  part of the CellProfiler IoU gate (it is covered by synthetic tests).
- **Pinned reference**: CellProfiler **4.2.8**, pipeline `Tests/Fixtures/analysis/cells.cppipe`
  committed with these settings: nuclei — IdentifyPrimaryObjects, typical diameter 8–40 µm (converted to
  px per image), Otsu two-class global, threshold smoothing scale 1.3488, correction factor 1.0, bounds
  0–1, declump by Intensity, dividing lines by Intensity, fill holes after both, discard border objects
  on; cells — IdentifySecondaryObjects, Propagation, λ 0.05, Otsu two-class global on the cytoplasm
  image, fill holes on. Cytoplasm image = (RFP/max(RFP) + GFP/max(GFP)) / 2, Gaussian σ = 1 px — Odak
  computes the same image.

### Z

v1.1 analyses one slice: the slice currently shown (default) or a chosen slice per series in batch
(default: middle slice = slice ⌈n/2⌉ in 1-based UI numbering, e.g. 4 of 8; option: "slice with the highest RFP focus score" = max variance of Laplacian).
Data structures carry `z` per spot and per cell so a 3D mode can be added later without format changes.

## User experience (design boards required before implementation)

New boards on the existing design canvas, same visual system:

1. **Analyze tab** in the inspector (4th tab after Channels · Info · Export): channel roles (Nuclei,
   RFP, GFP — auto-guessed from LUT/names, editable), experiment preset picker, parameters
   (`spotSize` µm, `peakNstd`, `redMinimumSD`, `rThresh`) with plain-language labels and ⓘ help, live
   preview toggle, **Analyze** button, progress, last-run summary.
2. **On-image result**: cell outlines with numbers, puncta markers (yellow ring / red ring / grey ×
   for black), legend chip; hover a cell → tooltip with its counts; visibility toggles. Works with the
   existing zoom/pan and the clipping overlay off.
3. **Cell editing**: select, delete, merge, split (draw a line), add (click or draw); counts update
   immediately; undo/redo via the existing named undo ("Undo Delete Cell").
4. **Ratio threshold helper**: histogram of red/green ratios of detected spots with a draggable
   `rThresh` line; spots recolour live.
5. **Results window**: per-cell table (file, series, slice, cell #, area µm², yellow, red-only, black,
   total, yellow/red ratio), per-series summary rows, simple bar/dot chart per series or per condition
   label, **Export CSV**, copy to clipboard. Condition labels: editable per series; default = the series name with a trailing copy index
   removed ("rfp gfp lc3 2" → "rfp gfp lc3"), so replicate series group together.
6. **Methods sheet (ⓘ)**: steps, parameter values, Odak version, references, **Copy methods text**.
7. **Batch analysis**: reuse the batch-export selection grid and job queue; one combined table.
8. **States**: no nuclear channel (switch to manual cells), no RFP/GFP role, saturated pixels in
   analysed channels (warning with %), zero puncta, slice out of focus (low focus score warning).

While **Max projection** is selected, Analyze is disabled with the hint "Analysis runs on a single
slice — switch to Slice" (one-click switch).

Commands (registry, menus, ⌘K): Analyze Puncta… (⌥⌘A), Show Results, Copy Methods Text, Export
Results CSV…, Delete/Merge/Split Cell, Toggle Analysis Overlay.

## Data, storage, outputs

- **Presets**: named parameter sets (+ channel roles) stored in Application Support; one default
  "Tandem LC3 (SP8 40x)". Each analysis records the preset name and the full parameter values.
- **Per-series analysis state** (cells incl. user edits, spots, parameters, slice, Odak version) saved
  in the existing sidecar under a new optional key; old sidecars remain readable (sidecar is already
  lossy-decoding). Raw data never changes.
- **CSV**: UTF-8, comma, header block of `# key: value` lines (Odak version, method references,
  parameters, preset, date), then one row per cell; optional per-spot CSV (x, y µm, class, ratio).
- **MCP tools** (registry): `analyze_puncta(document?, series?, slice?, preset?|params?)` → per-cell rows
  + summary; `get_analysis(document?, series?)`; `list_presets`; batch through `export_batch`'s job
  model as `analyze_batch` + `get_job` / `cancel_job`. 0-based indices as elsewhere.

## Architecture

- New SwiftPM target **`LIFAnalysis`** (pure Swift, no Accelerate in v1.1 — see Methods; no
  AppKit/SwiftUI; builds and tests on Linux): filters (median, Gaussian, DoG), Otsu, maxima finding, connected components,
  watershed/propagation, spot classification, CSV writer, methods-text generator. Inputs are raw planes
  from LIFKit (`LIFPlane`, zero-copy where possible); outputs are value types.
- `OdakCore`: `AnalysisService` actor (runs jobs, cancellation, caching per series+slice+params),
  sidecar extension, MCP tools, batch integration.
- `OdakUI`: Analyze tab, overlay layer (Core Animation/SwiftUI Canvas over the Metal view — no change to
  the compositor), results window, methods sheet, threshold helper.
- Performance targets on a 1024×1024, 3-channel 8-bit slice (Apple M1): full pipeline < 500 ms;
  parameter change re-classification < 50 ms (classification separate from detection); memory
  < 100 MB extra per open analysis.

## Validation

- **Reference fixtures** (committed): synthetic images (cells, nuclei, puncta with known positions and
  red/green ratios spanning `rThresh`) (owner decision 1: synthetic only).
- **Reference outputs are generated by CI, not by hand**: a `validate-analysis.yml` workflow (manual
  dispatch + on changes under `Sources/LIFAnalysis`) on ubuntu runs pinned **Fiji (ImageJ 1.54f)**
  headless with the pinned macro (wrapped in a tiny batch driver that feeds the fixture's cell ROIs and
  parameters and writes per-spot CSV), and **CellProfiler 4.2.8** headless with the committed pipeline,
  then compares to Odak's output (`odak-bench analyze` CLI on Linux). Reference CSVs are also committed
  so the regular CI compares without Fiji/CellProfiler; the validation workflow refreshes and diffs them.
- Gates: synthetic → exact counts; auto-QC → the equivalence gate above; CellProfiler → per-cell IoU
  ≥ 0.9 for ≥ 95 % of cells (nuclei and cells separately).
- If the team later provides hand-counted images, they become an additional regression test
  (report agreement; no hard gate until the owner sets one).

## Owner decisions (2026-12-08)

1. **Fixtures are synthetic only** (unpublished lab data stays private). Real-data checks run locally
   via `odak-bench analyze` on the owner's files; CI uses synthetic fixtures.
2. **First-use rThresh guidance**: a new preset starts at `rThresh` = 2 (macro default) and the first
   analysis with it opens the ratio helper on the current image for the user to confirm or adjust;
   confirmation is stored in the preset.
3. **Size gate raised to 5,000,000 B** stripped arm64 for v1.1 (analysis code + UI + strings,
   estimated +300–500 KB over ~3.65 MB).

## Split-channel view (owner request 2026-12-08, ships first in v1.1)

Show every visible channel in its own tile at the same time, plus a merged tile — the "Split View" of
ZEN/arivis and Icy's channel montage.

- **Toggle**: view mode Composite | Split in the toolbar (next to Slice | Max projection), View menu,
  ⌘K, MCP `set_view_mode(document?, mode: "composite"|"split", grayscale?, merge?)`.
- **Layout**: tiles for the visible channels in channel order, **merge tile last, on by default**
  (toggle "Merge", like ZEN's *Merged* tick box); auto grid (n tiles: 3 → 1×3, 4 → 2×2, 5–6 → 2×3,
  7–9 → 3×3); 2 pt gutters; label per tile (channel name + colour swatch); scale bar in the last tile.
- **Colour**: tiles in their LUT colours by default (as ZEN, arivis and Icy viewers do); **Grayscale**
  toggle turns single-channel tiles grey while the merge stays coloured (Icy behaviour; matches
  figure guidance that single channels read better in grey).
- **Sync**: one zoom/pan/Z/projection state for all tiles; a hover crosshair is mirrored in every tile
  and the pixel readout lists each channel's value. Double-click a tile → Composite with that channel
  solo. Unchecked channels leave the grid. Clipping and analysis overlays render per tile.
- **Rendering**: one Metal pass per tile from the same cached planes (no extra plane reads); tile
  rendering follows the existing latest-wins render path; idle CPU stays ≈ 0.
- **Export**: new layout option "Panel (as shown)" in single and batch export → one montage image with
  labels and scale bar, honouring Grayscale/Merge; raw-TIFF export unaffected.
- **Persistence**: view mode, Grayscale and Merge are per-document UI state (not in sidecars).
- Design board: `SplitView` (+ export callout) on the design canvas.

## Left to the builder

Internal algorithm structure, data types, caching strategy, Metal acceleration (only if CPU misses the
performance targets), exact layout within the approved boards.
