#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DESKTOP_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG="${1:-release}"
OUT_DIR="${DESKTOP_DIR}/dist"
APP_BUNDLE="${OUT_DIR}/NOCA Dive.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

cd "${DESKTOP_DIR}"
if [[ "${CONFIG}" == "release" ]]; then
  swift build -c release -Xswiftc -O -Xswiftc -whole-module-optimization
else
  swift build -c "${CONFIG}"
fi

BIN_PATH="$(swift build -c "${CONFIG}" --show-bin-path)/NocaDive"
if [[ ! -x "${BIN_PATH}" ]]; then
  echo "ERROR: Built executable not found at ${BIN_PATH}" >&2
  exit 1
fi

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/NocaDive"
chmod +x "${MACOS_DIR}/NocaDive"

cat > "${CONTENTS_DIR}/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>NocaDive</string>
  <key>CFBundleIdentifier</key>
  <string>capital.solsten.noca-dive</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>NOCA Dive</string>
  <key>CFBundleDisplayName</key>
  <string>NOCA Dive</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>NOCA Dive captures your display locally (excluding its own HUD and overlay windows) so NOCA-1.2-E2B can understand and guide your desktop tasks. Raw frames are never retained on disk.</string>
  <key>NSAccessibilityUsageDescription</key>
  <string>NOCA Dive uses Accessibility access to monitor physical mouse/keyboard takeover aborts and to send pointer and keyboard actions in Act mode.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>NOCA Dive streams microphone audio to the local TinyASR daemon for voice control. Raw audio is never retained on disk.</string>
</dict>
</plist>
PLIST

if command -v codesign >/dev/null 2>&1; then
  codesign --force --deep --sign - "${APP_BUNDLE}" >/dev/null 2>&1 || true
fi

echo "Built bundle: ${APP_BUNDLE}"
