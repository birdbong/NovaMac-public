#!/bin/bash
# Builds NovaMac.app plus the novactl and novasim command-line tools into ./build
# Needs Xcode or the Command Line Tools (Swift 5.9 or newer): xcode-select --install
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v swift >/dev/null; then
  echo "Swift not found. Install the Command Line Tools first:  xcode-select --install"
  exit 1
fi

# Build files go outside this folder so they do not get synced.
SCRATCH="$HOME/Library/Caches/NovaMac-build"
echo "Building (release)…"
swift build -c release --scratch-path "$SCRATCH"

BIN="$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)"
OUT=build
APP="$OUT/NovaMac.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/NovaMac" "$APP/Contents/MacOS/NovaMac"
# Remove old copies first: copying over a binary macOS has already run can get the new one
# killed on launch (the kernel caches the old code signature for that file).
rm -f "$OUT/novactl" "$OUT/novasim"
cp "$BIN/novactl" "$BIN/novasim" "$OUT/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>NovaMac</string>
  <key>CFBundleDisplayName</key><string>NovaMac</string>
  <key>CFBundleIdentifier</key><string>llc.patterns.novamac</string>
  <key>CFBundleExecutable</key><string>NovaMac</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.4.0</string>
  <key>CFBundleVersion</key><string>4</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>NovaMac finds and controls LED processors on your local network.</string>
</dict>
</plist>
PLIST

# Ad-hoc signature so macOS will run it and remember the Local Network permission.
codesign --force --deep --sign - "$APP"

echo
echo "Done:"
echo "  $OUT/NovaMac.app   (open $OUT/NovaMac.app, or drag it to Applications)"
echo "  $OUT/novactl       command-line client"
echo "  $OUT/novasim       fake processor for testing"
