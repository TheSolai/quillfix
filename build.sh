#!/usr/bin/env bash
#
# Build QuillFix.app — system-wide Tab-to-fix spelling & grammar.
#
# Wraps the compiled Swift binary in a proper .app bundle so it lives
# in the menu bar without a dock icon.

set -e

cd "$(dirname "$0")"

APP_NAME="QuillFix"
BUNDLE_ID="com.quillfix.app"
BUILD_DIR="build"
APP_DIR="$BUILD_DIR/$APP_NAME.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
RES_DIR="$APP_DIR/Contents/Resources"

mkdir -p "$MACOS_DIR" "$RES_DIR"

echo "Compiling Swift…"
swiftc -O QuillFix.swift -o "$MACOS_DIR/$APP_NAME" \
  -framework AppKit -framework SwiftUI -framework Carbon \
  || { echo "Compile failed"; exit 1; }

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>QuillFix</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleVersion</key>
    <string>1.0.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>QuillFix uses the macOS Accessibility API to read the selected text from any text field on your Mac and replace it with the corrected version. Used only when you trigger a fix (menu bar → Fix Selected Text or ⌃⌥F).</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>QuillFix needs to send keyboard events (Cmd+C / Cmd+V) as a fallback for apps that don't expose the Accessibility API.</string>
</dict>
</plist>
EOF

echo "Built $APP_DIR"
echo ""
echo "To run:"
echo "  open $APP_DIR"
echo ""
echo "To install in /Applications:"
echo "  cp -R $APP_DIR /Applications/"
