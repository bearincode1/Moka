#!/bin/bash
# The everyday test run: every test except the slow classes listed in scripts/slow-tests.txt.
# Extra arguments go to `swift test` (e.g. `scripts/test-fast.sh --filter MokaCoreTests`).
# Run plain `swift test` for everything before merging.
set -euo pipefail
cd "$(dirname "$0")/.."

skip=()
while read -r name _; do
  case "$name" in ''|'#'*) continue ;; esac
  # `Target.Class/` so a class never also skips one whose name merely starts the same.
  skip+=(--skip "${name//./\\.}/")
done < scripts/slow-tests.txt

exec swift test "${skip[@]}" "$@"
