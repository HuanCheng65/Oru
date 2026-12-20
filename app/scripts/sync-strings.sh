#!/bin/zsh
# Merges the strings the compiler found into AppShared/Localizable.xcstrings
# (new ones are added, gone ones marked stale). Run after a Debug build:
#   xcodebuild -project ProjectZip.xcodeproj -scheme ProjectZip -configuration Debug -derivedDataPath build/DD build
#   scripts/sync-strings.sh
set -euo pipefail
cd "${0:A:h}/.."
files=(${(f)"$(find build/DD/Build/Intermediates.noindex -name '*.stringsdata' -path '*/Debug/*' ! -name Snapshot.stringsdata)"})
(( ${#files} )) || { print -u2 "no .stringsdata: build the Debug configuration first"; exit 1 }
xcrun xcstringstool sync AppShared/Localizable.xcstrings --stringsdata "${files[@]}"
