#!/bin/zsh
# Builds a universal Moka.app and publishes it as a GitHub Release, which install.sh downloads.
# Usage: scripts/release.sh 0.2.0        (or: make release VERSION=0.2.0)
#        scripts/release.sh 0.2.0 --dry  (build and zip only, publish nothing)
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=${1:-}
DRY=${2:-}
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: scripts/release.sh X.Y.Z [--dry]" >&2; exit 1; }
TAG="v$VERSION"

if [[ "$DRY" != --dry ]]; then
  [[ -z "$(git status --porcelain --untracked-files=no)" ]] || { echo "Commit your changes first." >&2; exit 1; }
  git fetch -q origin main
  [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] \
    || { echo "HEAD is not origin/main: release from a pushed main." >&2; exit 1; }
  gh release view "$TAG" >/dev/null 2>&1 && { echo "$TAG already exists." >&2; exit 1; }
fi

MOKA_VERSION="$VERSION" MOKA_UNIVERSAL=1 scripts/build-app.sh

# The zip holds Moka.app and the `moka` launcher. ditto keeps the bundle's signature and attributes.
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R dist/Moka.app dist/moka "$STAGE/"
rm -f dist/Moka.zip
ditto -c -k "$STAGE" dist/Moka.zip
echo "Packed dist/Moka.zip ($(du -h dist/Moka.zip | cut -f1))"

if [[ "$DRY" == --dry ]]; then
  echo "Dry run: nothing published."
  exit 0
fi

gh release create "$TAG" dist/Moka.zip --target "$(git rev-parse HEAD)" --title "Moka $VERSION" --generate-notes
echo "Released $TAG. Users get it with: moka --update"
