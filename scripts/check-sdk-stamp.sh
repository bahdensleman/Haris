#!/bin/zsh
# 1.1.1 T2: fails unless every slice of a binary was linked against this Mac's SDK
# (`xcrun --show-sdk-version`) with the given minimum macOS. SwiftPM's build engine
# stamps the deployment target as the SDK, and macOS then keeps the app's old look.
#   usage: scripts/check-sdk-stamp.sh <binary> <minimum macOS, like 13.0>
set -e
set -o pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: scripts/check-sdk-stamp.sh <binary> <minimum macOS>" >&2
  exit 2
fi
BINARY="$1"
MINIMUM="$2"
SDK="$(xcrun --show-sdk-version)"

archs="$(lipo -archs "$BINARY" 2>/dev/null)" || archs=""
if [[ -z "$archs" ]]; then
  echo "error: $BINARY is not a program with slices to check" >&2
  exit 1
fi

failed=0
for arch in ${=archs}; do
  # One line per LC_BUILD_VERSION: platform, minos, sdk. awk reads to the end, so
  # otool is never cut off mid-write.
  records="$(otool -arch "$arch" -l "$BINARY" | awk '
    $1 == "cmd" { found = ($2 == "LC_BUILD_VERSION") }
    found && $1 == "platform" { platform = $2 }
    found && $1 == "minos" { minos = $2 }
    found && $1 == "sdk" { print platform, minos, $2; found = 0 }')"
  if [[ -z "$records" ]]; then
    echo "error: $arch has no LC_BUILD_VERSION" >&2; failed=1; continue
  fi
  # Every record must be macOS's (platform 1) and current: another platform's
  # stamp must never stand in for an old macOS one.
  slice=0
  while read -r platform minos sdk; do
    if [[ "$platform" != "1" ]]; then
      echo "error: $arch has a build version for platform $platform, not macOS" >&2; slice=1
    fi
    if [[ "$sdk" != "$SDK" ]]; then
      echo "error: $arch was linked against SDK $sdk, not this Mac's SDK $SDK" >&2; slice=1
    fi
    if [[ "$minos" != "$MINIMUM" ]]; then
      echo "error: $arch needs macOS $minos, not $MINIMUM" >&2; slice=1
    fi
  done <<< "$records"
  if (( slice )); then failed=1; else echo "SDK stamp: $arch minos $MINIMUM, sdk $SDK"; fi
done
exit $failed
