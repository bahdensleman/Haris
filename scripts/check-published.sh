#!/bin/zsh
# 1.1.1 T6: run after the site deploys a release. Checks that haris.bysamra.com serves
# what release.sh made: the DMG, the update zip and the appcast match dist/, the appcast
# names this version with the zip's address and length in Sparkle's own namespace, its
# EdDSA signature matches the public key in build.sh, and the version's notes page is live.
#   usage: scripts/check-published.sh <version, like 1.1.1>
set -e
set -o pipefail
cd "$(dirname "$0")/.."

if [[ $# -ne 1 || ! "$1" =~ '^[0-9]+(\.[0-9]+){1,2}$' ]]; then
  echo "usage: scripts/check-published.sh <version, like 1.1.1>" >&2
  exit 2
fi
VERSION="$1"
SITE="https://haris.bysamra.com"
PUBLIC_KEY="$(sed -n 's/^PUBLIC_KEY="\(.*\)"$/\1/p' build.sh)"
LIVE="$(mktemp -d)"
trap 'rm -rf "$LIVE"' EXIT

failed=0
problem() { echo "error: $*" >&2; failed=1; }
# fetch <path on the site> <file name> <what it is>
fetch() {
  curl -fsSL --proto '=https' --max-time 300 -o "$LIVE/$2" "$SITE/$1" && return 0
  problem "could not download the $3 ($SITE/$1)"
  return 1
}

for entry in "download/Haris-$VERSION.dmg" "download/Haris-$VERSION.zip" appcast.xml; do
  file="${entry:t}"
  fetch "$entry" "$file" "$file" || continue
  live="$(shasum -a 256 < "$LIVE/$file" | cut -d' ' -f1)"
  if [[ ! -f "dist/$file" ]]; then
    problem "dist/$file is missing, so the live $file can't be compared"
  elif [[ "$live" != "$(shasum -a 256 < "dist/$file" | cut -d' ' -f1)" ]]; then
    problem "the live $file differs from dist/$file"
  else
    echo "ok: $file matches dist/ (SHA-256 $live)"
  fi
done

if [[ -f "$LIVE/appcast.xml" ]]; then
  # Only what Sparkle reads: its namespace, under /rss/channel/item. VERSION is a plain
  # version number, so it is safe inside the XPath.
  NS="http://www.andymatuschak.org/xml-namespaces/sparkle"
  sparkle() { print -r -- "*[namespace-uri()='$NS' and local-name()='$1']"; }
  item="/rss/channel/item[$(sparkle version)='$VERSION']"
  field() { xmllint --xpath "string($item/$1)" "$LIVE/appcast.xml" 2>/dev/null || true; }
  if [[ "$(xmllint --xpath "count($item)" "$LIVE/appcast.xml" 2>/dev/null || true)" != "1" ]]; then
    problem "the live appcast has no single item for $VERSION"
  else
    short="$(field "$(sparkle shortVersionString)")"
    [[ "$short" == "$VERSION" ]] || problem "the live appcast shows $VERSION as '$short'"
    url="$(field "enclosure/@url")"
    [[ "$url" == "$SITE/download/Haris-$VERSION.zip" ]] || problem "the live appcast's $VERSION downloads '$url'"
    zip="$LIVE/Haris-$VERSION.zip"
    if [[ -f "$zip" ]]; then
      length="$(field "enclosure/@length")"
      size="$(stat -f %z "$zip")"
      [[ "$length" == "$size" ]] || problem "the live appcast's length '$length' isn't the zip's size $size"
      signature="$(field "enclosure/@*[namespace-uri()='$NS' and local-name()='edSignature']")"
      if swift scripts/verify-eddsa.swift "$PUBLIC_KEY" "$signature" "$zip"; then
        echo "ok: the zip's EdDSA signature matches build.sh's public key"
      else
        problem "the zip's EdDSA signature in the live appcast doesn't match build.sh's public key"
      fi
    fi
    notes="$(field "$(sparkle releaseNotesLink)")"
    if [[ "$notes" != "$SITE/releases/$VERSION.html" ]]; then
      problem "the live appcast's notes link is '$notes', not $SITE/releases/$VERSION.html"
    elif fetch "releases/$VERSION.html" notes.html "release notes page"; then
      if grep -qF -- "<h1>Haris $VERSION</h1>" "$LIVE/notes.html"; then
        echo "ok: the notes page for $VERSION is live"
      else
        problem "the live notes page isn't headed Haris $VERSION"
      fi
    fi
  fi
fi

if (( failed )); then
  echo "PUBLISHED CHECK FAILED: Haris $VERSION" >&2
  exit 1
fi
echo "PUBLISHED CHECK PASSED: Haris $VERSION on $SITE matches dist/"
