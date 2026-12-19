#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SDK_PATH="$(xcrun --show-sdk-path)"
OUT_DIR="${LINKPULSE_PREVIEWS:-$ROOT_DIR/docs/screenshots}"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
BIN_OUT="$WORK_DIR/linkpulse_screenshot_bin"

mkdir -p "$OUT_DIR"

echo "==> Compiling screenshot renderer..."
swiftc -module-cache-path "${TMPDIR:-/tmp}/linkpulse-modules-$UID" \
  -target arm64-apple-macosx12.0 \
  -sdk "$SDK_PATH" \
  -framework AppKit \
  -framework SwiftUI \
  -framework CoreWLAN \
  -framework SystemConfiguration \
  -framework UserNotifications \
  -framework Combine \
  "$ROOT_DIR/Sources/Models.swift" \
  "$ROOT_DIR/Sources/TransferPolicy.swift" \
  "$ROOT_DIR/Sources/InstantHotspot.swift" \
  "$ROOT_DIR/Sources/Telemetry.swift" \
  "$ROOT_DIR/Sources/Diagnostics.swift" \
  "$ROOT_DIR/Sources/Localization.swift" \
  "$ROOT_DIR/Sources/HealthColor.swift" \
  "$ROOT_DIR/Sources/ShellRunner.swift" \
  "$ROOT_DIR/Sources/NetworkDiscovery.swift" \
  "$ROOT_DIR/Sources/InterfaceProber.swift" \
  "$ROOT_DIR/Sources/RouteTracer.swift" \
  "$ROOT_DIR/Sources/RouteSwitcher.swift" \
  "$ROOT_DIR/Sources/NotificationManager.swift" \
  "$ROOT_DIR/Sources/FailoverEngine.swift" \
  "$ROOT_DIR/Sources/SparklineView.swift" \
  "$ROOT_DIR/Sources/ChannelPlot.swift" \
  "$ROOT_DIR/Sources/DiagnosticViews.swift" \
  "$ROOT_DIR/Sources/RouteTraceView.swift" \
  "$ROOT_DIR/Sources/SetupGuideView.swift" \
  "$ROOT_DIR/Sources/SettingsView.swift" "$ROOT_DIR/Sources/FailoverSettingsView.swift" \
  "$ROOT_DIR/Sources/PopoverView.swift" \
  "$ROOT_DIR/scripts/render_screenshots.swift" \
  -o "$BIN_OUT"

echo "==> Rendering 2x Retina screenshots..."
"$BIN_OUT" "$OUT_DIR" "$@"
rm -f "$BIN_OUT"

if [[ -n "${LINKPULSE_PREVIEWS:-}" ]]; then exit 0; fi

echo "==> Exporting 256x256 app-icon.png..."
TMP_ICONSET="$WORK_DIR/linkpulse_doc_iconset"
swift -module-cache-path "${TMPDIR:-/tmp}/linkpulse-modules-$UID" "$ROOT_DIR/scripts/make_icon.swift" "$TMP_ICONSET"
cp "$TMP_ICONSET/icon_128x128@2x.png" "$OUT_DIR/app-icon.png"

ls -lh "$OUT_DIR"
