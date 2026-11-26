#!/bin/sh
# Builds "TRACKpad.app" into ~/Applications and starts it.
set -e
cd "$(dirname "$0")"
app="$HOME/Applications/TRACKpad.app"
mkdir -p build "$app/Contents/MacOS"
swiftc -O -swift-version 5 TrackpadSongs.swift -o build/TrackpadSongs
cp build/TrackpadSongs "$app/Contents/MacOS/TrackpadSongs"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>TRACKpad</string>
  <key>CFBundleIdentifier</key><string>local.trackpadtracks</string>
  <key>CFBundleExecutable</key><string>TrackpadSongs</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
</dict></plist>
EOF
codesign -s - -f "$app" 2>/dev/null
pkill -x TrackpadSongs 2>/dev/null || true
open "$app"
echo "Built and started: $app"
