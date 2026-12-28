#!/bin/bash
# Downloads ONNX Runtime for iOS into ios/Packages/OnnxRuntime. Run it once before the first build for iOS, and again
# when onnxruntime changes version.
#
# The pub package onnxruntime_v2 has no library for iOS that Flutter can find. This one is in the official NuGet
# package, the same one the release workflow takes the library for macOS from: update the version and the checksum in
# both.
set -euo pipefail

VERSION=1.22.0
SHA256=d571e63a2329baacb713f441e65ad75284de354db6e1ac435fe4bebbb417986a

cd "$(dirname "$0")/.."
OUT=ios/Packages/OnnxRuntime
DIR=build/onnxruntime
mkdir -p "$DIR"

curl -fsSL --retry 3 -o "$DIR/onnxruntime.nupkg" \
  "https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/$VERSION/microsoft.ml.onnxruntime.$VERSION.nupkg"
echo "$SHA256  $DIR/onnxruntime.nupkg" | shasum -a 256 -c -
unzip -q -o "$DIR/onnxruntime.nupkg" runtimes/ios/native/onnxruntime.xcframework.zip -d "$DIR"
rm -rf "$OUT/onnxruntime.xcframework"
unzip -q "$DIR/runtimes/ios/native/onnxruntime.xcframework.zip" 'onnxruntime.xcframework/*' -d "$OUT"
echo "ONNX Runtime $VERSION is in $OUT"
