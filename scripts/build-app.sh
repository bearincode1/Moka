#!/bin/zsh
# Builds dist/Moka.app (release) and a `moka` CLI launcher.
# Usage: scripts/build-app.sh   (to install, run `make install`; see the Makefile)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
VERSION=${MOKA_VERSION:-0.1.0}

# MOKA_UNIVERSAL=1 builds for Apple silicon and Intel in one binary (used for releases).
ARCH_FLAGS=()
[[ "${MOKA_UNIVERSAL:-}" == 1 ]] && ARCH_FLAGS=(--arch arm64 --arch x86_64)
swift build -c release "${ARCH_FLAGS[@]}" --product Moka
BIN=$(swift build -c release "${ARCH_FLAGS[@]}" --show-bin-path)

APP="$ROOT/dist/Moka.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Moka" "$APP/Contents/MacOS/Moka"
# SwiftPM resource bundles (if any dependency ships resources)
for b in "$BIN"/*.bundle; do [ -d "$b" ] || continue; cp -R "$b" "$APP/Contents/Resources/"; done
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
[[ -d Resources/Fonts ]] && cp -R Resources/Fonts "$APP/Contents/Resources/"
[[ -d Resources/Web ]] && cp -R Resources/Web "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Moka</string>
  <key>CFBundleDisplayName</key><string>Moka</string>
  <key>CFBundleIdentifier</key><string>dev.moka.Moka</string>
  <key>CFBundleExecutable</key><string>Moka</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSMicrophoneUsageDescription</key><string>Moka uses the microphone to dictate text into tasks and agent sessions.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Moka turns your speech into text on this Mac.</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Folder</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.folder</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Source</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.text</string><string>public.source-code</string><string>public.data</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# Ad-hoc sign so Gatekeeper/keychain treat it as a stable app identity locally.
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

cat > "$ROOT/dist/moka" <<'SH'
#!/bin/sh
# moka [path]  — open a project folder or file in Moka
# moka --update  — install the latest release
# moka --version — print the installed version
case "${1:-}" in
  --update)
    exec /bin/sh -c "$(curl -fsSL https://raw.githubusercontent.com/bearincode1/Moka/main/install.sh)" ;;
  --version)
    exec defaults read /Applications/Moka.app/Contents/Info CFBundleShortVersionString ;;
esac
target="${1:-.}"
target="$(cd "$(dirname "$target")" 2>/dev/null && pwd)/$(basename "$target")"
[ "$1" = "" ] && target="$(pwd)"
exec open -a Moka "$target"
SH
chmod +x "$ROOT/dist/moka"

echo "Built $APP"
# --install is kept for older instructions; `make install` is the way to install.
if [[ "${1:-}" == "--install" ]]; then
  make -C "$ROOT" --no-print-directory install-files
fi
