#!/bin/sh
# Installs or updates Moka from the latest GitHub release: no Xcode needed.
#   curl -fsSL https://raw.githubusercontent.com/bearincode1/Moka/main/install.sh | sh
# Moka.app goes to /Applications and the `moka` command to /usr/local/bin.
# Overrides, mainly for testing: MOKA_ZIP_URL, MOKA_APP_DIR, MOKA_BIN_DIR.
set -eu

ZIP_URL=${MOKA_ZIP_URL:-https://github.com/bearincode1/Moka/releases/latest/download/Moka.zip}
APP_DIR=${MOKA_APP_DIR:-/Applications}
BIN_DIR=${MOKA_BIN_DIR:-/usr/local/bin}

[ "$(uname -s)" = Darwin ] || { echo "Moka runs on macOS only." >&2; exit 1; }
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 14 ] || { echo "Moka needs macOS 14 or later." >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Downloading Moka…"
curl -fL --progress-bar -o "$tmp/Moka.zip" "$ZIP_URL"
ditto -x -k "$tmp/Moka.zip" "$tmp/x"
[ -d "$tmp/x/Moka.app" ] || { echo "The download has no Moka.app in it." >&2; exit 1; }
# The app is not notarized: make sure macOS does not treat this copy as a quarantined download.
xattr -dr com.apple.quarantine "$tmp/x/Moka.app" 2>/dev/null || true

# Run as root only where we cannot write ourselves.
as_needed() { dir=$1; shift; if [ -w "$dir" ]; then "$@"; else sudo "$@"; fi; }

if ! mkdir -p "$BIN_DIR" 2>/dev/null; then
  echo "Creating $BIN_DIR needs your password:"
  sudo mkdir -p "$BIN_DIR"
fi
[ -w "$BIN_DIR" ] && [ -w "$APP_DIR" ] || echo "Installing into $APP_DIR and $BIN_DIR may ask for your password."

as_needed "$APP_DIR" rm -rf "$APP_DIR/Moka.app"
as_needed "$APP_DIR" ditto "$tmp/x/Moka.app" "$APP_DIR/Moka.app"
as_needed "$BIN_DIR" install -m 755 "$tmp/x/moka" "$BIN_DIR/moka"

version=$(defaults read "$APP_DIR/Moka.app/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo "?")
echo "Installed Moka $version in $APP_DIR and the moka command in $BIN_DIR."
if pgrep -xq Moka; then echo "Moka is running: quit and reopen it to use the new version."; fi
echo "Open a project with: moka ~/code/my-project   ·   Update later with: moka --update"
