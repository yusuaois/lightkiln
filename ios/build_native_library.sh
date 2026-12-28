#!/bin/bash
# Build phase of Runner: builds native/raw_bridge for the platform and processors that Xcode is building for, and puts
# the framework into the app. CMake rebuilds only what changed.
set -euo pipefail

PATH="$PATH:/opt/homebrew/bin:/usr/local/bin" # Xcode started from the Dock does not know Homebrew.
command -v cmake > /dev/null || { echo "error: CMake not found, install it with: brew install cmake"; exit 1; }

BUILD="$OBJECT_FILE_DIR/lightkiln_raw"
FRAMEWORKS="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"

# Without the variables that Xcode sets, which compilers would read. A debug app gets an optimized library too: decoding
# without optimization takes minutes.
clean() { env -i HOME="$HOME" PATH="$PATH" DEVELOPER_DIR="$DEVELOPER_DIR" TMPDIR="${TMPDIR:-/tmp}" "$@"; }

clean cmake -S "$SRCROOT/../native/raw_bridge" -B "$BUILD" -G "Unix Makefiles" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT="$PLATFORM_NAME" \
  -DCMAKE_OSX_ARCHITECTURES="${ARCHS// /;}" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET"
clean cmake --build "$BUILD" --target lightkiln_raw -j "$(sysctl -n hw.logicalcpu)"

mkdir -p "$FRAMEWORKS"
rm -rf "$FRAMEWORKS/lightkiln_raw.framework"
cp -R "$BUILD/lightkiln_raw.framework" "$FRAMEWORKS/"

if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --timestamp=none "$FRAMEWORKS/lightkiln_raw.framework"
fi
