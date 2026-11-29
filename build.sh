#!/bin/bash
# Builds dist/ServerHealth.app. Any compiler warning fails the build.
set -euo pipefail
cd "$(dirname "$0")"

APP="dist/ServerHealth.app"
MACOS="$APP/Contents/MacOS"

rm -rf "$APP"
mkdir -p "$MACOS" "$APP/Contents/Resources"

swiftc \
  -O \
  -warnings-as-errors \
  -swift-version 5 \
  -import-objc-header Sources/hid.h \
  -framework AppKit -framework SwiftUI -framework CoreFoundation \
  -o "$MACOS/ServerHealth" \
  Sources/*.swift Sources/hid.c

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>ServerHealth</string>
	<key>CFBundleIdentifier</key>
	<string>com.winson.serverhealth</string>
	<key>CFBundleName</key>
	<string>ServerHealth</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" >/dev/null 2>&1
echo "built $APP"
