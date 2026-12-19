#!/bin/bash
# Fetch the official 7-Zip macOS build into vendor/7zip/bin.
#
# The official build is required: Homebrew's sevenzip formula is compiled
# without the RAR codecs. Version and checksum are pinned; a mismatch aborts.
set -euo pipefail
VERSION=26.06
TARBALL=7z2606-mac.tar.xz
SHA256=b6f17920b4240940461dac8ef4009891881ac44d2a5ead625ede2ec8472185dd
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/bin"
if [ -x "$OUT/7zz" ] && "$OUT/7zz" i | grep -q "7-Zip (z) $VERSION"; then
  exit 0
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
curl -fsSL -o "$TMP/$TARBALL" "https://github.com/ip7z/7zip/releases/download/$VERSION/$TARBALL"
echo "$SHA256  $TMP/$TARBALL" | shasum -a 256 -c - >/dev/null
tar -xf "$TMP/$TARBALL" -C "$TMP"
mkdir -p "$OUT"
cp "$TMP/7zz" "$OUT/7zz"
cp "$TMP/License.txt" "$HERE/License.txt"
