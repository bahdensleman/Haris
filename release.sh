#!/bin/zsh
# Builds Haris.app, signs it with the Developer ID Application certificate
# in the keychain (hardened runtime, secure timestamp), has Apple notarize it and
# staples the ticket, then does the same for the DMG.
#
# Sales task 5: it also makes the update Sparkle downloads, dist/Haris-<version>.zip,
# signs it with the owner's EdDSA key (sign_update reads it from the login keychain)
# and writes dist/appcast.xml for haris.bysamra.com.
#
# Notary credentials come only from the keychain profile the owner saved with
#   xcrun notarytool store-credentials "BatteryBar"
# No Apple ID, team ID or password is ever passed here or written anywhere.
#
# --dry-run prints each step instead of running it.
set -e
set -o pipefail
cd "$(dirname "$0")"

# Anything but a lone --dry-run is refused before the keychain is looked at,
# so a typo never starts a real release.
DRY_RUN=0
if [[ $# -eq 1 && "$1" == "--dry-run" ]]; then
  DRY_RUN=1
elif [[ $# -ne 0 ]]; then
  echo "usage: ./release.sh [--dry-run]" >&2
  exit 2
fi
# A local try's test feed or version must never ship.
if [[ -n "$HARIS_FEED$HARIS_VERSION" ]]; then
  echo "error: HARIS_FEED and HARIS_VERSION are only for local tries with build.sh; unset them first." >&2
  exit 2
fi
PROFILE="BatteryBar"
APP="Haris.app"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
SIGN_UPDATE=".build/artifacts/sparkle/Sparkle/bin/sign_update"
VERSION="$(sed -n 's/^VERSION="\(.*\)"$/\1/p' build.sh)"
MINIMUM_MACOS="$(sed -n 's/^MINIMUM_MACOS="\(.*\)"$/\1/p' build.sh)"
DMG="dist/Haris-$VERSION.dmg"
ZIP="dist/Haris-notarize.zip"
UPDATE="dist/Haris-$VERSION.zip"

# The certificate is used by its SHA-1 only: its name holds the owner's name and team.
IDENTITY="$(security find-identity -v -p codesigning | awk '/"Developer ID Application: / { print $2; exit }')"
if [[ -z "$IDENTITY" ]]; then
  echo "error: no Developer ID Application certificate in your keychain." >&2
  echo "Create one in Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application." >&2
  exit 1
fi

step() {
  echo "+ $*"
  (( DRY_RUN )) || "$@"
}

# notarytool can finish without error while Apple rejected the upload: check the status.
notarize() {
  echo "+ xcrun notarytool submit $1 --keychain-profile $PROFILE --wait"
  (( DRY_RUN )) && return 0
  local out
  out="$(xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait 2>&1)" || true
  print -r -- "$out"
  if [[ "$out" != *"status: Accepted"* ]]; then
    echo "error: Apple did not accept $1. See why: xcrun notarytool log <submission id> --keychain-profile $PROFILE" >&2
    exit 1
  fi
}

# The update: the stapled app, signed with the owner's EdDSA key, and the appcast naming it.
appcast() {
  echo "+ $SIGN_UPDATE $UPDATE"
  echo "+ ./make-appcast.sh $VERSION <signature> > dist/appcast.xml"
  (( DRY_RUN )) && return 0
  local signature
  signature="$("$SIGN_UPDATE" "$UPDATE")"
  ./make-appcast.sh "$VERSION" "$signature" > dist/appcast.xml
}

step ./build.sh
# 1.1.1 T2: checked again here, so a changed build.sh can't ship an old-SDK app.
step ./scripts/check-sdk-stamp.sh "$APP/Contents/MacOS/Haris" "$MINIMUM_MACOS"
# Sparkle's helpers first, inside out, then the app.
for part in "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE/Versions/B/Updater.app" "$SPARKLE"; do
  step codesign --force --options runtime --timestamp --sign "$IDENTITY" "$part"
done
step codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
step codesign --verify --deep --strict --verbose=2 "$APP"
if (( ! DRY_RUN )); then
  mkdir -p dist
  trap 'rm -f "$ZIP"' EXIT
fi
step ditto -c -k --keepParent "$APP" "$ZIP"
notarize "$ZIP"
step xcrun stapler staple "$APP"
step ditto -c -k --sequesterRsrc --keepParent "$APP" "$UPDATE"
appcast
step ./make-dmg.sh --prebuilt --notarized
step codesign --force --timestamp --sign "$IDENTITY" "$DMG"
notarize "$DMG"
step xcrun stapler staple "$DMG"
step spctl --assess --type execute --verbose=2 "$APP"
step spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
# The checksum of the finished DMG: signing and stapling changed the file.
step shasum -a 256 "$DMG"
(( DRY_RUN )) || echo "Release ready: $DMG ($(du -h "$DMG" | cut -f1)), update $UPDATE and dist/appcast.xml"
(( DRY_RUN )) || echo "After the site deploys: scripts/check-published.sh $VERSION, then fill in docs/releases/$VERSION.md"
