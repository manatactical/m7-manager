#!/bin/bash
# Build, notarize and publish a release: DMG + Sparkle appcast on GitHub
# Usage: ./release.sh [version] ["release notes"]
#   version defaults to the latest release with its last number bumped (1.0 -> 1.1), or 1.0 for the first release;
#   notes default to the commits since that release's tag, rewritten for users by `claude -p` (raw commit
#   subjects if claude is missing or fails; "First release" if none), shown for confirmation before the build.
set -e

cd "$(dirname "$0")"

REPO="manatactical/m7-manager"
APP_NAME="M7Manager"
RELEASE_DIR="${RELEASE_DIR:-$HOME/Documents/Coding/Releases/M7Manager}"

# The build number is the commit count, so only committed code may be released.
if [ -n "$(git status --porcelain)" ]; then
  echo "Working tree is dirty: commit first." >&2
  exit 1
fi
# gh release create tags the remote branch head, so it must be this exact commit.
git fetch -q origin
if [ "$(git rev-parse HEAD)" != "$(git rev-parse '@{u}')" ]; then
  echo "HEAD is not the pushed origin branch head: push first." >&2
  exit 1
fi

OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT

# "release not found" on a repo without releases is expected; any other gh failure (auth, network) must stop us.
if ! PREV=$(gh release view --repo "$REPO" --json tagName -q .tagName 2>"$OUT/gh-err"); then
  grep -q "release not found" "$OUT/gh-err" || { cat "$OUT/gh-err" >&2; exit 1; }
  PREV=""
fi
if [ -n "$PREV" ]; then
  PREV="${PREV#v}"
  VERSION="${1:-${PREV%.*}.$(( ${PREV##*.} + 1 ))}"
  # Each release tags its source commit in this repo, so the next one knows what changed.
  NOTES="${2:-$(git log "v$PREV..HEAD" --no-merges --format='- %s')}"
  if [ -z "$NOTES" ]; then
    echo "No commits since v$PREV: nothing to release." >&2
    exit 1
  fi
  if [ -z "${2:-}" ] && command -v claude >/dev/null; then
    echo "==> Writing release notes with Claude..."
    if NICE=$(git log "v$PREV..HEAD" --no-merges --format='- %s%n%b' | claude -p "Write release notes for M7 Manager, a macOS menu bar app for the GL.iNet Mudi 7 travel router (battery charge limit, status, data usage). From the commit messages on stdin, write 2 to 6 short bullet points starting with '- ' for end users: what is new, improved or fixed, in plain language. Leave out build, refactor and internal-only changes, commit hashes and file names. Output only the bullets, no heading, intro or closing line.") && [ -n "$NICE" ]; then
      NOTES="$NICE"
    else
      echo "claude failed: using the commit subjects." >&2
    fi
  fi
else
  VERSION="${1:-1.0}"
  NOTES="${2:-First release}"
fi
# The app only offers a router update when GLBL_VERSION went up: a changed script must raise it.
if [ -n "$PREV" ] && ! git diff --quiet "v$PREV" HEAD -- router/glbattlimit router/glbattlimit-ssh; then
  OLD_GLBL=$(git show "v$PREV:router/glbattlimit" | sed -n 's/^GLBL_VERSION=//p')
  if [ "$(sed -n 's/^GLBL_VERSION=//p' router/glbattlimit)" -le "$OLD_GLBL" ]; then
    echo "The router script changed since v$PREV: raise GLBL_VERSION above $OLD_GLBL in router/glbattlimit." >&2
    exit 1
  fi
fi
# The router README's install command pins this tag and the script's hash: they must match what ships.
SUM=$(shasum -a 256 router/glbattlimit | cut -d' ' -f1)
if [ "$(grep -c "TAG=v$VERSION " router/README.md)" != 3 ] || [ "$(grep -c "$SUM  glbattlimit.new" router/README.md)" != 3 ]; then
  echo "router/README.md: set the 3 install commands to TAG=v$VERSION and SHA-256 $SUM" >&2
  exit 1
fi
echo "==> Releasing $VERSION (previous: ${PREV:-none})"
echo "$NOTES"
# Generated notes go public on GitHub and in the update window, so a human confirms them first.
if [ -z "${2:-}" ] && [ -t 0 ]; then
  read -r -p "Press Enter to build and publish with these notes, Ctrl-C to stop: " _
fi

# Resolved before the build so a missing sign_update fails fast, not after notarization.
# Resolved into $OUT (deleted on exit) so no build cache is left in the repo.
swift package resolve --scratch-path "$OUT/spm"
SIGN_UPDATE=$(find "$OUT/spm/artifacts" -path '*Sparkle/bin/sign_update' -type f | head -1)
if [ -z "$SIGN_UPDATE" ] || [ ! -x "$SIGN_UPDATE" ]; then
  echo "sign_update not found: Sparkle package did not resolve." >&2
  exit 1
fi

echo "==> Building and notarizing $VERSION..."
RELEASE_DIR="$RELEASE_DIR" ./build-release.sh "$VERSION"
DMG="$RELEASE_DIR/$APP_NAME.dmg"

echo "==> Signing DMG for Sparkle..."
SIGNATURE=$("$SIGN_UPDATE" "$DMG")
BUILD=$(defaults read "$RELEASE_DIR/M7 Manager.app/Contents/Info.plist" CFBundleVersion)

echo "==> Writing appcast..."
# CDATA can't contain "]]>"; split it so arbitrary notes stay valid XML.
SAFE_NOTES="${NOTES//]]>/]]]]><![CDATA[>}"
cat > "$OUT/appcast.xml" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>M7 Manager</title>
    <item>
      <title>M7 Manager $VERSION</title>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <description sparkle:format="plain-text"><![CDATA[$SAFE_NOTES]]></description>
      <enclosure url="https://github.com/$REPO/releases/download/v$VERSION/$APP_NAME.dmg" type="application/octet-stream" $SIGNATURE/>
    </item>
  </channel>
</rss>
XML
xmllint --noout "$OUT/appcast.xml"

echo "==> Publishing GitHub release v$VERSION..."
gh release create "v$VERSION" "$DMG" "$OUT/appcast.xml" --repo "$REPO" --title "M7 Manager $VERSION" --notes "$NOTES"

git tag "v$VERSION" && git push -q origin "v$VERSION"

echo "==> Done: https://github.com/$REPO/releases/tag/v$VERSION"
