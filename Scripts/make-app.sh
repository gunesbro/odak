#!/usr/bin/env bash
# Builds build/Odak.app (arm64, ad-hoc signed, hardened runtime) and build/Odak-arm64.zip.
#
#   Scripts/make-app.sh
#
# Layout:
#   Odak.app/Contents/Info.plist, PkgInfo
#   Odak.app/Contents/MacOS/Odak        the app (stripped)
#   Odak.app/Contents/MacOS/odak-mcp    stdio bridge for MCP clients (stripped)
#   Odak.app/Contents/Resources/AppIcon.icns
#   Odak.app/Contents/Resources/LICENSE, THIRD-PARTY.md   licence notices (MIT/BSD ports need them in binaries;
#                                                          Help ▸ Acknowledgements opens them)
#   Odak.app/Contents/Resources/Odak_OdakUI.bundle, Odak_LIFRender.bundle   SwiftPM resource bundles
#
# The resource bundles live in Contents/Resources (anything at the .app root breaks code signing); the
# modules find them through their ResourceBundle helper, not SwiftPM's Bundle.module. `Odak --self-check`
# proves it before the zip is made. Environment: BUILD_NUMBER (default: GITHUB_RUN_NUMBER, then 1).
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT=$(pwd)
OUT="$ROOT/build"
APP="$OUT/Odak.app"
ZIP="$OUT/Odak-arm64.zip"
BUILD_NUMBER="${BUILD_NUMBER:-${GITHUB_RUN_NUMBER:-1}}"
BUILD_ARGS=(-c release --arch arm64)

echo "==> swift build ${BUILD_ARGS[*]}"
swift build "${BUILD_ARGS[@]}"
BIN=$(swift build "${BUILD_ARGS[@]}" --show-bin-path)
echo "bin path: $BIN"

echo "==> assemble $APP"
rm -rf "$APP" "$ZIP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Odak" "$APP/Contents/MacOS/Odak"
cp "$BIN/odak-mcp" "$APP/Contents/MacOS/odak-mcp"
for bundle in Odak_OdakUI Odak_LIFRender; do
    test -d "$BIN/$bundle.bundle" || { echo "error: missing $BIN/$bundle.bundle" >&2; exit 1; }
    ditto "$BIN/$bundle.bundle" "$APP/Contents/Resources/$bundle.bundle"
done
# Licence notices: the MIT and BSD-3 licences of the ported code require them in binary distributions.
for notice in LICENSE THIRD-PARTY.md; do
    test -f "$notice" || { echo "error: missing $notice" >&2; exit 1; }
    cp "$notice" "$APP/Contents/Resources/$notice"
done
cp Resources/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> app icon"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
ICONSET="$WORK/AppIcon.iconset"
swiftc -O Scripts/make-icon.swift -o "$WORK/make-icon"
"$WORK/make-icon" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
ICON_BYTES=$(stat -f %z "$APP/Contents/Resources/AppIcon.icns")
echo "AppIcon.icns: $ICON_BYTES bytes"
# The full set, 1024 px (icon_512x512@2x) included, is about 456 KB.
test "$ICON_BYTES" -le 614400 || { echo "error: AppIcon.icns exceeds 600 KB" >&2; exit 1; }

echo "==> strip"
strip -x "$APP/Contents/MacOS/Odak"
strip -x "$APP/Contents/MacOS/odak-mcp"

echo "==> codesign (ad hoc, hardened runtime, inside out)"
SIGN=(codesign --force --sign - --timestamp=none --options runtime)
"${SIGN[@]}" --identifier app.odak.Odak.odak-mcp "$APP/Contents/MacOS/odak-mcp"
"${SIGN[@]}" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -dv "$APP" 2>&1 | sed 's/^/codesign: /'

echo "==> self-check"
"$APP/Contents/MacOS/Odak" --self-check
"$APP/Contents/MacOS/odak-mcp" --help >/dev/null 2>&1

echo "==> zip"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "==> sizes (bytes)"
ODAK_BYTES=$(stat -f %z "$APP/Contents/MacOS/Odak")
MCP_BYTES=$(stat -f %z "$APP/Contents/MacOS/odak-mcp")
ZIP_BYTES=$(stat -f %z "$ZIP")
APP_KB=$(du -sk "$APP" | cut -f1)
echo "stripped Odak:    $ODAK_BYTES"
echo "stripped odak-mcp: $MCP_BYTES"
echo "AppIcon.icns:     $ICON_BYTES"
echo "Odak.app on disk: $((APP_KB * 1024)) (du)"
echo "Odak-arm64.zip:   $ZIP_BYTES"
du -sk "$APP/Contents/Resources/"*.bundle | sed 's/^/resource bundle KB: /'
echo "built $ZIP"
