# Odak

Native macOS viewer for Leica LAS X `.lif` confocal files: per-channel contrast, colour and visibility, Z-stack navigation with max projection, JPEG/PNG/TIFF export, and an embedded MCP server so AI agents (Claude, Cursor, Codex...) can drive it.

## Build

```sh
swift build
swift test
```

macOS 14+ and Xcode 16 are required for the app. `LIFKit` and `LIFMCP` also build on Linux.
