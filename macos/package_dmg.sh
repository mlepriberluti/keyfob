#!/bin/bash
#
# Package Keyfob.app into a compressed drag-to-Applications DMG + SHA-256 checksum.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_DIR="$SCRIPT_DIR/Keyfob.app"
DIST_DIR="$REPO_ROOT/dist"

VERSION="$(sed -n 's/^__version__ *= *"\(.*\)"/\1/p' "$REPO_ROOT/keyfob/__init__.py")"
VERSION="${VERSION:-0.0.0}"

if [ "${1:-}" = "--rebuild" ] || [ ! -d "$APP_DIR" ]; then
    "$SCRIPT_DIR/build.sh"
fi

mkdir -p "$DIST_DIR"
DMG_NAME="Keyfob-${VERSION}-universal.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
SHA_PATH="${DMG_PATH}.sha256"

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/keyfob-dmg.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

cp -R "$APP_DIR" "$STAGE_DIR/Keyfob.app"
ln -s /Applications "$STAGE_DIR/Applications"

rm -f "$DMG_PATH" "$SHA_PATH"
echo "Creating $DMG_PATH..."
hdiutil create \
    -volname "Keyfob ${VERSION}" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME" > "$(basename "$SHA_PATH")")

echo
echo "DMG ready:"
echo "  $DMG_PATH"
echo "  $(cat "$SHA_PATH")"
