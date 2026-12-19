#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SDK_PATH="$(xcrun --show-sdk-path)"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
BIN_OUT="$WORK_DIR/linkpulse_tests_bin"

ARCH="$(uname -m)"
echo "==> Compiling unit tests ($ARCH)..."
swiftc -module-cache-path "${TMPDIR:-/tmp}/linkpulse-modules-$UID" \
  -target "${ARCH}-apple-macosx12.0" \
  -sdk "$SDK_PATH" \
  -framework AppKit \
  -framework SwiftUI \
  -framework Foundation \
  -framework CoreWLAN \
  -framework CoreLocation \
  -framework SystemConfiguration \
  -framework UserNotifications \
  -framework Combine \
  "$ROOT_DIR/Sources/Models.swift" \
  "$ROOT_DIR/Sources/TransferPolicy.swift" \
  "$ROOT_DIR/Sources/InstantHotspot.swift" \
  "$ROOT_DIR/Sources/SparklineView.swift" \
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
  "$ROOT_DIR"/Tests/*.swift \
  -o "$BIN_OUT"

echo "==> Running unit tests..."
"$BIN_OUT"
