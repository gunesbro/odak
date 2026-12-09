# Manual checks for the first run on a Mac

CI cannot test these: it has no display, mouse or trackpad, and no real Leica file. Work through them in
order on the first `Odak-arm64` build. You need a real `.lif` (ideally the 1.5 GB+ project), Fiji, and
Claude Code or Claude Desktop. Note each result. Anything other than the expected result is a bug report.

This list merges the open manual items from the Task 7, 9a, 9b and 12 reviews, plus the packaging checks
from Task 13.

## Install and launch

1. **First launch.** Unzip `Odak-arm64.zip`, move Odak.app to Applications and open it as the README
   describes (right-click ▸ Open on macOS 14; Privacy & Security ▸ Open Anyway on macOS 15).
   *Expected:* after confirming once, Odak opens with the empty-state window. Later launches need no
   confirmation.
2. **Icon and name.** Look at the Dock, Finder and ⌘-Tab.
   *Expected:* the dark rounded-square icon with three coloured glows and a focus ring, named "Odak".
3. **Signature (optional, Terminal).** Run `codesign -dv /Applications/Odak.app`.
   *Expected:* `Identifier=app.odak.Odak`, `Signature=adhoc`, flags include `runtime`.

## Opening files

4. **Finder double-click.** Double-click a `.lif` in Finder. If another app owns `.lif`, use Get Info ▸
   Open with ▸ Odak ▸ Change All first.
   *Expected:* Odak opens the file in a window; Finder shows "Leica Image File" as the kind.
5. **Open panel and typing.** Press ⌘O, type a path or a name in the panel's search field.
   *Expected:* the letters go into the panel; no viewer shortcut fires (M, ←, → do nothing to the image).
6. **Drag and drop.** Drag a `.lif` onto (a) the empty-state window, (b) a viewer window, (c) the Dock
   icon. Then drag two files at once.
   *Expected:* each file opens in its own window; a file that is already open is brought to the front, not
   opened twice.
7. **Shortcuts after opening.** Right after a file opens, click the image once, then press →, ←, M.
   *Expected:* → and ← step Z, M toggles the max projection. With the sidebar search field focused, the
   same keys type into the field instead.

## Viewing

8. **Gestures and zoom.** Pinch, two-finger scroll, ⌘+, ⌘=, ⌘−, ⌘0, ⌥⌘0.
   *Expected:* pinch zooms around the pointer, two-finger scroll pans, ⌘= behaves like ⌘+, ⌘0 fits,
   ⌥⌘0 shows actual size. Magnified pixels stay square (no smoothing).
9. **Z scrubbing.** Drag the Z bar quickly back and forth on a 1024² × 3-channel series.
   *Expected:* smooth, no visible stutter; the Z label follows; the pixel readout updates.
10. **Native tabs.** Open two files, then Window ▸ Merge All Windows. Switch tabs, then close one tab.
    *Expected:* each tab keeps its image when you switch back; closing a tab leaves the other tab's image
    and settings intact.
11. **Channel handles.** On a channel's histogram, drag the black and white points; hold ⌥ while dragging;
    double-click a handle.
    *Expected:* dragging feels direct; ⌥ moves in finer steps; double-click resets that handle.
12. **Keyboard in the channel panel.** Focus a handle and press ←/→; click into the min/max/gamma fields and
    press ↑/↓.
    *Expected:* handles move by one step; ↑/↓ in a field changes its value (if they do nothing in fields,
    note it: it is the open `onKeyPress` question from Task 9b).
13. **Colour panel.** Pick a custom channel colour and drag around the colour wheel.
    *Expected:* the image updates continuously while dragging, not only on release.

## Exporting

14. **Export sheet and folder picker.** ⇧⌘E, then choose a destination folder from the sheet.
    *Expected:* the Open panel appears stacked on the sheet; after choosing, the sheet is still there with
    the folder filled in.
15. **Export and toast.** Export a JPEG, then press ⌘E.
    *Expected:* a toast confirms each export without covering the image controls; ⌘E repeats the last
    export without opening the sheet; the files appear in the folder.
16. **Raw TIFF in Fiji.** Export "Raw data" TIFF and open it in Fiji (Image ▸ Properties).
    *Expected:* native bit depth, pixel width/height in µm equal to the pixel size Odak shows in the
    inspector.

## Settings and persistence

17. **Quit flush.** Change a channel's colour and range, then press ⌘Q within half a second. Reopen the
    file.
    *Expected:* the changed settings are back; `<name>.lif.odak.json` sits next to the file; the `.lif`
    is unchanged (same size and date).
18. **Live language switch.** Settings ▸ General ▸ Language ▸ Türkçe, then back to English.
    *Expected:* menus, sidebar, inspector and sheets switch immediately, without relaunching.
19. **Turkish truncation.** In Turkish, look at the export sheet, every Settings tab, the sidebar footer,
    the Z bar and the inspector.
    *Expected:* no clipped or truncated labels ("…") and no overlapping controls.

## Agents (MCP)

20. **Claude Code.** Run `claude mcp add --transport http odak http://127.0.0.1:7421/mcp`. Ask Claude to
    open your sample, hide channel 1, set the max projection and export a JPEG to a folder.
    *Expected:* each step shows in Odak's window as it happens; the sidebar indicator shows one connection;
    the JPEG appears in the folder.
21. **Claude Desktop with Odak not running.** Quit Odak. Add the Claude Desktop snippet from the README (or
    Settings ▸ Agents), restart Claude Desktop and ask it to list the open documents.
    *Expected:* Odak starts in the background and the tool call answers (an empty list); later calls work.

## Resources

22. **Idle and memory with the real file.** Open the 1.5 GB+ file, step through a few series, then leave Odak
    alone for a minute with Activity Monitor open.
    *Expected:* CPU near 0 % while idle; Memory under 400 MB; the file opened in under a second.

## Quitting during an export

23. **Quit while a batch runs.** Start a batch export of many series into an empty folder, then press ⌘Q.
    *Expected:* an "Export in progress" alert (Turkish: "Dışa aktarma sürüyor"). Cancel keeps Odak and the job
    running. Quit Anyway closes Odak within about 2 seconds; in Terminal, `ls -a` in the folder shows only
    finished images and no `.odak-export-…` folder.

# Manual checks for v1.1 (analysis)

CI checks the algorithms against ImageJ and CellProfiler on synthetic images, and the UI with snapshots. It cannot
tell you whether the analysis is right for real microscope data, how it feels, or how it reads in other
programs. Do these on a real Mac with a real tandem mRFP-GFP-LC3 `.lif` (ideally one with a nuclear channel and a
29-series file for the performance check), on the release build. Note each result; anything else is a bug report.

## One series

24. **Analyse a series.** Open the file, pick a series, find the slice where the cells are in focus, open the
    Analyze tab, check the channel roles, press Analyze Puncta… (⌥⌘A).
    *Expected:* the channel roles are the right ones; the result appears within a few seconds; cell outlines are
    numbered and puncta have yellow, red or grey markers; the tab shows the last run's summary. With the max
    projection selected, Analyze is disabled and offers the switch to a single slice.
25. **Overlay against the image.** Zoom in on several cells. Press A (image focused) to hide and show the
    overlay; hover cells; step to another slice and back.
    *Expected:* markers sit on the puncta you see; outlines follow the cells; hover shows that cell's counts;
    the numbers do not change when you change contrast, gamma or colours. Count a few cells by eye, compare and
    note any systematic difference (missed dim puncta, merged neighbours, cells that are too big).
26. **Edit a cell and undo.** Edit Cells; delete one cell, merge two, split one, add one by click and one by
    drawing, drag a handle. Undo each step with ⌘Z, redo with ⇧⌘Z.
    *Expected:* counts update at once; the Edit menu names each step ("Undo Delete Cell" …); after undoing
    everything the table is as it was. Quit and reopen the file: the edited analysis is still there.
27. **No nuclear channel.** Analyse a series (or an image with that channel hidden by role) without nuclei.
    *Expected:* the tab says cells must be marked by hand; Click to Outline and Draw make cells; counting works.
28. **Threshold helper.** Press Adjust… next to the red/green threshold, drag the line.
    *Expected:* the histogram shows the ratios of the detected puncta; spots change between yellow and red-only on
    the image as you drag; a new preset opens the helper once and remembers that you confirmed it; a second
    series with the same preset does not ask again.
29. **Parameters and presets.** Change spot sensitivity and the dim-spot cutoff; duplicate and save a preset;
    pick the built-in preset again.
    *Expected:* the slice is recounted shortly after each change; bad values (0, text) are refused with a
    message; the preset appears in the menu and keeps its values after relaunching.
30. **Warnings.** Analyse a saturated or out-of-focus slice if you have one.
    *Expected:* a warning with the percentage or the focus hint, which also appears in the CSV header.

## Results

31. **Results window.** Show Results (⌥⌘R) after analysing several series. Sort by each column, extend the
    selection, change a condition label, switch the chart between dots and bars and between condition and series.
    *Expected:* sorting works and keeps the series/condition grouping; the condition edit regroups the rows;
    the chart matches the table.
32. **Copy.** Select rows, press ⌘C, paste into Numbers or Excel.
    *Expected:* tab-separated columns with a header, numbers land in separate cells as numbers.
33. **CSV in Excel with a Turkish locale.** Set the Mac's region to Turkey (or use a Turkish Excel), export the
    CSV with and without the spots file, and open both by double-click and via Data ▸ From Text/CSV.
    *Expected:* the columns split correctly (the file is comma-separated, UTF-8, decimal point), `CellArea_µm2` and
    Turkish characters in series names are intact, numbers are numbers and not dates or text; the `# …` header
    lines come first and do not break the table (note how Excel shows them and whether the import wizard is
    needed). Also open it in Numbers and, if you use it, R or Python (`pandas.read_csv(comment="#")`).
34. **Methods text.** Open the Methods sheet and press Copy Methods Text; paste into a document.
    *Expected:* the paragraph names Odak's version, the slice, every parameter, the preset, the cell method, the
    number of manual edits and the references (Singh, Ball & Ganley 2020; CellProfiler); read it for mistakes
    and for sentences you could not put in a paper.
35. **Compare with Fiji (once).** Run the original auto-QC counter macro in Fiji on one series with the same
    cell outlines and parameters, and compare the per-cell counts with Odak's.
    *Expected:* same or nearly the same counts. Report differences with the series and the parameters.

## Batch and MCP

36. **Batch analysis.** Select 6–10 series, Analyze N Series…, try each slice choice; open the toolbar ring and
    pause, resume and cancel one run.
    *Expected:* runs in the background (you can keep browsing); progress and time left are shown; pause holds,
    resume goes on, cancel keeps the series already finished; a series that fails (for example one without
    nuclei) is listed with a reason and the others finish; with "Open Results when done" the results window
    opens with one combined table.
37. **Already-analysed series.** Edit cells in one series, then run a batch that includes it.
    *Expected:* the edited cells are kept and the puncta recounted inside them; undo restores the earlier
    analysis; the other series are counted fresh.
38. **Quit during a batch.** Press ⌘Q while a batch analysis runs.
    *Expected:* Odak asks before quitting; finished series are saved when you quit anyway.
39. **MCP.** From Claude Code or Claude Desktop: `list_presets`, then `analyze_puncta` on a series, `get_analysis`
    (with and without spots), then `analyze_batch` with `series: "all"`, `get_job` while it runs and `cancel_job`.
    *Expected:* the window shows the analysis as it is made; the numbers equal the app's (Show Results); 0-based
    indices; `analyze_puncta` on a max projection is refused with a clear message; `get_state` shows the
    analysis summary.

## Split view

40. **Split channels.** ⌥⌘G on a 3-channel series: toggle Grayscale, Merge and Labels, zoom, pan, step Z,
    switch to the max projection, hover the image, double-click a tile, hide a channel. Then Export ▸ Channels ▸
    Panel (as shown), and analyse a series in split view.
    *Expected:* all tiles move together; the hover crosshair shows in every tile and the readout lists every
    channel; double-click shows that channel solo in the composite; the exported panel matches the screen
    (labels, scale bar, grayscale and merge as chosen); the analysis overlay is drawn in every tile.

## Performance and access

41. **29-series file.** Analyse all 29 series as a batch; also analyse one 1024² 3-channel series by hand.
    *Expected:* one series in well under a second or two on Apple silicon (target < 500 ms for the counting
    itself); the batch finishes without the UI stalling; memory stays reasonable (note Activity Monitor's
    number); idle CPU returns to about 0 % afterwards.
42. **VoiceOver.** Turn VoiceOver on (⌘F5). Go through the Analyze tab (roles, preset, parameters, Analyze, last
    run, warnings, Methods), the cell-editing tools, the results table (rows, columns, sort, condition field,
    chart) and the batch popover.
    *Expected:* every control has a name and a role; the table is read row by row with its column names;
    sorting is announced; the chart has a text description; progress and completion of an analysis are
    announced; nothing is reachable only by mouse (check Tab, the arrow keys, Space and Return).
43. **Turkish.** Repeat a short analysis with the interface in Türkçe.
    *Expected:* nothing is truncated in the Analyze tab, results window, methods sheet or batch popover, and
    the CSV header and column names stay the same as in English.
