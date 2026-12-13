#!/bin/bash
# Download the pinned Sparkle 2 release, check it against the pinned SHA-256 and
# unpack Sparkle.framework, its tools (bin/) and its license into <out-dir>.
# Usage: tools/fetch-sparkle.sh <new-out-dir>
# SPARKLE_CACHE=<dir> takes the release archive from there when present.
# Sparkle is MIT licensed: the app ships its license next to the framework.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

SPARKLE_VERSION=2.10.1
SPARKLE_SHA256=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
NAME=Sparkle-$SPARKLE_VERSION.tar.xz
URL=https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/$NAME

die() { echo "fetch-sparkle: $*" >&2; exit 1; }
out=${1:-}
[[ -n $out ]] || die "usage: $0 <out-dir>"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [[ -n ${SPARKLE_CACHE:-} && -f $SPARKLE_CACHE/$NAME ]]; then cp "$SPARKLE_CACHE/$NAME" "$work/"
else curl -fsSL --retry 3 --retry-all-errors -o "$work/$NAME" "$URL" || die "download failed: $NAME"
fi
got=$(shasum -a 256 "$work/$NAME" | awk '{ print $1 }')
[[ $got == "$SPARKLE_SHA256" ]] || die "$NAME: SHA-256 $got, expected $SPARKLE_SHA256"

mkdir -p "$out"
tar -xJf "$work/$NAME" -C "$out" Sparkle.framework bin LICENSE
mv "$out/LICENSE" "$out/Sparkle.LICENSE"
# The XPC services are for sandboxed apps only; Tunlock is not sandboxed.
rm -rf "$out/Sparkle.framework/XPCServices" "$out/Sparkle.framework/Versions/B/XPCServices"
echo "Sparkle $SPARKLE_VERSION -> $out"
