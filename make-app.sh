#!/bin/sh
# Build "logi scroll.app" next to this script: a double-clickable app around the
# release build. It lives in the menu bar and has no Dock icon.
#
# The app needs two permissions of its own, in System Settings > Privacy & Security:
# Input Monitoring (to talk to the mice) and Accessibility (to post scroll events).
# It is signed ad hoc, so macOS treats each rebuild as a new app and asks again.
set -e
cd "$(dirname "$0")"
swift build -c release
app="logi scroll.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/LogiScroll "$app/Contents/MacOS/LogiScroll"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>LogiScroll</string>
    <key>CFBundleIdentifier</key><string>local.logi-scroll</string>
    <key>CFBundleName</key><string>logi scroll</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
codesign --force --sign - "$app"
echo "built $(pwd)/$app"
