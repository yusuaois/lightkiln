#!/usr/bin/env bash
# Builds build/camera/e4pix_camera.exe, the camera helper that Windows builds of the app include.
# Runs on Ubuntu 24.04 or in WSL. Tests against the fake camera first and stops if anything fails.
#   sudo apt install cmake g++ g++-mingw-w64-x86-64 patch python3
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=$(realpath -m "$here/../../build/camera")

cmake -S "$here" -B "$out/test" -DCMAKE_BUILD_TYPE=Release
cmake --build "$out/test" -j"$(nproc)"
ctest --test-dir "$out/test" --output-on-failure

cmake -S "$here" -B "$out/windows" -DCMAKE_TOOLCHAIN_FILE="$here/mingw.cmake" -DCMAKE_BUILD_TYPE=Release
cmake --build "$out/windows" -j"$(nproc)"
cp "$out/windows/e4pix_camera.exe" "$out/e4pix_camera.exe"
echo "$out/e4pix_camera.exe"
