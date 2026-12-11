#!/bin/zsh
# Builds a universal (arm64 + x86_64) Haris.app next to this script and (optionally)
# installs it to /Applications.
#   --plist-only  print the app's Info.plist and stop; nothing is built
#   --install     also copy the app to /Applications
# For a local update try only (release.sh refuses both):
#   HARIS_VERSION=2.0.1                             another version number
#   HARIS_FEED=http://127.0.0.1:8000/appcast.xml    a test feed on this Mac
set -e
set -o pipefail
cd "$(dirname "$0")"

VERSION="2.0.0"
MINIMUM_MACOS="13.0"
APP="Haris.app"
# Sparkle reads this address about once a day; it never changes (sales task 5).
FEED="https://haris.bysamra.com/appcast.xml"
# The owner's EdDSA public key. Not a secret: Sparkle installs only updates signed
# with its private half, which stays in the owner's login Keychain.
PUBLIC_KEY="mKUAKQB6Q46NHHvGsVImQ1cCZrwXpkUJh4cxmAlD9dw="

if [[ -n "$HARIS_VERSION" ]]; then
  if [[ ! "$HARIS_VERSION" =~ '^[0-9]+(\.[0-9]+){1,2}$' ]]; then
    echo "error: HARIS_VERSION must be a plain version number, like 1.0.1" >&2; exit 2
  fi
  VERSION="$HARIS_VERSION"
fi
if [[ -n "$HARIS_FEED" ]]; then
  if [[ ! "$HARIS_FEED" =~ '^http://(127\.0\.0\.1|localhost):[0-9]+/[A-Za-z0-9._/-]*$' ]]; then
    echo "error: HARIS_FEED must be a test feed on this Mac, like http://127.0.0.1:8000/appcast.xml" >&2; exit 2
  fi
  FEED="$HARIS_FEED"
fi

info_plist() {
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Haris</string>
  <key>CFBundleDisplayName</key><string>Haris</string>
  <key>CFBundleIdentifier</key><string>com.bysamra.Haris</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleExecutable</key><string>Haris</string>
  <key>CFBundleIconFile</key><string>Haris</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>$MINIMUM_MACOS</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHumanReadableCopyright</key><string>© 2026 Bahden. Free software under the GPL-3.0.</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSEnvironment</key><dict>
    <!-- Freed large blocks go back to macOS instead of being kept for reuse (sales task 3). -->
    <key>MallocLargeCache</key><string>0</string>
  </dict>
  <key>SUFeedURL</key><string>$FEED</string>
  <key>SUPublicEDKey</key><string>$PUBLIC_KEY</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
  <key>SUAllowsAutomaticUpdates</key><false/>
  <key>SUEnableSystemProfiling</key><false/>
</dict></plist>
PLIST
}

if [[ "$1" == "--plist-only" ]]; then
  info_plist
  exit 0
fi

# 1.1.1 T2: SwiftPM's build engine stamps the deployment target as the SDK, and macOS
# then keeps the old look. The linker is given the real SDK, for both slices.
SDK="$(xcrun --show-sdk-version)"
FLAGS=(--arch arm64 --arch x86_64 -Xlinker -platform_version -Xlinker macos -Xlinker "$MINIMUM_MACOS" -Xlinker "$SDK")
swift build -c release "${FLAGS[@]}"
BIN_DIR="$(swift build -c release "${FLAGS[@]}" --show-bin-path)"
BIN="$BIN_DIR/BatteryBar"  # the SwiftPM target keeps its internal name
[[ -x "$BIN" ]] || { echo "error: built binary not found at $BIN" >&2; exit 1; }
[[ -d "$BIN_DIR/Sparkle.framework" ]] || { echo "error: Sparkle.framework not found in $BIN_DIR" >&2; exit 1; }
# Before Haris.app is made: an old-SDK binary must never be packaged. Sparkle is
# prebuilt with its own stamp, so only Haris is checked.
./scripts/check-sdk-stamp.sh "$BIN" "$MINIMUM_MACOS"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Haris"
# Sparkle lives in Contents/Frameworks, where Haris looks for it. Its XPC services
# are only for sandboxed apps, and Haris isn't sandboxed.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
ditto "$BIN_DIR/Sparkle.framework" "$SPARKLE"
rm -rf "$SPARKLE/XPCServices" "$SPARKLE/Versions/B/XPCServices"
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Haris"
cp Resources/Haris.icns "$APP/Contents/Resources/Haris.icns"
cp "Third-Party Notices.txt" "$APP/Contents/Resources/"
info_plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
# Removing the XPC services changed Sparkle, so it is signed again before the app.
codesign --force --sign - "$SPARKLE"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "Built: $(pwd)/$APP ($(lipo -archs "$APP/Contents/MacOS/Haris"))"
echo "Note: enable Launch at Login only from the copy in the Applications folder (open it from there first)."

if [[ "$1" == "--install" ]]; then
  rm -rf "/Applications/$APP"
  cp -R "$APP" /Applications/
  echo "Installed to /Applications/$APP"
fi
