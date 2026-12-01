#!/usr/bin/env bash
# Build the QuillFix capture harness.
#
# Swift only allows top-level code in a file called main.swift, and the
# app itself has top-level code at the end of QuillFix.swift — so the two
# cannot be compiled together directly.
#
# So the app's entry point is cut off into a copy, the harness's entry
# point becomes main.swift, and the three are compiled together. The app's
# own source is not modified.
#
#   ./scripts/build-capture.sh

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="${TMPDIR:-/tmp}/quillfix-capture-build"

rm -rf "$BUILD"
mkdir -p "$BUILD"
rm -rf "$BUILD/QuillFixCapture.app"
mkdir -p "$BUILD/QuillFixCapture.app/Contents/MacOS"

# The app, without its entry point.
python3 - "$ROOT/QuillFix.swift" "$BUILD/QuillFix.swift" <<'PY'
import sys
source, destination = sys.argv[1], sys.argv[2]
text = open(source, encoding="utf-8").read()
marker = "// MARK: - Entry point"
if marker not in text:
    raise SystemExit("the entry point marker was not found")
head = text.split(marker, 1)[0]
open(destination, "w", encoding="utf-8").write(head)
print("the app's entry point was cut off into a copy")
PY

# The harness's entry point becomes main.swift.
cp "$ROOT/scripts/capture-main.swift" "$BUILD/main.swift"
cp "$ROOT/scripts/capture.swift" "$BUILD/capture.swift"

swiftc -O \
  "$BUILD/main.swift" \
  "$BUILD/capture.swift" \
  "$BUILD/QuillFix.swift" \
  -o "$BUILD/QuillFixCapture.app/Contents/MacOS/QuillFixCapture" \
  -framework AppKit \
  -framework SwiftUI \
  -framework Carbon

# The harness is a real app bundle, because SwiftUI only draws itself into
# a bitmap when it is running inside a bundle with a window server
# connection.
cat > "$BUILD/QuillFixCapture.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
<key>CFBundleExecutable</key><string>QuillFixCapture</string>
<key>CFBundleIdentifier</key><string>com.thesolai.quillfix.capture</string>
<key>CFBundleName</key><string>QuillFixCapture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0.0</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$BUILD/QuillFixCapture.app" 2>/dev/null || true

echo "built $BUILD/QuillFixCapture.app"
