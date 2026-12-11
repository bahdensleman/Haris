#!/bin/zsh
# Prints the appcast Sparkle reads (sales task 5): one item, the newest Haris.
#   ./make-appcast.sh <version> <sign_update output> [download folder URL]
# The second argument is sign_update's output as it is:
#   sparkle:edSignature="..." length="..."
# The folder defaults to https://haris.bysamra.com/download; a local try may use
# a test server on this Mac, such as http://127.0.0.1:8000.
set -e
set -o pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "usage: ./make-appcast.sh <version> <sign_update output> [download folder URL]" >&2
  exit 2
fi
VERSION="$1"
SIGNATURE="$2"
FOLDER="${3:-https://haris.bysamra.com/download}"
# Everything is checked, so nothing unexpected ever lands in the XML.
if [[ ! "$VERSION" =~ '^[0-9]+(\.[0-9]+){1,2}$' ]]; then
  echo "error: the version must be a plain version number, like 1.0.1" >&2; exit 2
fi
if [[ ! "$SIGNATURE" =~ '^sparkle:edSignature="[A-Za-z0-9+/]+={0,2}" length="[0-9]+"$' ]]; then
  echo "error: the signature must be sign_update's output: sparkle:edSignature=\"...\" length=\"...\"" >&2; exit 2
fi
if [[ ! "$FOLDER" =~ '^(https://haris\.bysamra\.com(/[A-Za-z0-9._-]+)*|http://(127\.0\.0\.1|localhost):[0-9]+)$' ]]; then
  echo "error: updates come from haris.bysamra.com, or a test server on this Mac" >&2; exit 2
fi
DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
# 1.1.1 T6: the update window shows this version's own notes page, from the same site.
ORIGIN="$(print -r -- "$FOLDER" | sed -E 's#^(https?://[^/]+).*#\1#')"

cat <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Haris</title>
    <link>https://haris.bysamra.com/</link>
    <item>
      <title>Haris $VERSION</title>
      <pubDate>$DATE</pubDate>
      <sparkle:version>$VERSION</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0.0</sparkle:minimumSystemVersion>
      <sparkle:releaseNotesLink>$ORIGIN/releases/$VERSION.html</sparkle:releaseNotesLink>
      <enclosure url="$FOLDER/Haris-$VERSION.zip" type="application/octet-stream" $SIGNATURE/>
    </item>
  </channel>
</rss>
XML
