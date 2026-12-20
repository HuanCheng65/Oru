#!/bin/bash
# Builds 7z.so from the pinned 7-Zip source and the patched Client7z
# spike next to it. Usage: build.sh <work-dir>
set -euo pipefail
W=$1
HERE=$(cd "$(dirname "$0")" && pwd)
URL=https://github.com/ip7z/7zip/releases/download/26.06/7z2606-src.tar.xz
SHA=a4e374c8f864f51df48c2cfd0e1413ec3b2ea030deae852d6a655402ebb61ac4
mkdir -p "$W/src"
curl -sSLf -o "$W/7z2606-src.tar.xz" "$URL"
echo "$SHA  $W/7z2606-src.tar.xz" | shasum -a 256 -c -
tar -xf "$W/7z2606-src.tar.xz" -C "$W/src"
chmod -R u+w "$W/src"
# The CommandLineTools SDK's libc++.tbd lacks arm64 macOS; use Xcode's SDK.
CXX="xcrun --sdk macosx clang++"; CC="xcrun --sdk macosx clang"
(cd "$W/src/CPP/7zip/Bundles/Format7zF" && make -j10 -f ../../cmpl_mac_arm64.mak CC="$CC" CXX="$CXX")
# The patch is LF-only; the pristine source is CRLF.
(cd "$W/src" && sed -i '' 's/\r$//' CPP/7zip/UI/Client7z/Client7z.cpp && patch -p1 < "$HERE/Client7z.patch")
(cd "$W/src/CPP/7zip/UI/Client7z" && make -j10 -f makefile.gcc CC="$CC" CXX="$CXX" MY_ARCH="-arch arm64 -mmacosx-version-min=11.0" O=b)
cp "$W/src/CPP/7zip/Bundles/Format7zF/b/m_arm64/7z.so" "$W/src/CPP/7zip/UI/Client7z/b/"
echo "$W/src/CPP/7zip/UI/Client7z/b/7zcl"
