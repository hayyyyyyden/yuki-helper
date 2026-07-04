#!/usr/bin/env bash
#
# build-helper-app.sh — assemble "Yuki Helper.app".
#
#   Swift menu-bar app (helper-mac) → Contents/MacOS/YukiHelper  (the ONLY executable)
#
# The engine is native Swift (YukiEngineKit), compiled into the same binary and
# run in-process — no bundled Node runtime, no nested binaries.
#
# Assembly only — the exe is ad-hoc signed here so the .app is runnable for a
# local smoke test. release-dmg.sh does the real Developer ID signing, so a
# release is correct regardless of what was signed at assembly time.
#
# Usage:  scripts/build-helper-app.sh [version] [out_dir]
# Env:    YUKI_BUNDLE_ID (default com.yuki.helper),
#         SKIP_SWIFT_BUILD=1 to reuse helper-mac/.build/release/YukiHelperApp
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

VERSION="${1:-$(cat VERSION 2>/dev/null || echo 0.1.0)}"
OUT_DIR="${2:-dist}"
BUNDLE_ID="${YUKI_BUNDLE_ID:-com.yuki.helper}"
APP_NAME="Yuki Helper"
EXE_NAME="YukiHelper"
APP="$OUT_DIR/${APP_NAME}.app"

# ── 1. Swift menu-bar app (engine included — single executable) ──────────────
if [[ "${SKIP_SWIFT_BUILD:-}" != "1" ]]; then
  echo "==> swift build -c release (helper-mac)"
  swift build -c release --package-path helper-mac >/dev/null
fi
SWIFT_BIN="helper-mac/.build/release/YukiHelperApp"
[[ -x "$SWIFT_BIN" ]] || { echo "✗ no Swift binary at $SWIFT_BIN" >&2; exit 1; }

# ── 2. assemble .app ────────────────────────────────────────────────────────
echo "==> assemble $APP  (id=$BUNDLE_ID version=$VERSION)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$SWIFT_BIN" "$APP/Contents/MacOS/$EXE_NAME"

# Ad-hoc sign so the .app runs for a local smoke test. release-dmg.sh re-signs
# with the Developer ID.
codesign --force --sign - "$APP/Contents/MacOS/$EXE_NAME"

ICON_KEY=""
if [[ -f build/AppIcon.icns ]]; then
  cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
  ICON_KEY=$'  <key>CFBundleIconFile</key><string>AppIcon</string>\n'
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleExecutable</key><string>${EXE_NAME}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>ITSAppUsesNonExemptEncryption</key><false/>
${ICON_KEY}</dict>
</plist>
PLIST

echo "APP=$APP"
echo "$APP"
