#!/bin/zsh
# Builds dist/IDEm.app (release) and an `idem` CLI launcher.
# Usage: scripts/build-app.sh [--install]   (--install copies to /Applications and links /usr/local/bin/idem)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
VERSION=${IDEM_VERSION:-0.1.0}

swift build -c release --product IDEm
BIN=$(swift build -c release --show-bin-path)

APP="$ROOT/dist/IDEm.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/IDEm" "$APP/Contents/MacOS/IDEm"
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
  <key>CFBundleName</key><string>IDEm</string>
  <key>CFBundleDisplayName</key><string>IDEm</string>
  <key>CFBundleIdentifier</key><string>dev.idem.IDEm</string>
  <key>CFBundleExecutable</key><string>IDEm</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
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

cat > "$ROOT/dist/idem" <<'SH'
#!/bin/sh
# idem [path]  — open a project folder or file in IDEm
target="${1:-.}"
target="$(cd "$(dirname "$target")" 2>/dev/null && pwd)/$(basename "$target")"
[ "$1" = "" ] && target="$(pwd)"
exec open -a IDEm "$target"
SH
chmod +x "$ROOT/dist/idem"

if [[ "${1:-}" == "--install" ]]; then
  rm -rf /Applications/IDEm.app
  cp -R "$APP" /Applications/
  install -m 755 "$ROOT/dist/idem" /usr/local/bin/idem 2>/dev/null || echo "Copy dist/idem to a folder on your PATH to get the 'idem' command."
  echo "Installed /Applications/IDEm.app"
fi
echo "Built $APP"
