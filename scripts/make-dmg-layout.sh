#!/bin/zsh
# Makes Resources/DMG/DS_Store, the Finder layout make-dmg.sh copies into every
# DMG: the background, icon positions and window size. Run it once, and again
# only when the layout changes. It asks Finder to arrange a temporary image, so
# macOS asks the owner once to let this app control Finder.
# Usage (from the repo root): scripts/make-dmg-layout.sh --control-finder
set -e
set -o pipefail
cd "$(dirname "$0")/.."

if [[ $# -ne 1 || "$1" != "--control-finder" ]]; then
  echo "usage: scripts/make-dmg-layout.sh --control-finder" >&2
  echo "It controls Finder, so macOS asks for permission; run it only on purpose." >&2
  exit 1
fi

BACKGROUND="Resources/DMG/background.tiff"
[[ -s "$BACKGROUND" ]] || { echo "error: $BACKGROUND is missing (swift scripts/make-dmg-background.swift)" >&2; exit 1; }

# Finder's layout records the path of the image it arranged, so make it in the
# shared /tmp: the template then names no user's own temporary folder.
WORK="$(mktemp -d "${HARIS_LAYOUT_TMP:-/tmp}/haris-layout.XXXXXX")"
MOUNT=""
cleanup() {
  if [[ -n "$MOUNT" ]] && ! hdiutil detach "$MOUNT" -force >/dev/null 2>&1; then
    echo "error: the layout image is still mounted at $MOUNT; eject it in Finder" >&2
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

# The same names as the real image; Finder keys positions by name.
SOURCE="$WORK/volume"
mkdir -p "$SOURCE/.background" "$SOURCE/Haris.app"
cp "$BACKGROUND" "$SOURCE/.background/background.tiff"
ln -s /Applications "$SOURCE/Applications"
for name in "READ ME FIRST.txt" "License Agreement.txt" "Third-Party Notices.txt"; do : > "$SOURCE/$name"; done

hdiutil create -volname Haris -srcfolder "$SOURCE" -ov -format UDRW "$WORK/layout.dmg" >/dev/null
MOUNT="$(hdiutil attach -readwrite -noverify -noautoopen "$WORK/layout.dmg" | tail -1 | awk -F'\t' '{print $NF}')"
[[ -d "$MOUNT" ]] || { echo "error: the layout image did not mount" >&2; exit 1; }

# Positions are icon centres in points from the window's top-left; they match
# the arrow and text drawn by scripts/make-dmg-background.swift.
osascript - "$MOUNT" <<'APPLESCRIPT'
on run argv
  tell application "Finder"
    set theDisk to item (POSIX file (item 1 of argv) as alias)
    open theDisk
    set theWindow to container window of theDisk
    set current view of theWindow to icon view
    set toolbar visible of theWindow to false
    set statusbar visible of theWindow to false
    set the bounds of theWindow to {200, 120, 840, 548}
    set theOptions to the icon view options of theWindow
    set arrangement of theOptions to not arranged
    set icon size of theOptions to 64
    set text size of theOptions to 12
    set background picture of theOptions to file ".background:background.tiff" of theDisk
    set position of item "Haris.app" of theDisk to {170, 170}
    set position of item "Applications" of theDisk to {470, 170}
    set position of item "READ ME FIRST.txt" of theDisk to {170, 312}
    set position of item "License Agreement.txt" of theDisk to {320, 312}
    set position of item "Third-Party Notices.txt" of theDisk to {470, 312}
    close theWindow
    open theDisk
    update theDisk without registering applications
    delay 2
    close container window of theDisk
  end tell
end run
APPLESCRIPT

# Finder writes the layout shortly after the window closes.
for _ in {1..20}; do [[ -s "$MOUNT/.DS_Store" ]] && break; sleep 0.5; done
[[ -s "$MOUNT/.DS_Store" ]] || { echo "error: Finder did not save a layout" >&2; exit 1; }
cp "$MOUNT/.DS_Store" "$WORK/DS_Store"
# Adopt the layout only once the image is really ejected.
hdiutil detach "$MOUNT" >/dev/null || { echo "error: could not eject the layout image; it is still mounted at $MOUNT" >&2; exit 1; }
MOUNT=""
mkdir -p Resources/DMG
mv "$WORK/DS_Store" Resources/DMG/DS_Store
echo "Wrote Resources/DMG/DS_Store"
