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
