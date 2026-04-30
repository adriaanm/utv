#!/usr/bin/env bash
# Assemble a macOS .app bundle from the SwiftPM build output.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-debug}"
BUILD_DIR="$(cd "$REPO_ROOT" && swift build -c "$CONFIG" --show-bin-path)"
APP_DIR="$REPO_ROOT/.build/utv.app"
CONTENTS="$APP_DIR/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

# Clean previous bundle
rm -rf "$APP_DIR"
mkdir -p "$MACOS" "$RESOURCES"

# Copy executable
cp "$BUILD_DIR/utv" "$MACOS/utv"

# Copy SwiftPM resource bundle contents flat into Resources/. Code accesses
# them via `Bundle.main.url(forResource:withExtension:)` (see utvResources in
# Sources/utvCore/AdBlocker.swift). We deliberately do NOT use Bundle.module
# in .app contexts: the auto-generated accessor expects the bundle next to
# the executable, but codesign rejects unsealed contents at the .app root.
for bundle in "$BUILD_DIR"/*.bundle; do
    [ -d "$bundle" ] || continue
    cp -R "$bundle/"* "$RESOURCES/" 2>/dev/null || true
done

# Build app icon from .iconset (no Xcode/actool needed)
ICONSET="$REPO_ROOT/AppIcon.iconset"
if [ -d "$ICONSET" ]; then
    iconutil -c icns "$ICONSET" -o "$RESOURCES/AppIcon.icns"
fi

# Generate Info.plist
cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>utv</string>
    <key>CFBundleIdentifier</key>
    <string>com.utv.app</string>
    <key>CFBundleName</key>
    <string>utv</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.entertainment</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>utv syncs subscriptions and watch progress directly with your Apple TV over the local network.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_utv-sync._tcp</string>
        <string>_utv-sync._udp</string>
    </array>
</dict>
</plist>
PLIST

codesign --force --sign - \
    --entitlements "$REPO_ROOT/Sources/utv.entitlements" \
    "$APP_DIR"

echo "Bundled: $APP_DIR"
