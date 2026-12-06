#!/bin/bash
# By default, build and install the low-impact profile to /Applications/PhotoMatch.app.
# Pass --fast for the parallel profile and an explicit destination for build testing.
set -euo pipefail
cd "$(dirname "$0")"
IDENTITY="$(python3 scripts/signing.py identity)"
ARCH="${ARCH:-$(uname -m)}"
TARGET="${ARCH}-apple-macosx13.0"
BUILD_DIR="$PWD/Build"
PROFILE="low-impact"
if [[ "${1:-}" == "--fast" ]]; then PROFILE="fast"; shift; fi
if [[ "$#" -gt 1 || "${1:-}" == -* ]]; then
    echo 'Usage: ./build.sh [--fast] [/absolute/path/to/PhotoMatch.app]' >&2; exit 2
fi
DEST="${1:-/Applications/PhotoMatch.app}"
mkdir -p "$BUILD_DIR/ModuleCache" "$BUILD_DIR/Staging"
stage="$(mktemp -d "$BUILD_DIR/Staging/build.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
APP="$stage/PhotoMatch.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

xcrun clang++ -std=c++17 -O3 -arch "$ARCH" -mmacosx-version-min=13.0 \
    -c Sources/LocalMatcher.cpp -o "$stage/LocalMatcher.o"
set --
if [[ "$PROFILE" == "fast" ]]; then set -- -D PHOTOMATCH_FAST -framework Vision; fi
# Optional flag for trusted SDK macros when the host already confines the compiler
# and the nested compiler sandbox is unavailable. Does not change app permissions.
if [[ "${DISABLE_COMPILER_SANDBOX:-0}" == "1" ]]; then set -- "$@" -disable-sandbox; fi
xcrun swiftc -j 1 -O -swift-version 5 "$@" -target "$TARGET" \
    -module-cache-path "$BUILD_DIR/ModuleCache" -import-objc-header "$PWD/Sources/LocalMatcher.h" \
    Sources/Diagnostics.swift Sources/Imaging.swift Sources/PhotosLocator.swift Sources/SearchEngine.swift Sources/SearchModel.swift Sources/Views.swift Sources/main.swift "$stage/LocalMatcher.o" \
    -Xlinker -lc++ -framework AppKit -framework SwiftUI -framework Photos -framework ImageIO \
    -o "$APP/Contents/MacOS/PhotoMatch"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"
python3 scripts/signing.py sign "$APP" "$IDENTITY"
"$PWD/scripts/install-app.sh" "$APP" "$DEST"
