#!/usr/bin/env bash
# 编出 Windows 联机用的 build/camera/e4pix_camera.exe，之后编译 Windows 版时会带上它。
# 在 Ubuntu 24.04 或者 WSL 里跑。先连着假相机走一遍，有一项不过就不编。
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
