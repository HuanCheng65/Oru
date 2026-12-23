#!/bin/zsh
# Builds Oru for installing outside the App Store: signed with a Developer
# ID Application certificate, hardened runtime and secure timestamps on
# every executable, packed in a disk image, notarized by Apple and stapled,
# so Gatekeeper opens it on any Mac.
#
# Once per Mac:
#   1. A Developer ID Application certificate in the login keychain
#      (Xcode › Settings › Accounts › Manage Certificates › + ›
#      Developer ID Application; only the account holder can create one).
#   2. Notarization credentials under the profile "oru-notary", in the login
#      keychain's file: kept where notarytool puts them by itself, they
#      have repeatedly gone missing.
#        xcrun notarytool store-credentials oru-notary --apple-id <Apple ID> --team-id <team ID> \
#          --keychain ~/Library/Keychains/login.keychain-db
#      It asks for an app-specific password (account.apple.com ›
#      Sign-In and Security › App-Specific Passwords).
#   3. The key updates are signed with, in the keychain under the account
#      "moe.rion.oru" (made once with Sparkle's generate_keys; its public
#      half is SUPublicEDKey in project.yml).
#
# Usage: scripts/release.sh   → in build/release, for Apple silicon
# Oru-<version>.dmg and appcast.xml, the feed installed copies read; for Intel
# Oru-<version>-Intel.dmg and appcast-intel.xml. All four go into the GitHub
# release v<version>.
set -euo pipefail
setopt extended_glob
cd "${0:A:h}/.."
NOTARY=(--keychain-profile oru-notary --keychain ~/Library/Keychains/login.keychain-db)
RELEASE=build/release
READY=()

ids=(${(f)"$(security find-identity -v -p codesigning)"})
dev=(${(M)ids:#*\"Developer ID Application: *})
(( ${#dev} == 1 )) || { print -u2 "need exactly one Developer ID Application certificate in the keychain; found ${#dev}"; exit 1 }
IDENTITY=${${dev[1]#*\"}%\"*}
# The team is the certificate's organizational unit.
TEAM=$(security find-certificate -c "$IDENTITY" -p | openssl x509 -noout -subject -nameopt multiline | awk -F' = ' '/organizationalUnitName/ {print $2}')
[[ $TEAM == [A-Z0-9](#c10) ]] || { print -u2 "cannot read the team ID from the certificate: '$TEAM'"; exit 1 }
print "Signing as: $IDENTITY"

rm -rf "${RELEASE:?}"
mkdir -p "$RELEASE"
xcodegen -q

# Intel's has a feed of its own, so that no Mac is offered the other's.
for ARCH in arm64 x86_64; do
  case $ARCH in
    arm64) SUFFIX= FEED=appcast.xml ;;
    x86_64) SUFFIX=-Intel FEED=appcast-intel.xml ;;
  esac
  OUT=$RELEASE/$ARCH
  mkdir "$OUT"
  print "Building for $ARCH"
  # Debug-only entitlements (get-task-allow) are not injected; notarization refuses them.
  if ! xcodebuild -project Oru.xcodeproj -scheme Oru -configuration Release -derivedDataPath "$OUT/DD" ARCHS=$ARCH \
      CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM="$TEAM" \
      ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS=--timestamp CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
      build >"$OUT/build.log" 2>&1; then
    grep -E "error:" "$OUT/build.log" >&2 || tail -30 "$OUT/build.log" >&2
    exit 1
  fi
  APP="$OUT/DD/Build/Products/Release/Oru.app"
  VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")

  # What notarization checks, checked here first with a clearer message.
  codesign --verify --deep --strict "$APP"
  for code in "$APP" "$APP"/Contents/PlugIns/*.appex "$APP"/Contents/Library/Spotlight/*.mdimporter "$APP"/Contents/XPCServices/*.xpc \
      "$APP"/Contents/Frameworks/Sparkle.framework/Versions/B/{XPCServices/*.xpc,Autoupdate,Updater.app,Sparkle} ${(f)"$(find "$APP" -name '*.dylib')"}; do
    info=$(codesign -dv --verbose=2 "$code" 2>&1)
    [[ $info == *"TeamIdentifier=$TEAM"* ]] || { print -u2 "$code: not signed by team $TEAM"; exit 1 }
    [[ $info == *"Timestamp="* ]] || { print -u2 "$code: no secure timestamp"; exit 1 }
    if [[ $code != *.dylib ]]; then
      [[ $info == *"(runtime)"* ]] || { print -u2 "$code: hardened runtime is off"; exit 1 }
    fi
    if codesign -d --entitlements - --xml "$code" 2>/dev/null | grep -q get-task-allow; then
      print -u2 "$code: carries get-task-allow"; exit 1
    fi
  done

  DMG="$OUT/Oru-$VERSION$SUFFIX.dmg"
  mkdir -p "$OUT/dmg"
  ditto "$APP" "$OUT/dmg/Oru.app"
  ln -s /Applications "$OUT/dmg/Applications"
  # Its window is laid out on a writable copy, then packed.
  hdiutil create -quiet -volname Oru -srcfolder "$OUT/dmg" -fs HFS+ -format UDRW "$OUT/layout.dmg"
  clang -fobjc-arc -framework AppKit -framework CoreServices scripts/dmg-window.m -o "$OUT/dmg-window"
  mkdir "$OUT/volume"
  hdiutil attach -quiet -nobrowse -mountpoint "$OUT/volume" "$OUT/layout.dmg"
  "$OUT/dmg-window" "$OUT/volume" Resources/DiskImage/background.svg
  hdiutil detach -quiet "$OUT/volume"
  hdiutil convert -quiet "$OUT/layout.dmg" -format UDZO -o "$DMG"
  rm -rf "$OUT/layout.dmg" "$OUT/dmg-window" "$OUT/volume"
  codesign --sign "$IDENTITY" --timestamp "$DMG"

  print "Notarizing (usually a few minutes)…"
  xcrun notarytool submit "$DMG" "${NOTARY[@]}" --wait --output-format json >"$OUT/notary.json"
  outcome=$(plutil -extract status raw "$OUT/notary.json")
  if [[ $outcome != Accepted ]]; then
    id=$(plutil -extract id raw "$OUT/notary.json")
    xcrun notarytool log "$id" "${NOTARY[@]}" "$OUT/notary-log.json"
    print -u2 "notarization: $outcome; Apple's report is in $OUT/notary-log.json"
    exit 1
  fi
  xcrun stapler staple -q "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"

  # The feed is made in a folder of its own: every archive beside it would be
  # taken for a release. It opens the image to read the version, and signs it.
  SPARKLE="$OUT/DD/SourcePackages/artifacts/sparkle/Sparkle/bin"
  mkdir "$OUT/feed"
  ditto "$DMG" "$OUT/feed/${DMG:t}"
  "$SPARKLE/generate_appcast" --account moe.rion.oru --maximum-deltas 0 \
    --download-url-prefix "https://github.com/HuanCheng65/Oru/releases/download/v$VERSION/" \
    -o "$OUT/$FEED" "$OUT/feed"
  grep -q 'sparkle:edSignature=' "$OUT/$FEED" || { print -u2 "the update in $OUT/$FEED is not signed"; exit 1 }

  # The build registered its copies of Oru with Launch Services; left in
  # place they would show up beside the installed app (Open With, Login
  # Items & Extensions). Only the disk image is kept.
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP"
  rm -rf "${OUT:?}/DD" "${OUT:?}/dmg" "${OUT:?}/feed"
  mv "$DMG" "$OUT/$FEED" "$RELEASE"
  rm -rf "${OUT:?}"
  READY+=("$RELEASE/${DMG:t}" "$RELEASE/$FEED")
done
print "Ready: $READY"
