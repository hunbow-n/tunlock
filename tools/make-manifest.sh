#!/bin/bash
# Generates backend/MANIFEST for a built Tunlock.app backend directory.
# Usage: tools/make-manifest.sh <backend-dir> <version>
# Lists every regular file under <backend-dir> (excluding MANIFEST and MANIFEST.sig),
# sorted deterministically by relative path, with its SHA-256 and mode (755 or 644).
set -euo pipefail
[[ $# -eq 2 ]] || { echo "usage: $0 <backend-dir> <version>" >&2; exit 2; }
DIR=$1
VERSION=$2
[[ -d $DIR ]] || { echo "make-manifest: not a directory: $DIR" >&2; exit 1; }
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "make-manifest: invalid version: $VERSION" >&2; exit 1; }

MANIFEST="$DIR/MANIFEST"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

{
  echo "tunlock-backend-manifest v1"
  echo "version=$VERSION"
  (
    cd "$DIR"
    LC_ALL=C find . -type f ! -name 'MANIFEST' ! -name 'MANIFEST.sig' | sed 's|^\./||' | LC_ALL=C sort
  ) | while IFS= read -r rel; do
    [[ -n $rel ]] || continue
    hash=$(shasum -a 256 "$DIR/$rel" | awk '{ print $1 }')
    if [[ -x "$DIR/$rel" ]]; then mode=755; else mode=644; fi
    printf 'sha256 %s %s %s\n' "$hash" "$mode" "$rel"
  done
} > "$tmp"

chmod 644 "$tmp"
cp "$tmp" "$MANIFEST"
chmod 644 "$MANIFEST"
