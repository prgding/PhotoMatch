#!/bin/bash
# Every ordinary update builds, signs, verifies and installs /Applications/寻图.app.
# Pass an explicit destination for development or CI without touching /Applications.
set -euo pipefail
cd "$(dirname "$0")"
ARCH="${ARCH:-$(uname -m)}"
TARGET="${ARCH}-apple-macosx13.0"
BUILD_DIR="$PWD/Build"
DEST="${1:-/Applications/寻图.app}"
mkdir -p "$BUILD_DIR/ModuleCache" "$BUILD_DIR/Staging"
stage="$(mktemp -d "$BUILD_DIR/Staging/build.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
APP="$stage/寻图.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

xcrun clang++ -std=c++17 -O3 -arch "$ARCH" -mmacosx-version-min=13.0 \
    -c Sources/LocalMatcher.cpp -o "$stage/LocalMatcher.o"
SWIFT_ARGS=()
# Optional flag for trusted SDK macros when the host already confines the compiler
# and the nested compiler sandbox is unavailable. Does not change app permissions.
if [[ "${DISABLE_COMPILER_SANDBOX:-0}" == "1" ]]; then SWIFT_ARGS+=(-disable-sandbox); fi
xcrun swiftc -j 1 -O -swift-version 5 "${SWIFT_ARGS[@]}" -target "$TARGET" \
    -module-cache-path "$BUILD_DIR/ModuleCache" -import-objc-header "$PWD/Sources/LocalMatcher.h" \
    Sources/Diagnostics.swift Sources/Imaging.swift Sources/SearchEngine.swift Sources/SearchModel.swift Sources/Views.swift Sources/main.swift "$stage/LocalMatcher.o" \
    -Xlinker -lc++ -framework AppKit -framework SwiftUI -framework Photos -framework ImageIO \
    -o "$APP/Contents/MacOS/PhotoMatch"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"
"$PWD/scripts/install-app.sh" "$APP" "$DEST"
