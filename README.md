<p align="center"><img src="docs/images/icon.png" width="128" alt="Odak icon"></p>

# Odak

Odak is a small, native macOS viewer for Leica LAS X `.lif` confocal files. It shows each series with
per-channel contrast, colour and visibility, scrubs through Z stacks or shows their maximum-intensity
projection, and exports what you see. Files are memory-mapped rather than read into memory whole; measured
numbers are in [Performance](#performance). An embedded MCP server lets AI agents such as Claude, Cursor or
Codex open files, adjust channels and take snapshots on your behalf. Everything runs locally.

- Series list with folders, search and thumbnails; acquisition metadata in the inspector.
- Per channel: show or hide, LUT colour, black and white points on a live histogram, gamma.
- Z bar with slice stepping, and a maximum-intensity projection over Z.
- Export as JPEG, PNG or 8-bit TIFF (composite or one file per channel, optional scale bar), or raw TIFF
  at the native bit depth with pixel size for ImageJ/Fiji.
- Display settings are remembered in a small sidecar file next to each `.lif` (`<name>.lif.odak.json`).
  The `.lif` itself is never modified.
- English and Turkish interface (Settings ▸ General ▸ Language).
- MCP server on `127.0.0.1` for AI agents, plus an `odak-mcp` stdio bridge for clients that start servers
  themselves (Claude Desktop).

<!-- SCREENSHOTS
## Screenshots

![Odak's main window](docs/images/main.png)

*The main window: series grouped by experiment, the composite image, per-channel contrast in the inspector and the Z bar.*

![Clipping overlay and a soloed channel](docs/images/clipping-solo.png)

*Clipping overlay (below min blue, at or above max red) with the green channel soloed.*

![The command palette](docs/images/palette.png)

*The ⌘K command palette: every command by name or MCP name, with its shortcut.*

![The batch export sheet](docs/images/batch-export.png)

*Batch export of three selected series.*

![Settings, Agents](docs/images/agents.png)

*Settings ▸ Agents: the MCP server's status and ready-to-copy snippets for Claude, Cursor and Codex.*
SCREENSHOTS -->

## Install

Odak needs macOS 14 (Sonoma) or later on an Apple silicon Mac.

1. Download **`Odak-arm64.zip`** from the latest
   [release](https://github.com/gunesbro/odak/releases/latest). (Development builds are the `Odak-arm64`
   artifact of each [CI run](https://github.com/gunesbro/odak/actions/workflows/ci.yml).)
2. Unzip it (double-click `Odak-arm64.zip`) and move **Odak.app** to your Applications folder.
3. The first time, open it like this. Odak is **ad-hoc signed and not notarized** (it has no Apple
   Developer ID yet), so macOS will not open it with a plain double-click.
   - **macOS 14:** right-click Odak.app ▸ **Open**, then click **Open** in the dialog.
   - **macOS 15:** double-click Odak.app and close the warning. Then go to **System Settings ▸ Privacy &
     Security**, scroll down to the message about Odak and click **Open Anyway**. Confirm with your password.

   From then on it opens normally. If you prefer the Terminal, `xattr -dr com.apple.quarantine
   /Applications/Odak.app` has the same effect.

## Use

- **Open a file:** File ▸ Open… (⌘O), drag a `.lif` onto the window or the Dock icon, or double-click it in
  Finder (Odak registers itself as a viewer for `.lif`). File ▸ Open Recent lists recent files.
- **Pick a series** in the sidebar. Use the search field to filter by name. ⌘[ and ⌘] go back and forward.
- **Channels:** ⌘1…⌘9 toggle channels. In the channel panel, drag the black and white points on the
  histogram, type exact values, change the colour, or set the gamma.
- **Z:** drag the Z bar at the bottom, or press ← and → while the image has focus.
- **Max projection:** press M (with the image focused) or use View ▸ Max Projection.
- **Solo:** ⌥-click a channel's checkbox, click its Solo button or press ⌥⌘1…⌥⌘9 to show that channel alone;
  do it again, click the "Solo" chip on the image or press Esc (image focused) to bring the others back.
- **Clipping:** press S (with the image focused), click the toolbar button or use View ▸ Show Clipping to paint
  pixels below min blue and at or above max red; the legend and channel cards show how many.
- **Palettes:** View ▸ Palette ▸ Publication-Safe Palette recolours the visible channels magenta, green, cyan
  (and yellow), which colour-blind readers can tell apart; RGB and greyscale are there too.
- **Undo:** every display change (visibility, colour, contrast, gamma, solo, palette) can be undone with ⌘Z and
  redone with ⇧⌘Z, per file. When a file opens without saved settings, its first series gets a one-time
  auto-contrast (0.1–99.9 %).
- **Zoom:** ⌘+ and ⌘−, ⌘0 to fit, ⌥⌘0 for actual size, or pinch on a trackpad. Two-finger scroll pans.
- **Export:** ⇧⌘E opens the export sheet, ⌥⇧⌘E exports the max projection, and ⌘E repeats the last
  export with the same settings. Defaults are set in Settings ▸ Export.
- **Batch export:** ⌘- or ⇧-click several series (or right-click a group ▸ Select All), then press ⇧⌘E or
  click "Export N Series…". Choose each series' own settings or the current one's for all, max projection,
  one slice or every slice per Z-stack, and add other .lif files or folders (File ▸ Batch Export…). The export
  runs in the background, two series at a time; the toolbar ring (⌥⌘E) shows progress, and when it is done
  offers Show in Finder and Retry Failed. ⌘E in multi-select repeats the last batch.
- **Metadata:** ⌘I shows objective, pixel size, Z step, lasers and other acquisition details.
- **Command palette (⌘K):** type part of any command's name (or its MCP name, e.g. `set_z`) and press ⏎; ↑↓
  move, Esc closes. Values can follow the name: `set_z 3` or "Go to Slice 3" shows slice 3 as numbered in the
  Z bar (1-based), `solo_channel 2` solos Ch2. Commands that need a value ask for it; ⇥ fills in the name. The
  palette also lists the file's other series and your recent files, and shows each command's shortcut.
- **Auto contrast:** ⇧⌘A (View ▸ Auto Contrast) stretches every channel to the 0.1–99.9 % percentiles.

## Connect an AI agent

Odak's MCP server starts with the app and listens on `http://127.0.0.1:7421/mcp` (Settings ▸ Agents shows
the status, lets you change the port or turn the server off, and has these snippets ready to copy).

**Claude Code** (terminal):

```sh
claude mcp add --transport http odak http://127.0.0.1:7421/mcp
```

**Claude Desktop** (`~/Library/Application Support/Claude/claude_desktop_config.json`). This uses the
bundled stdio bridge, which starts Odak in the background if it is not running:

```json
{
  "mcpServers": {
    "odak": {
      "command": "/Applications/Odak.app/Contents/MacOS/odak-mcp",
      "args": ["--port", "7421"]
    }
  }
}
```

**Cursor** (`~/.cursor/mcp.json`):

```json
{"mcpServers":{"odak":{"url":"http://127.0.0.1:7421/mcp"}}}
```

**Codex** (`~/.codex/config.toml`):

```toml
[mcp_servers.odak]
url = "http://127.0.0.1:7421/mcp"
```

Any other client that speaks MCP over Streamable HTTP can use `http://127.0.0.1:7421/mcp` directly. Agents
work on the files you open, and on files they open with `open_file`; each gets a window, so you can watch.

### MCP tools

| Tool | What it does |
|---|---|
| `list_documents` | Lists the open `.lif` files with their ids and which one is frontmost. |
| `open_file` | Opens a `.lif` by absolute path and returns its series and view state. |
| `list_series` | Lists a document's series: size, depth, frames, channels, pixel size, readability. |
| `select_series` | Shows another series (Z goes to the middle plane, projection resets). |
| `get_state` | Reads the view: series, Z, projection, zoom, clipping overlay, solo, undo/redo and every channel's settings. |
| `set_channel` | Changes one channel's visibility, colour, min/max or gamma. |
| `auto_contrast` | Sets min/max from histogram percentiles of what is shown (the current plane or the max projection). |
| `set_z` | Shows another Z plane (0-based). |
| `set_projection` | Switches between a single plane and the max projection. |
| `get_histogram` | Returns the 256-bin histogram of a channel as shown. |
| `get_snapshot` | Returns a PNG of what the viewer shows, downscaled to `max_px`. |
| `export_image` | Exports the current view as JPEG, PNG, TIFF or raw TIFF. |
| `get_metadata` | Returns acquisition metadata: objective, NA, pinhole, lasers, pixel size, date. |
| `solo_channel` | Shows one channel alone; the same channel again restores the previous visibility. |
| `set_overlay` | Turns the clipping overlay on or off (below min blue, at or above max red). |
| `apply_palette` | Recolours the visible channels: `rgb`, `publication_safe` (colour-blind safe) or `grey`. |
| `undo` | Undoes the last display-settings change of a document (the app's Edit ▸ Undo). |
| `redo` | Redoes the change `undo` last reverted. |
| `export_batch` | Exports many series (0-based indices or `"all"`, plus other files or folders) in the background; returns a job id. |
| `get_job` | Progress of a batch job: counts, and per series its status, files and any error. |
| `cancel_job` | Cancels a batch job; files already written stay complete and are listed (a series stopped partway keeps the slices it finished); no half-written file is left. |

## Build from source

Requirements: macOS 14+, Xcode 16 (Swift 5.10 or later). There are no third-party dependencies.

```sh
swift build            # debug build
swift test             # unit, render and MCP tests (Metal needed for the render tests)
swift run Odak         # run the app from the build folder
Scripts/make-app.sh    # build/Odak.app (arm64, stripped, ad-hoc signed) and build/Odak-arm64.zip
```

`Scripts/make-app.sh` also draws the app icon (`Scripts/make-icon.swift`), checks the signature with
`codesign --verify --deep --strict` and runs `Odak --self-check`, which loads the bundled resources and
compiles the Metal shader without showing a window. `LIFKit`, `LIFMCP` and the bridge also build and test
on Linux.

## Performance

Targets: open a 2 GB file in under 1 s; Z stepping at 60 fps (p95 ≤ 16 ms per step) for 1024² × 3
channels; under 400 MB resident memory after opening a 2 GB file; about 0 % CPU when idle.

`.github/workflows/perf.yml` (run by hand) generates a 2.26 GB synthetic file (60 series × 1024² × 3
channels × 12 Z, 8-bit) with `Scripts/gen-large-lif.swift` and measures it with `odak-bench`:

Measured 2026-12-07 by Perf run 47784112894 on a GitHub Actions `macos-15` runner. The runner is a
virtual machine ("Apple M1 (Virtual)", 3 cores, paravirtual GPU, disk cache purged before the run), so
these numbers are pessimistic; a real Apple silicon Mac is faster, especially on the GPU and on cold reads.
Real Leica files have not been measured yet.

| Metric (2.26 GB synthetic file) | Value | Target |
|---|---|---|
| Open (`ViewerState.open`) | 89 ms | < 1000 ms ✅ |
| Open → first image (cold disk, first Metal shader compile, auto contrast) | 2.9 s | |
| RSS after open | 23 MB | < 400 MB ✅ |
| RSS after showing the middle slice of all 60 series | 393 MB | < 400 MB ✅ |
| Z-step render latency, 200 steps p50 / p95 / max (not on-screen fps) | 12.8 / 24.9 / 49.0 ms | p95 ≤ 16 ms ❌ on this VM |
| Z-step render latency, first visit of a plane (p50 / max) | 30.1 / 40.7 ms | |
| Max projection, 12 slices (cold / cached) | 1.9 s / 18 ms | |
| CPU while idle for 5 s after a render | 0.03 % | ≈ 0 % ✅ |

Open → first image and the Z-step p95 miss their targets on this runner. Both are being looked at for a
1.0.x update; check them on a real Mac with `odak-bench` (see `docs/MANUAL-CHECKS.md`).

## Privacy and security

- The MCP server listens on the loopback interface (`127.0.0.1`) only. It rejects requests whose `Host` or
  `Origin` header is not local, so web pages cannot reach it. You can turn it off in Settings ▸ Agents.
- Odak makes no network connections of its own: no update checks, no telemetry, no analytics, no crash
  reporting.
- Files are only read. The only files Odak writes are your exports and the display-settings sidecar next to
  each `.lif` (which you can turn off in Settings ▸ General).
- The app is not sandboxed, so agents can open and export files wherever your user account can.

## Known limitations

- No time-lapse (T) playback and no tile-scan (mosaic) display yet: the first time point is shown.
- No measurements, annotations or 3D rendering (not planned for v1).
- `.lof` files (single-image LAS X exports) are planned for v1.1.
- Built and tested for Apple silicon only; Intel Macs are untested.
- Ad-hoc signed and not notarized: the first launch needs the steps under [Install](#install).

## Licence

MIT — see [LICENSE](LICENSE). Odak is an independent project and is not affiliated with Leica Microsystems; it contains no Leica code.
