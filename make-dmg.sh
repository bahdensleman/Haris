#!/bin/zsh
# Builds Haris.app and packages it as dist/Haris-<version>.dmg
# (app + Applications symlink + "READ ME FIRST.txt"), with the committed
# Finder background and layout from Resources/DMG (made once by
# scripts/make-dmg-layout.sh; packaging never automates Finder).
#   --prebuilt     package the Haris.app already here (release.sh signed it)
#   --notarized    the READ ME for a signed and notarized app
#   --readme-only  print the READ ME and stop
set -e
set -o pipefail
cd "$(dirname "$0")"

READ_ME_ONLY=0 PREBUILT=0 NOTARIZED=0
for arg in "$@"; do
  case "$arg" in
    --readme-only) READ_ME_ONLY=1 ;;
    --prebuilt) PREBUILT=1 ;;
    --notarized) NOTARIZED=1 ;;
    *) echo "error: unknown option $arg" >&2; exit 1 ;;
  esac
done

# The version build.sh writes into the app.
VERSION="$(sed -n 's/^VERSION="\(.*\)"$/\1/p' build.sh)"

first_launch() {
  if (( NOTARIZED )); then
    cat <<TXT
FIRST LAUNCH
Haris is signed and notarized by Apple, so it opens normally. The first
time, macOS may ask you to confirm opening an app downloaded from the internet:
click Open.
TXT
  else
    cat <<TXT
FIRST LAUNCH (the app is not notarized)
macOS will block the first launch with a message that it cannot verify the app.
- macOS 15 and later: click Done, then open System Settings > Privacy & Security,
  scroll down to the message about Haris and click "Open Anyway", then confirm.
- macOS 13-14: you can also right-click (Control-click) Haris.app > Open > Open.
You only need to do this once.
TXT
  fi
}

readme() {
  cat <<TXT
Haris $VERSION - menu bar system monitor

INSTALL
1. Drag Haris.app onto the Applications folder in this window.
2. Open Haris from Applications.

$(first_launch)

LAUNCH AT LOGIN
Open Haris's Settings and enable "Launch at Login".
Use the "Menu Bar Items" card on the Menu Bar page to hide modules
you don't need.

UNINSTALL
Quit Haris from its menu and move it from Applications to the Trash.

LICENSE
By installing or using Haris you agree to "License Agreement.txt" in this window.
TXT
}

if (( READ_ME_ONLY )); then readme; exit 0; fi

BACKGROUND="Resources/DMG/background.tiff"
LAYOUT="Resources/DMG/DS_Store"
for asset in "$BACKGROUND" "$LAYOUT"; do
  [[ -s "$asset" ]] || { echo "error: $asset is missing (see scripts/make-dmg-layout.sh)" >&2; exit 1; }
done

(( PREBUILT )) || ./build.sh
APP="Haris.app"
DMG="dist/Haris-$VERSION.dmg"

# The image is made and verified in a work folder, and only then moved into dist.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/haris-dmg.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
STAGING="$WORK/volume"
mkdir -p "$STAGING/.background"
ditto "$APP" "$STAGING/$APP"
ln -s /Applications "$STAGING/Applications"
readme > "$STAGING/READ ME FIRST.txt"
cp EULA.txt "$STAGING/License Agreement.txt"
cp "Third-Party Notices.txt" "$STAGING/"
# The layout finds its background on a volume named Haris.
cp "$BACKGROUND" "$STAGING/.background/background.tiff"
cp "$LAYOUT" "$STAGING/.DS_Store"

mkdir -p dist
rm -f "$DMG"
hdiutil create -volname Haris -srcfolder "$STAGING" -ov -format UDZO "$WORK/Haris.dmg" >/dev/null
hdiutil verify "$WORK/Haris.dmg" >/dev/null
mv "$WORK/Haris.dmg" "$DMG"

echo "DMG: $(pwd)/$DMG"
# release.sh signs and staples it next, which changes the file: it prints the final checksum.
(( PREBUILT )) && exit 0
echo "Size: $(du -h "$DMG" | cut -f1) ($(stat -f %z "$DMG") bytes)"
echo "SHA-256: $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
