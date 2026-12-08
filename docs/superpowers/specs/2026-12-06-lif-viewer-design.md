# Odak — LIF Viewer for macOS — Design

Date: 2026-12-06
Status: draft, awaiting owner approval

## Intent and why

The owner works with confocal images acquired on a Leica TCS SP8 (DMi8-CS
stand) and saved by LAS X as `.lif` files. Away from the microscope they use
LAS X only to: open a `.lif`, pick a series, switch channels on/off, adjust
contrast, move through Z-stacks (and take a maximum projection), and export
JPEGs for presentations/publications. LAS X is Windows-only and closed
source. The owner has an Apple-silicon Mac and wants a native Mac app that
does exactly this offline work, written from scratch (no LAS X code, no
reverse engineering of LAS X; the `.lif` format is publicly documented and
implemented by open-source readers such as Bio-Formats and readlif).

Second, equally important requirement: AI agents (Claude Desktop, Claude
Code, Cursor, Codex, etc.) must be able to connect to the running app and
perform the same operations the user can perform in the UI — "tell the AI
what you want, the AI connects to the program and makes the edits".

## Goals

1. Open `.lif` files of 1.5 GB and more instantly (no full load), list the
   series inside, show any series.
2. Per-channel: visible on/off, display colour (LUT), min/max (contrast),
   gamma; composite overlay of visible channels.
3. Z navigation: slider through slices; maximum-intensity projection over Z.
4. Export the current view as JPEG (primary), PNG and TIFF, optionally with
   a calibrated scale bar; export a single channel or the composite.
5. Embedded MCP server exposing every operation above, plus a way for the
   agent to see what it did (snapshot of the current view and current
   state), so agents can drive the app while the user watches.
6. Native macOS look and feel (SwiftUI), Apple silicon, macOS 14+.

## Non-goals (v1)

- Acquisition / controlling any microscope or camera.
- Time-lapse (T) and tile-scan (mosaic) display. The reader must still parse
  these dimensions so adding them later is UI work only.
- Measurements, annotations, 3D rendering, deconvolution, colocalisation.
- Writing `.lif` files. Opening formats other than `.lif` (TIFF/PNG viewing
  can come later).
- Intel Macs (should compile, but not tested or shipped).
- Batch/headless export without the app running (a CLI sharing the core
  package is a planned follow-up, not v1).

## Anti-goals

- Reproducing LAS X code or assets in any form. Behaviour is specified from
  the owner's description and public format documentation only.
- Loading whole files into RAM. A 2 GB file must open on an 8 GB Mac.
- Lossy display pipeline: contrast/gamma are applied to raw data at render
  time; the raw data is never modified.

## Constraints and known data

Verified from a real file (`20261201_sample experiment.lif`, 192 MB, 29
series):

- LIF container: magic `0x70`, header block with UTF-16LE XML, followed by
  memory blocks (each: `0x70`, length, `0x2a`, int64 size, `0x2a`, name).
  XML `Element` tree with `Data/Image/ImageDescription` holding `Channels`
  and `Dimensions`; `Memory` element names the block and its size.
- Channels are planar (per-channel `BytesInc`), 8-bit (`Resolution="8"`),
  `ChannelTag=0` (grey) with `LUTName` Blue/Green/Red. Three channels per
  series. Dimensions: DimID 1 = X, 2 = Y (1024 or 512), 3 = Z (5 slices in
  Z-stack series; absent in single-plane series). Physical `Length` in
  metres per dimension gives pixel size and Z step.
- Metadata of interest for display/export: series name, objective name,
  magnification, NA, zoom, pinhole, lasers, bit depth, pixel size, Z step.
- Owner's files: ≥3 channels, ≥5 Z slices, 1.5 GB+. No T or tiles yet.
- Reader must also handle 12/16-bit (`Resolution` 12/16, 2 bytes/sample),
  RGB channels (`ChannelTag` 1–3), and arbitrary dimension order via
  `BytesInc`, so future files open.

## Approaches considered

### How to build the app

1. **Native Swift/SwiftUI + Metal, from scratch (chosen).** Own `.lif`
   reader in Swift, Metal for compositing. Best Mac integration, smallest
   binary, no licensing constraints, full control over the MCP surface.
   Trade-off: more code to write than reusing an existing viewer.
2. Fork DM Imaging (C++20/Qt 6, has a `.lif` viewer). Faster start, but
   Qt look, PolyForm Noncommercial licence, and bolting an MCP server onto
   a foreign codebase. Rejected by owner ("sıfırdan yapalım").
3. Run LAS X in a Windows-on-ARM VM (Parallels/UTM). Zero code, exact LAS X,
   but not native and no agent integration. Kept as a fallback the owner
   can use any time; not this project.

### How agents connect

- **A. MCP server embedded in the app (chosen).** Streamable-HTTP MCP
  endpoint on `127.0.0.1` while the app runs; any MCP client adds it with a
  URL. Edits appear live in the window. Single code path with the UI.
- B. Separate CLI tool that reads `.lif` itself. Works with the app closed,
  but the agent cannot see the screen and two render paths can drift.
  Planned later as a thin CLI over the same core package.
- C. AppleScript/Shortcuts only. Fragile, pixel-blind. Rejected.

Owner chose MCP over CLI explicitly.

## Decided design

### Architecture (three targets in one Swift package + app)

- `LIFKit` (Swift package, no UI): `LIFFile` (mmap via `Data(contentsOf:
  options: .alwaysMapped)` or `mmap`), XML parse into `LIFSeries` models,
  `plane(series:channel:z:t:)` returning a view onto mapped bytes, metadata
  accessors. Pure, testable, usable by a future CLI.
- `LIFRender`: Metal compute/fragment pipeline that takes N channel planes
  (8/16-bit textures), per-channel `(visible, colour, min, max, gamma)`, and
  produces the composite (additive blend, clamped). Max projection is a
  compute pass over Z producing a per-channel max plane that then goes
  through the same composite. Export renders the same pipeline to an
  offscreen texture → `CGImage` → JPEG/PNG/TIFF via ImageIO.
- `Odak.app` (SwiftUI, document-based `FileDocument` for `.lif`):
  - Left: series list (name, dimensions badge, thumbnail lazily rendered).
  - Centre: image canvas (Metal view) with zoom/pan, pixel-size-aware
    scale bar overlay, cursor readout (x, y, per-channel intensity).
  - Right: channel panel — one row per channel: checkbox, colour swatch
    (preset LUTs: red, green, blue, cyan, magenta, yellow, grey, plus
    custom), min/max range slider with live histogram, gamma slider,
    "auto" button (percentile stretch, builder picks 0.1–99.9 %).
  - Bottom: Z slider with slice index and µm position; "Max projection"
    toggle; (T slider appears only if T > 1, disabled in v1).
  - Metadata inspector (toggle): objective, NA, zoom, lasers, pixel size,
    Z step, bit depth, acquisition date.
  - Export sheet: format (JPEG quality slider, PNG, TIFF 8/16-bit), what
    (composite / each visible channel separately), scale bar on/off and
    length, output size (1× or 2×), destination. Default: JPEG, quality
    90, composite, scale bar on.
  - Menu bar / keyboard: ⌘O open, ⌘E export, ⌘1…⌘9 toggle channel n,
    ←/→ Z slice, M max projection.
- `LIFMCP`: MCP server inside the app process (Swift MCP SDK or a small
  hand-written streamable-HTTP JSON-RPC implementation if the SDK is
  unsuitable; builder's call). Listens on `127.0.0.1`, default port 7421,
  configurable in Settings; shows the connection URL and a copy button in
  Settings, and shows connected-client indicator in the toolbar. Bound to
  loopback only; no auth in v1 (local-only), with a toggle to disable.

### MCP tool surface (v1)

All state-changing tools act on the front-most document (or a `document`
id when several are open) and are mirrored instantly in the UI.

- `list_documents()` → open files with ids.
- `open_file(path)` → opens a `.lif`, returns document id and series list.
- `list_series(document)` → id, name, X, Y, Z, T, channels (name, LUT,
  bit depth), pixel size, Z step.
- `select_series(document, series)`.
- `get_state(document)` → current series, Z, projection mode, per-channel
  settings, zoom.
- `set_channel(document, channel, visible?, color?, min?, max?, gamma?)`.
- `auto_contrast(document, channel | "all", low_pct?, high_pct?)`.
- `set_z(document, z)`; `set_projection(document, "none" | "max")`.
- `get_histogram(document, channel)` → 256-bin histogram of current plane.
- `get_snapshot(document, max_px?)` → PNG (base64 image content) of the
  current rendered view, so the agent can see the result.
- `export_image(document, path, format, quality?, scale_bar?, channels?,
  scale?)` → writes file, returns path and size.
- `get_metadata(document, series)` → acquisition metadata.

Resources: `lif://{document}/{series}/metadata` for read-only browsing.

### Behaviour details decided

- Opening: parse header only; thumbnails rendered lazily in background.
- Default display when a series opens: all channels visible, LUT from
  `LUTName` (fallback: red/green/blue by index), min 0, max = bit-depth max,
  gamma 1. Settings persist per series for the document session; an
  optional sidecar `name.lif.odak.json` stores them across sessions
  (never writes into the `.lif`).
- Max projection is computed over all Z of the series for the visible
  channels; cached per series until settings change.
- Scale bar: default length chosen automatically (1-2-5 sequence) to be
  roughly 1/8 of the image width; white with black outline, bottom-right,
  length label in µm.
- JPEG export uses sRGB, quality 90 default, metadata (series name,
  objective, pixel size) written in EXIF/XMP description.

### Non-functional

- Owner priority: smallest possible binary, best possible performance, no
  freezes or stutter, optimal CPU and RAM. Concretely: nothing blocking on the
  main thread, bounded GPU/CPU caches by byte cost, per-chunk GPU uploads,
  zero third-party dependencies, measured with Instruments before release.

- Open 2 GB file in < 1 s; Z slider at 60 fps for 1024² × 3 channels.
- Memory: resident set bounded by mapped pages in use, not file size.
- Tests: `LIFKit` unit tests against a small synthetic `.lif` generated by
  the test suite and a smoke test against a real file path if present;
  render tests compare known pixels; MCP tests call tools via HTTP.
- Code signing: ad hoc for now; the owner opens via Privacy & Security.

### Decisions from the builder check (author's calls)

- **Clients and stdio bridge.** Besides the HTTP endpoint, ship a tiny
  `odak-mcp` stdio bridge executable inside the app bundle
  (`Contents/MacOS/`). It launches the app if it is not running, waits for
  the port, and forwards stdio ⇄ HTTP. This makes Claude Desktop and any
  stdio-only client work with a one-line config, and lets an agent start the
  app. Settings shows both the URL and the ready-made JSON snippets.
- **16-bit TIFF = raw data export.** Export has two modes: *Rendered*
  (JPEG/PNG/8-bit TIFF; what you see, sRGB, scale bar optional) and *Raw
  data* (TIFF, native bit depth, one file per channel or one multi-page
  file, pixel size and Z step in TIFF resolution tags + ImageJ-compatible
  description, no scale bar, no contrast applied). Raw export covers the
  Fiji/QuPath workflow. "Each visible channel separately" in Rendered mode
  defaults to greyscale (journal convention) with a "tinted with LUT"
  checkbox.
- **Export vs snapshot.** `export_image` and the export sheet always render
  the full plane at native resolution (1×) or 2×, regardless of zoom/pan;
  the scale bar is computed for the full image. `get_snapshot` returns the
  viewport as the user sees it (zoom, pan, overlays), downscaled to
  `max_px`. A later "export visible region" option is allowed but not v1.
- **Sandbox off, ad hoc signed, personal use.** No App Sandbox in v1, so
  MCP `open_file`/`export_image` paths, the sidecar next to the `.lif`, and
  the loopback listener all work without entitlements. If the app is ever
  notarised or shared, revisit: security-scoped bookmarks and sidecars in
  Application Support. The loopback server validates `Host`/`Origin`
  headers to block browser-based cross-site requests.
- **Test files.** A real 192 MB SP8 file (29 series, 3×8-bit, Z=5) is
  available to the builder. The owner will provide one 1.5 GB+ file for
  the performance targets before the performance milestone; until then
  those targets are unverified and a synthetic large-file generator is part
  of the test tooling. No 12/16-bit file exists yet; that path is covered
  by synthetic tests only.


### Localization (owner request, 2026-12-06)

- UI language: **English is the default.** Turkish is the first additional
  language. All user-facing strings go through a String Catalog
  (`Localizable.xcstrings`); no hard-coded UI strings in views.
- Settings has a Language picker: *System* (follow macOS, default), *English*,
  *Türkçe*; changing it applies without relaunch where SwiftUI allows
  (re-root the scene with the chosen `Locale`), otherwise after relaunch with
  a note. MCP tool names/arguments stay English; tool error messages are
  English (agents read them).
- Design canvas (`Odak UI tasarımı`) carries a `lang` tweak (en/tr) mirroring
  this.


### Power-user UX (owner request, 2026-12-06: "match scientific viewers, beat them on UX")

In v1:
- **Saturation/clipping overlay**: toggle (`S`, toolbar button, MCP `set_overlay(clipping: Bool)`) that paints pixels below `min` in blue and at/above `max` in red for visible channels, rendered in the compositor (no CPU pass).
- **Colour-blind-safe palettes**: palette presets in the channel colour menu and a global "Publication-safe palette" command that maps channels to magenta/green/cyan (3 ch) or magenta/green/cyan/yellow (4 ch) instead of red/green/blue; `LUTPreset` already has the colours.
- **Command palette (⌘K)**: fuzzy search over every command (menus, channel toggles, projection, export presets, open recent series) — the same registry the MCP tools are generated from, so human and agent surfaces never drift.
- **Channel solo**: ⌥-click a channel checkbox (or `⌥⌘1…9`, MCP `solo_channel`) shows only that channel; repeat restores the previous visibility set.
- **Zero-friction open**: dropping/opening a file selects the first series, applies per-channel auto-contrast (0.1–99.9 %) once unless a sidecar exists, no dialogs.
- **Undo/redo** (⌘Z/⇧⌘Z) for every display-settings change, per document; raw data is never touched.

v1.1 (not in this plan): named display presets applied across series/files; side-by-side compare with linked zoom/pan.

### File formats (owner question)

- `.lif` is v1. **`.lof`** (Leica Object File — one image per file, same block structure as a LIF memory block with its own XML) moves to v1.1: the owner has no sample file (2026-12-06); it is small work because the container and XML parsers are shared.
- LAS X **TIFF export folders** (`<series>/MetaData/*.xml` + `.tif`), which the owner already has many of, and **`.xlef`/`.xlif`/`.xlcf`** project files (XML indices pointing at `.lof` files) are v1.1 candidates; **OME-TIFF** reading is v2.


### Export destination and batch export (owner request, 2026-12-06)

- **Destination**: the export sheet has a Destination pop-up (Desktop, same
  folder as the .lif, 3 recent folders, Choose… → `NSOpenPanel` for a folder),
  a file-name template with tokens `{series}`, `{channel}`, `{mode}`, `{date}`
  and live preview, and an "If file exists" policy (add number / replace /
  skip). Last destination and template persist in `UserDefaults`.
- **Batch export**: multi-select series in the sidebar (⌘/⇧-click, "Select
  all in group"), or File ▸ Batch Export… to add other .lif files/folders.
  Options as single export plus a settings source: each series' own saved
  display settings (sidecar / session) or apply the current series' settings
  to all (channel-count mismatches fall back to defaults with a warning).
  Runs in the background with bounded concurrency (2 series at a time,
  one plane per series in memory), never blocks the UI, shows a non-modal
  progress panel (per-item status, overall progress, ETA, pause/cancel),
  ends with "Show in Finder" and "Retry failed". MCP: `export_batch(document?,
  series: [Int] | "all", files?: [path], destination, template, …same options)`
  returning a job id, plus `get_job(id)` and `cancel_job(id)`.


### Findability and ease of use (owner request, 2026-12-06)

- Every command is reachable from the menu bar (with its shortcut), the ⌘K
  palette, and a toolbar button or context menu, under one consistent name
  taken from the command registry (Task 15). macOS Help ▸ Search then finds
  menu items for free.
- Context menus exist on series rows (Open, Export…, Export Max Projection…,
  Copy Name, Show in Finder, Select All in Group) and on channel cards (Solo,
  Hide Others, Reset, Auto Contrast, Colour ▸, Copy/Paste Settings).
- Icon-only controls have tooltips with the name and shortcut, and
  accessibility labels.
- The empty state teaches three things (drop a file, ⌘K, connect an agent)
  and can be dismissed. There is no modal onboarding.
- Undo is always available and named ("Undo Gamma Change"), so exploring is
  safe.
- Acceptance check (Task 9/13): each core task is findable in ≤ 2 clicks or
  one shortcut from a cold start.


### UX decisions confirmed by the owner (2026-12-06)

1. Single-key shortcuts (`M` max projection, `S` clipping) work only while the
   viewport has keyboard focus.
2. `{mode}` in file-name templates expands to `MIP` (projection), `z03`
   (1-based slice, zero-padded to the stack's digit count) or empty for
   single-plane series; adjacent separators collapse.
3. "Apply current settings to all" matches channels by index; series with
   fewer/more channels use defaults for unmatched channels and are flagged.
4. In multi-select the toolbar Export button reads "Export N Series…" and
   shares ⇧⌘E with Export…; ⌘E re-exports with the last settings.
5. The Z bar is hidden in multi-select.
6. Recent files/folders and error texts come from real data at runtime.
7. Language lives only in Settings ▸ General (removed from Settings ▸ Agents).

Reference design: Design canvas https://claude.ai/artifact/GD7KEVUnwfT3G5TTyg8srJ
(Main, Export, ExportDestinationMenu, BatchSelect, BatchExport, BatchProgress,
BatchDone, EmptyState, Loading, ClippingSolo, InfoTab, ErrorStates, MenuBar,
Settings (Agents), SettingsGeneral, Palette). Batch progress UI: toolbar
progress ring + popover (Safari-downloads pattern), never a modal.


### Implementation deviations ruled by the owner (2026-12-07)

Accepted as built: no laser line on channel cards (no laser→channel mapping in
the file); channel names "Ch1…" (no dye names in the file; renaming is v1.1);
no export size estimate; gamma detent at the true 1.0 position; ↑/↓ steps in
numeric fields (←/→ move the caret); no ⇧⌘O on Choose…; destination-menu
snapshot drawn as a list; "Remember display settings" off = neither read nor
write, fixed per document for its lifetime; Composite off shows the first
visible channel alone; Export Max Projection… switches the view to MIP first;
Info tab Date row; ⌘E failures shown as a toast (no prior export → sheet).

Changes requested (Task 9c):
- "Embed metadata" becomes a real toggle (`ExportOptions.embedMetadata`,
  default on).
- Settings gains an **Export** tab: default format, quality, size, channels,
  scale bar, naming template, conflict policy, default folder.
- The default export folder is fixed (set in Settings); the export sheet's
  Destination menu lists it, "Same folder as the .lif", up to 3 recent
  folders, and Choose…; using a folder adds it to recents but never changes
  the default.
- The inspector Export tab (quick presets + destination + More Options…) is
  kept and drawn on the design canvas for reference.

Binary size target applies to the Apple-silicon (arm64) build, stripped.
Owner ruling (2026-12-07): the stripped arm64 `Odak` gate is raised from
3.5 MB to 4,000,000 bytes after batch export and the final-review fixes
(3,551,408 B at the time); UI-side targets build with `-Osize`.
Owner ruling (2026-12-08): gate raised to 5,000,000 bytes for v1.1 (analysis).

## Left to the builder

- Swift MCP library choice vs hand-written JSON-RPC over HTTP.
- Exact Metal pipeline layout, texture formats, histogram computation
  (GPU vs CPU).
- Thumbnail size and caching strategy.
- Settings UI layout details; app icon.
- Error handling for truncated/corrupt files (must not crash; show which
  series failed).

## Open questions resolved with the owner

- Which Leica software: LAS X confocal, offline use only.
- Hardware: TCS SP8 / DMi8-CS (from file metadata).
- Export format: JPEG primary; PNG/TIFF added as owner's "yes" plus
  builder's recommendation for lossless.
- Agent integration: MCP, embedded in the app (owner chose MCP over CLI).
- Build from scratch, native Swift (owner's choice).
