#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SWIFT_DIR="$ROOT_DIR/tools/codex-quota-watch/swift-menu"
APP_DIR="$ROOT_DIR/tools/codex-quota-watch/dist/CodexQuotaWatch.app"
BUILD_DIR="$SWIFT_DIR/.build"
MODULE_CACHE="$ROOT_DIR/.build/module-cache"

mkdir -p "$MODULE_CACHE"

(
  cd "$SWIFT_DIR"
  CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" swift build -c release
)

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BUILD_DIR/release/CodexQuotaWatch" "$APP_DIR/Contents/MacOS/CodexQuotaWatch"
chmod +x "$APP_DIR/Contents/MacOS/CodexQuotaWatch"
printf "APPL????" > "$APP_DIR/Contents/PkgInfo"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>CodexQuotaWatch</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleIdentifier</key>
  <string>com.local.codex-quota-watch</string>
  <key>CFBundleName</key>
  <string>CodexQuotaWatch</string>
  <key>CFBundleDisplayName</key>
  <string>Codex Quota Watch</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSSupportsAutomaticGraphicsSwitching</key>
  <true/>
  <key>NSSupportsAutomaticTermination</key>
  <false/>
  <key>NSUserNotificationAlertStyle</key>
  <string>banner</string>
</dict>
</plist>
PLIST

xattr -cr "$APP_DIR" >/dev/null 2>&1 || true
codesign --force --deep --sign - "$APP_DIR" >/dev/null

echo "$APP_DIR"
