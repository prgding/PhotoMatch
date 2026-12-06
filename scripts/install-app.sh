#!/bin/bash
# Install a verified build of this app. Never overwrite an unrelated app,
# and never terminate any running application.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${1:?Usage: scripts/install-app.sh /absolute/path/to/寻图.app [destination.app]}"
DEST="${2:-/Applications/寻图.app}"
BUNDLE_ID="local.photomatch.finder"
if [[ ! -d "$SRC" || ! -f "$SRC/Contents/Info.plist" ]]; then echo "Invalid source app: $SRC" >&2; exit 2; fi
SRC="$(cd "$(dirname "$SRC")" && pwd)/$(basename "$SRC")"
[[ "$DEST" = /* && "$DEST" == *.app ]] || { echo 'Destination must be an absolute .app path.' >&2; exit 2; }
actual_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$SRC/Contents/Info.plist")"
[[ "$actual_id" == "$BUNDLE_ID" ]] || { echo "Unexpected source bundle ID: $actual_id" >&2; exit 2; }
/usr/bin/codesign --verify --deep --strict "$SRC"
if [[ "$SRC" == "$DEST" ]]; then echo "Already installed: $DEST"; exit 0; fi

if [[ -e "$DEST" || -L "$DEST" ]]; then
    [[ ! -L "$DEST" && -f "$DEST/Contents/Info.plist" ]] || { echo "Refusing to overwrite a non-app or symbolic link: $DEST" >&2; exit 2; }
    [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$DEST/Contents/Info.plist")" == "$BUNDLE_ID" ]] || {
        echo "Refusing to replace an unrelated app: $DEST" >&2; exit 2;
    }
    if /usr/bin/pgrep -x PhotoMatch >/dev/null 2>&1; then
        echo 'Please quit PhotoMatch before updating it.' >&2; exit 3
    fi
fi
parent="$(dirname "$DEST")"
mkdir -p "$parent"
temp="$(mktemp -d "$parent/.photomatch-install.XXXXXX")"
cleanup() {
    # Restore the previous app if installation was interrupted before replacement.
    if [[ -d "$temp/previous.app" && ! -e "$DEST" ]]; then mv "$temp/previous.app" "$DEST" || true; fi
    if [[ -d "$temp/previous.app" && ! -e "$DEST" ]]; then
        echo "Previous app preserved at $temp/previous.app" >&2
    else
        rm -rf -- "$temp"
    fi
}
trap cleanup EXIT
/usr/bin/ditto "$SRC" "$temp/new.app"
/usr/bin/codesign --verify --deep --strict "$temp/new.app"
if [[ -e "$DEST" ]]; then
    backups="$ROOT/Build/Previous"
    mkdir -p "$backups"
    backup="$backups/寻图-$(date +%Y%m%d-%H%M%S)-$$.app"
    /usr/bin/ditto "$DEST" "$backup"
    mv "$DEST" "$temp/previous.app"
fi
if ! mv "$temp/new.app" "$DEST"; then exit 4; fi
if ! /usr/bin/codesign --verify --deep --strict "$DEST"; then
    mv "$DEST" "$temp/failed.app" || true
    if [[ -d "$temp/previous.app" ]]; then mv "$temp/previous.app" "$DEST"; fi
    exit 4
fi
version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$DEST/Contents/Info.plist")"
echo "Installed PhotoMatch version $version: $DEST"
