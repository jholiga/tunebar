#!/bin/sh
# Build DoomerFM.app into ~/Applications.
# The bundle ID stays local.tunebar: the sign-in cookies and the saved data are kept per bundle ID.
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/DoomerFM.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O main.swift -o "$APP/Contents/MacOS/DoomerFM"
swift icon.swift assets/source.png "$APP/Contents/Resources"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>DoomerFM</string>
<key>CFBundleDisplayName</key><string>DoomerFM</string>
<key>CFBundleIdentifier</key><string>local.tunebar</string>
<key>CFBundleExecutable</key><string>DoomerFM</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
EOF
codesign --force -s - "$APP"
echo "Built $APP"
