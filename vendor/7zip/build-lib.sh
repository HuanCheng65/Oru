#!/bin/bash
# Build lib/lib7zarc.dylib: 7-Zip's format library with the arc7 shim
# (shim/) linked in. Source version and checksum are pinned; a mismatch
# aborts. Rebuilds only when the source version or the shim changed.
set -euo pipefail
VERSION=26.06
TARBALL=7z2606-src.tar.xz
SHA256=a4e374c8f864f51df48c2cfd0e1413ec3b2ea030deae852d6a655402ebb61ac4
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$HERE/build"
OUT="$HERE/lib/lib7zarc.dylib"
STAMP="$VERSION $(cat "$HERE"/shim/* | shasum -a 256 | cut -c1-16)"
if [ -f "$OUT" ] && [ "$(cat "$HERE/lib/.stamp" 2>/dev/null)" = "$STAMP" ]; then
  exit 0
fi
if [ ! -f "$WORK/$TARBALL" ]; then
  mkdir -p "$WORK"
  curl -fsSL -o "$WORK/$TARBALL.part" "https://github.com/ip7z/7zip/releases/download/$VERSION/$TARBALL"
  mv "$WORK/$TARBALL.part" "$WORK/$TARBALL"
fi
echo "$SHA256  $WORK/$TARBALL" | shasum -a 256 -c - >/dev/null
rm -rf "$WORK/src"
mkdir -p "$WORK/src"
tar -xf "$WORK/$TARBALL" -C "$WORK/src"
chmod -R u+w "$WORK/src"
cp -R "$HERE/shim" "$WORK/src/CPP/7zip/Bundles/Arc7"
# The CommandLineTools SDK's libc++.tbd lacks arm64 macOS; use Xcode's SDK.
# Xcode's build environment points the compilers elsewhere; reset them.
(cd "$WORK/src/CPP/7zip/Bundles/Arc7" && env -u SDKROOT -u MACOSX_DEPLOYMENT_TARGET \
  make -j"$(sysctl -n hw.ncpu)" -f ../../cmpl_mac_arm64.mak \
  CC="xcrun --sdk macosx clang" CXX="xcrun --sdk macosx clang++" >"$WORK/build.log" 2>&1) \
  || { tail -30 "$WORK/build.log" >&2; exit 1; }
mkdir -p "$HERE/lib"
cp "$WORK/src/CPP/7zip/Bundles/Arc7/b/m_arm64/7zarc.so" "$OUT"
install_name_tool -id "@rpath/lib7zarc.dylib" "$OUT"
cp "$WORK/src/DOC/License.txt" "$HERE/lib/License.txt"
echo "$STAMP" > "$HERE/lib/.stamp"
