#!/bin/sh
# Build TuneBar.app into ~/Applications.
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/TuneBar.app"
mkdir -p "$APP/Contents/MacOS"
swiftc -O main.swift -o "$APP/Contents/MacOS/TuneBar"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>TuneBar</string>
<key>CFBundleIdentifier</key><string>local.tunebar</string>
<key>CFBundleExecutable</key><string>TuneBar</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
EOF
codesign --force -s - "$APP"
echo "Built $APP"
