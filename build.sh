#!/bin/bash
# Builds "Cask Upgrader.app" next to this script and (optionally) copies it to /Applications.
# Usage:  ./build.sh            build only
#         ./build.sh --install  build and copy to /Applications
set -euo pipefail
cd "$(dirname "$0")"

APP="Cask Upgrader.app"
ARCH="$(uname -m)"            # arm64 on Apple silicon, x86_64 on Intel

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Swift compiler not found. Run:  xcode-select --install"; exit 1
fi

echo "Compiling for ${ARCH}..."
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun swiftc -O -parse-as-library -swift-version 5 \
  -target "$ARCH-apple-macos13.0" \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  CaskUpgrader.swift -o "$APP/Contents/MacOS/CaskUpgrader"

cp askpass.sh "$APP/Contents/Resources/askpass.sh"
chmod 755 "$APP/Contents/Resources/askpass.sh"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Cask Upgrader</string>
  <key>CFBundleDisplayName</key><string>Cask Upgrader</string>
  <key>CFBundleIdentifier</key><string>local.caskupgrader</string>
  <key>CFBundleExecutable</key><string>CaskUpgrader</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST

# Ad-hoc signature so macOS runs the locally built app without complaint.
xattr -cr "$APP" 2>/dev/null || true
codesign --force --sign - "$APP" >/dev/null
echo "Built: $(pwd)/$APP"

if [[ "${1:-}" == "--install" ]]; then
  # Quit a running copy first so we don't replace files under a live process.
  osascript -e 'quit app id "local.caskupgrader"' >/dev/null 2>&1 || true
  sleep 1
  rm -rf "/Applications/$APP"
  ditto "$APP" "/Applications/$APP"
  echo "Installed to /Applications/$APP"
fi
