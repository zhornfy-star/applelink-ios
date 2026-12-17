#!/bin/bash
set -euo pipefail

porting_root=$(pwd)
output_dir=$(cd "${output_dir:-./libs}" && pwd)
toolchain=$(cd "$porting_root/.." && pwd)/ios-cmake/ios.toolchain.cmake

target_name=$(echo "${target:-iphoneos/arm64:OS64}" | cut -d: -f1)
platform=$(echo "${target:-iphoneos/arm64:OS64}" | cut -d: -f2)

target_dir="$output_dir/$target_name"
include_dir="$output_dir/include"
mkdir -p "$target_dir" "$include_dir" "$include_dir/opus"

build_root="$porting_root/build-moonlight/$target_name"
src_root="$porting_root/build-moonlight/src"
stage_dir="$build_root/stage"
mkdir -p "$build_root" "$src_root" "$stage_dir/include" "$stage_dir/lib"

ncpu=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)

clone_if_missing() {
  local repo="$1"
  local dir="$2"
  local branch="${3:-}"
  if [[ ! -d "$dir/.git" ]]; then
    rm -rf "$dir"
    if [[ -n "$branch" ]]; then
      git clone --depth 1 --branch "$branch" --recursive --shallow-submodules "$repo" "$dir"
    else
      git clone --depth 1 --recursive --shallow-submodules "$repo" "$dir"
    fi
  fi
}

echo "==> Fetching moonlight-common-c, mbedtls, expat, opus..."
clone_if_missing "https://github.com/moonlight-stream/moonlight-common-c.git" "$src_root/moonlight-common-c"
clone_if_missing "https://github.com/Mbed-TLS/mbedtls.git" "$src_root/mbedtls" "v3.6.2"
clone_if_missing "https://github.com/libexpat/libexpat.git" "$src_root/libexpat" "R_2_6_4"
clone_if_missing "https://github.com/xiph/opus.git" "$src_root/opus" "v1.5.2"

common_cmake=(
  -DCMAKE_TOOLCHAIN_FILE="$toolchain"
  -DPLATFORM="$platform"
  -DDEPLOYMENT_TARGET=15.0
  -DCMAKE_BUILD_TYPE=Release
  -DBUILD_SHARED_LIBS=OFF
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5
  -DCMAKE_INSTALL_PREFIX="$stage_dir"
)

echo "==> Building libexpat for $target_name ($platform)..."
expat_build="$build_root/expat"
rm -rf "$expat_build"
cmake -S "$src_root/libexpat/expat" -B "$expat_build" \
  "${common_cmake[@]}" \
  -DEXPAT_BUILD_DOCS=OFF \
  -DEXPAT_BUILD_EXAMPLES=OFF \
  -DEXPAT_BUILD_TESTS=OFF \
  -DEXPAT_BUILD_TOOLS=OFF \
  -DEXPAT_SHARED_LIBS=OFF
cmake --build "$expat_build" --target expat -j"$ncpu"
cmake --install "$expat_build"
expat_lib=$(find "$stage_dir/lib" "$expat_build" -name 'libexpat*.a' | head -n 1)
test -s "$expat_lib"

echo "==> Building mbedcrypto for $target_name ($platform)..."
mbed_build="$build_root/mbedtls"
rm -rf "$mbed_build"
cmake -S "$src_root/mbedtls" -B "$mbed_build" \
  "${common_cmake[@]}" \
  -DENABLE_PROGRAMS=OFF \
  -DENABLE_TESTING=OFF \
  -DUSE_SHARED_MBEDTLS_LIBRARY=OFF \
  -DUSE_STATIC_MBEDTLS_LIBRARY=ON
cmake --build "$mbed_build" --target mbedcrypto -j"$ncpu"
cmake --install "$mbed_build" --component libraries || true
cp -R "$src_root/mbedtls/include/"* "$stage_dir/include/"
mbed_lib=$(find "$mbed_build" -name 'libmbedcrypto.a' | head -n 1)
test -s "$mbed_lib"

echo "==> Building opus for $target_name ($platform)..."
opus_build="$build_root/opus"
rm -rf "$opus_build"
cmake -S "$src_root/opus" -B "$opus_build" \
  "${common_cmake[@]}" \
  -DOPUS_BUILD_PROGRAMS=OFF \
  -DOPUS_BUILD_TESTING=OFF \
  -DOPUS_BUILD_SHARED_LIBRARY=OFF \
  -DOPUS_INSTALL_PKG_CONFIG_MODULE=OFF \
  -DOPUS_INSTALL_CMAKE_CONFIG_MODULE=OFF
cmake --build "$opus_build" --target opus -j"$ncpu"
opus_lib=$(find "$opus_build" -name 'libopus.a' | head -n 1)
test -s "$opus_lib"

echo "==> Building moonlight-common-c (USE_MBEDTLS=ON) for $target_name ($platform)..."
ml_build="$build_root/moonlight-common-c"
rm -rf "$ml_build"
cmake -S "$src_root/moonlight-common-c" -B "$ml_build" \
  "${common_cmake[@]}" \
  -DCMAKE_PREFIX_PATH="$stage_dir" \
  -DCMAKE_C_FLAGS="-I$stage_dir/include" \
  -DUSE_MBEDTLS=ON \
  -DMBEDTLS_INCLUDE_DIR="$stage_dir/include" \
  -DMBEDTLS_INCLUDE_DIRS="$stage_dir/include" \
  -DMBEDCRYPTO_LIBRARY="$mbed_lib" \
  -DEXPAT_INCLUDE_DIR="$stage_dir/include" \
  -DEXPAT_LIBRARY="$expat_lib"
cmake --build "$ml_build" --target moonlight-common-c -j"$ncpu"

ml_lib=$(find "$ml_build" -name 'libmoonlight-common-c.a' | head -n 1)
enet_lib=$(find "$ml_build" -name 'libenet.a' | head -n 1)
test -s "$ml_lib"
test -s "$enet_lib"

# Collect libmbedcrypto.a plus its helper static archives (libeverest.a, libp256m.a) if present
mbed_archives=()
while IFS= read -r a; do
  mbed_archives+=("$a")
done < <(find "$mbed_build" -name '*.a' | sort)

echo "==> Merging static archives into $target_dir/libmoonlight-ios.a..."
rm -f "$target_dir/libmoonlight-ios.a"
libtool -static -o "$target_dir/libmoonlight-ios.a" \
  "$ml_lib" "$enet_lib" "$expat_lib" "$opus_lib" "${mbed_archives[@]}"

cp -fv "$src_root/moonlight-common-c/src/Limelight.h" "$include_dir/Limelight.h"
cp -fv "$src_root/opus/include/"*.h "$include_dir/opus/"

echo "✅ Built $target_dir/libmoonlight-ios.a"
