#!/bin/bash
# Install a verified build of this app. Never overwrite an unrelated app,
# and never terminate any running application.
set -euo pipefail
SIGNING="$(cd "$(dirname "$0")" && pwd)/signing.py"
SRC="${1:?Usage: scripts/install-app.sh /absolute/path/to/寻图.app [destination.app]}"
DEST="${2:-/Applications/寻图.app}"
BUNDLE_ID="local.photomatch.finder"
if [[ ! -d "$SRC" || ! -f "$SRC/Contents/Info.plist" ]]; then echo "Invalid source app: $SRC" >&2; exit 2; fi
SRC="$(cd "$(dirname "$SRC")" && pwd)/$(basename "$SRC")"
[[ "$DEST" = /* && "$DEST" == *.app ]] || { echo 'Destination must be an absolute .app path.' >&2; exit 2; }
actual_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$SRC/Contents/Info.plist")"
[[ "$actual_id" == "$BUNDLE_ID" ]] || { echo "Unexpected source bundle ID: $actual_id" >&2; exit 2; }
python3 "$SIGNING" verify "$SRC"
if [[ "$SRC" == "$DEST" ]]; then echo "Already installed: $DEST"; exit 0; fi

parent="$(dirname "$DEST")"
mkdir -p "$parent"
lock="$parent/.$(basename "$DEST").install.lock"
if ! /usr/bin/shlock -p "$$" -f "$lock"; then
    echo "Could not acquire the installation lock: $lock" >&2; exit 3
fi
temp=""
installing=0
installed=0
cleanup() {
    local status=$? preserve=0
    if [[ -n "$temp" ]]; then
        if (( ! installed )); then
            if (( installing )) && [[ ! -e "$temp/new.app" && -d "$DEST" ]]; then
                mv "$DEST" "$temp/failed.app" || preserve=1
            fi
            if [[ -d "$temp/previous.app" ]]; then
                if [[ -e "$DEST" || -L "$DEST" ]] || ! mv "$temp/previous.app" "$DEST"; then
                    preserve=1
                fi
            fi
        fi
        if (( preserve )); then
            echo "Installation files preserved for recovery: $temp" >&2
        else
            rm -rf -- "$temp" || status=1
        fi
    fi
    rm -f -- "$lock" || status=1
    return "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -e "$DEST" || -L "$DEST" ]]; then
    [[ ! -L "$DEST" && -f "$DEST/Contents/Info.plist" ]] || { echo "Refusing to overwrite a non-app or symbolic link: $DEST" >&2; exit 2; }
    [[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$DEST/Contents/Info.plist")" == "$BUNDLE_ID" ]] || {
        echo "Refusing to replace an unrelated app: $DEST" >&2; exit 2;
    }
    python3 "$SIGNING" verify "$DEST"
    if /usr/bin/pgrep -x PhotoMatch >/dev/null 2>&1; then
        echo 'Please quit PhotoMatch before updating it.' >&2; exit 3
    fi
fi
temp="$(mktemp -d "$parent/.photomatch-install.XXXXXX")"
/usr/bin/ditto "$SRC" "$temp/new.app"
python3 "$SIGNING" verify "$temp/new.app"
if [[ -e "$DEST" ]]; then
    mv "$DEST" "$temp/previous.app"
fi
installing=1
mv "$temp/new.app" "$DEST"
python3 "$SIGNING" verify "$DEST"
version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$DEST/Contents/Info.plist")"
installed=1
echo "Installed PhotoMatch version $version: $DEST"
