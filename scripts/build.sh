#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/LinkPulse.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
SDK_PATH="$(xcrun --show-sdk-path)"

SOURCES=("$ROOT_DIR"/Sources/*.swift)

FRAMEWORKS=(
  -framework AppKit
  -framework SwiftUI
  -framework CoreWLAN
  -framework CoreLocation
  -framework SystemConfiguration
  -framework UserNotifications
  -framework Combine
)

echo "==> Cleaning build directory..."
rm -rf "$BUILD_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "==> Compiling arm64 (Apple Silicon M1+)..."
swiftc -module-cache-path "${TMPDIR:-/tmp}/linkpulse-modules-$UID" \
  -O -whole-module-optimization -num-threads 4 \
  -target arm64-apple-macosx12.0 \
  -sdk "$SDK_PATH" \
  "${FRAMEWORKS[@]}" \
  "${SOURCES[@]}" \
  -o "$BUILD_DIR/LinkPulse-arm64"

echo "==> Compiling x86_64 (Intel i7)..."
swiftc -module-cache-path "${TMPDIR:-/tmp}/linkpulse-modules-$UID" \
  -O -whole-module-optimization -num-threads 4 \
  -target x86_64-apple-macosx12.0 \
  -sdk "$SDK_PATH" \
  "${FRAMEWORKS[@]}" \
  "${SOURCES[@]}" \
  -o "$BUILD_DIR/LinkPulse-x86_64"

echo "==> Creating Universal Binary with lipo..."
lipo -create \
  "$BUILD_DIR/LinkPulse-arm64" \
  "$BUILD_DIR/LinkPulse-x86_64" \
  -output "$MACOS_DIR/LinkPulse"
chmod +x "$MACOS_DIR/LinkPulse"

echo "==> Generating AppIcon.icns..."
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
swift -module-cache-path "${TMPDIR:-/tmp}/linkpulse-modules-$UID" "$ROOT_DIR/scripts/make_icon.swift" "$ICONSET_DIR" "$RESOURCES_DIR/AppIcon.icns"

cp "$ROOT_DIR/LICENSE" "$ROOT_DIR/NOTICE.md" "$RESOURCES_DIR/"
cp "$ROOT_DIR/scripts/setup-android-usb.sh" "$RESOURCES_DIR/"
echo "==> Copying Info.plist..."
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

echo "==> Signing LinkPulse.app (ad-hoc)..."
codesign --force --sign - "$APP_BUNDLE"
codesign --verify --deep --strict --all-architectures "$APP_BUNDLE"

echo "==> Creating LinkPulse-Universal.zip (for AirDrop / Intel MacBook)..."
(cd "$BUILD_DIR" && ditto -c -k --sequesterRsrc --keepParent "LinkPulse.app" "LinkPulse-Universal.zip")

if [[ "${1:-}" == "--install" ]]; then
  echo "==> Installing to /Applications/LinkPulse.app..."
  [[ ! -e "/Applications/LinkPulse.app" ]] || { echo "An existing installation was found. Quit and move it aside first."; exit 1; }
  cp -R "$APP_BUNDLE" "/Applications/LinkPulse.app"
  echo "Installed: /Applications/LinkPulse.app"
fi

echo "==> Build complete:"
lipo -info "$MACOS_DIR/LinkPulse"
ls -lh "$BUILD_DIR/LinkPulse-Universal.zip"
