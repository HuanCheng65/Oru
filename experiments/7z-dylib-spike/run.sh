#!/bin/bash
# Runs the spike over the engine-eval corpus.
# Usage: run.sh <path-to-7zcl> <corpus-fmt-dir> <scratch-dir>
# SPIKE_FMT picks the handler by its format id (07 7z, 03 Rar, CC Rar5,
# 01 zip, EA split); SPIKE_INNER_FMT opens the split handler's single
# item as that format; SPIKE_PW is handed out only through the password
# callbacks; SPIKE_ABORT_AT returns E_ABORT from SetCompleted.
set -uo pipefail
CL=$1; C=$2; W=$3
mkdir -p "$W/trunc"
head -c 150000 "$C/solid.7z" > "$W/trunc/solid_half.7z"
f="$C/rar/test_read_format_rar5_solid.rar"
head -c $(( $(stat -f %z "$f") * 2 / 3 )) "$f" > "$W/trunc/rar5_2of3.rar"
while read -r label fmt inner pw abort path; do
  d=$(mktemp -d "$W/run.XXXX")
  envs=(SPIKE_FMT=$fmt)
  [ "$inner" != - ] && envs+=(SPIKE_INNER_FMT=$inner)
  [ "$pw" != - ] && envs+=(SPIKE_PW=$pw)
  [ "$abort" != - ] && envs+=(SPIKE_ABORT_AT=$abort)
  out=$(cd "$d" && env "${envs[@]}" "$CL" x "$path" 2>&1)
  echo "== $label files=$(find "$d" -type f | wc -l | tr -d ' ')"
  echo "$out" | grep -E '^SPIKE (open|extract result|item result=[1-9]|arc|inner|volume|abort|total)|password callback' | sort | uniq -c
  rm -rf "$d"
done <<LIST
7z-solid 07 - - - $C/solid.7z
7z-abort 07 - - 100000 $C/solid.7z
7z-header-enc 07 - Secret1 - $C/enc_header.7z
7z-header-enc-no-pw 07 - - - $C/enc_header.7z
7z-header-enc-wrong 07 - nope - $C/enc_header.7z
7z-data-enc-wrong 07 - nope - $C/enc_data.7z
7z-truncated 07 - - - $W/trunc/solid_half.7z
rar4 03 - - - $C/rar/test_read_format_rar.rar
rar4-encrypted 03 - password - $C/rar/test_read_format_rar4_encrypted.rar
rar4-encnames-wrong 03 - nope - $C/rar/test_read_format_rar4_encrypted_filenames.rar
rar4-multivolume 03 - - - $C/rar/test_read_format_rar_multivolume.part0001.rar
rar5-solid CC - - - $C/rar/test_read_format_rar5_solid.rar
rar5-encrypted CC - password - $C/rar/test_read_format_rar5_encrypted.rar
rar5-encnames-no-pw CC - - - $C/rar/test_read_format_rar5_encrypted_filenames.rar
rar5-truncated CC - - - $W/trunc/rar5_2of3.rar
rar5-multiarchive CC - - - $C/rar/test_read_format_rar5_multiarchive.part01.rar
zip-spanned 01 - - - $C/spanned.zip
7z-split EA 07 - - $C/split.7z.001
LIST
