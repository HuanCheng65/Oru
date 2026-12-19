#!/bin/bash
# Format-coverage matrix: every engine fully decodes every fmt/ sample.
# Usage: matrix.sh <corpus_dir>  -> TSV on stdout: sample, engine, PASS/FAIL, first error line
# PASS means the engine exited 0 after decoding (or testing) every entry.
set -u
C="$1/fmt"
HERE="$(cd "$(dirname "$0")" && pwd)"
LA="$HERE/build/la_probe"
RS="$HERE/probes/rs_probe/target/release/rs_probe"
# Official build: Homebrew's sevenzip is compiled without the RAR codecs.
SZ="${SZ:?set SZ to the official 7zz binary}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

samples=(deflate.zip deflate64.zip bzip2.zip lzma.zip ppmd.zip zipcrypto.zip aes256.zip
         ditto.zip zip64_70k.zip spanned.zip split.zip.001
         solid.7z bcj2.7z enc_data.7z enc_header.7z split.7z.001
         t.tar.gz t.tar.bz2 t.tar.xz t.tar.zst t.tar.lz4)
for f in "$C"/rar/*.rar; do
  b=$(basename "$f")
  # Only the first volume of a multi-volume set is an entry point.
  case "$b" in *part0[0-9][0-9][2-9].rar|*part0[2-9].rar|*part000[2-9].rar) continue;; esac
  samples+=("rar/$b")
done

pw_for() {
  case "$1" in
    zipcrypto.zip|aes256.zip|enc_*.7z) echo Secret1;;
    rar/*encrypted*) echo password;;
    *) echo "";;
  esac
}

row() {  # sample engine rc errfile
  local status=PASS
  [ "$3" -ne 0 ] && status=FAIL
  printf "%s\t%s\t%s\t%s\n" "$1" "$2" "$status" "$(grep -m1 -iE 'error|fail|unsupported|not|cannot|wrong' "$4" | cut -c1-90)"
}

for s in "${samples[@]}"; do
  f="$C/$s"; pw=$(pw_for "$s")
  # libarchive
  # libarchive needs every volume of a set passed together.
  vols="$f"
  case "$s" in
    spanned.zip) vols="$C/spanned.z01,$C/spanned.zip";;
    *.001|*part01.rar|*part0001.rar)
      base="${f%.001}"; base="${base%.part01.rar}"; base="${base%.part0001.rar}"
      vols=$(ls "$base".* | grep -E '\.(00[0-9]|part[0-9]+\.rar)$' | sort | paste -sd, -);;
  esac
  if [ -n "$pw" ]; then LA_PASS="$pw" "$LA" null "$vols"; else "$LA" null "$vols"; fi >"$TMP/o" 2>&1
  row "$s" libarchive $? "$TMP/o"
  # 7-Zip CLI
  "$SZ" t -bd -p"$pw" "$f" >"$TMP/o" 2>&1; row "$s" 7zz $? "$TMP/o"
  # XADMaster
  if [ -n "$pw" ]; then lsar -t -p "$pw" "$f" >"$TMP/o" 2>&1; else lsar -t "$f" >"$TMP/o" 2>&1; fi
  rc=$?; grep -qE '(^|[^0-9])[1-9][0-9]* failed' "$TMP/o" && rc=1; row "$s" xad $rc "$TMP/o"
  # Rust crates
  case "$s" in
    *.zip)    if [ -n "$pw" ]; then "$RS" zip-pass "$f" "$pw"; else "$RS" zip-null "$f"; fi >"$TMP/o" 2>&1; row "$s" rust $? "$TMP/o";;
    *.7z|*.7z.001) if [ -n "$pw" ]; then "$RS" 7z-null "$f" "$pw"; else "$RS" 7z-null "$f"; fi >"$TMP/o" 2>&1; row "$s" rust $? "$TMP/o";;
  esac
  # Apple ditto (ZIP family only)
  case "$s" in
    *.zip|*.zip.001) rm -rf "$TMP/d"; ditto -x -k "$f" "$TMP/d" >"$TMP/o" 2>&1; row "$s" ditto $? "$TMP/o";;
  esac
done
