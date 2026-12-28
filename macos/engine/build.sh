#!/bin/bash
set -euo pipefail

if [[ $(uname -s) != Darwin || $(uname -m) != arm64 ]]; then
    echo "Run this build on macOS arm64 (outside Rosetta)." >&2
    exit 1
fi

engine_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
work_dir="$engine_dir/.work"
source_dir="$work_dir/whisper.cpp"
build_dir="$work_dir/build"
cmake_bin=${CMAKE:-cmake}
revision=4979e04f5dcaccb36057e059bbaed8a2f5288315 # whisper.cpp v1.8.2

if ! command -v "$cmake_bin" >/dev/null; then
    echo "CMake is required. Add it to PATH or set CMAKE to its absolute path." >&2
    exit 1
fi
sdk_path=$(xcrun --sdk macosx --show-sdk-path)
cc=$(xcrun --sdk macosx --find clang)
cxx=$(xcrun --sdk macosx --find clang++)

mkdir -p "$work_dir"
# flock is not shipped with macOS. A directory lock protects the shared build tree.
lock_dir="$work_dir/build.lock"
if ! mkdir "$lock_dir"; then
    echo "Build lock already exists: $lock_dir" >&2
    exit 1
fi
trap 'rm -rf -- "$lock_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ ! -d "$source_dir" ]]; then
    staging="$lock_dir/source"
    git init --quiet "$staging"
    git -C "$staging" fetch --quiet --depth=1 --no-tags https://github.com/ggml-org/whisper.cpp.git "$revision"
    git -C "$staging" -c advice.detachedHead=false checkout --quiet --detach "$revision"
    mv -- "$staging" "$source_dir"
fi

if [[ ! -d "$source_dir/.git" ]] ||
   [[ $(git -C "$source_dir" rev-parse HEAD) != "$revision" ]] ||
   [[ -n $(git -C "$source_dir" status --porcelain --untracked-files=no) ]]; then
    echo "Expected a clean whisper.cpp v1.8.2 checkout at $source_dir" >&2
    exit 1
fi

# Keep the verified upstream checkout pristine. Key the patched source tree by
# both inputs so an interrupted extraction cannot become a build input.
patch_file="$engine_dir/reuse-language-encoding.patch"
patch_hash=$(shasum -a 256 "$patch_file" | cut -d' ' -f1)
port_source="$work_dir/source-$revision-$patch_hash"
if [[ ! -d "$port_source" ]]; then
    mkdir "$lock_dir/port"
    git -C "$source_dir" archive "$revision" | tar -xf - -C "$lock_dir/port"
    patch -s -d "$lock_dir/port" -p1 < "$patch_file"
    mv "$lock_dir/port" "$port_source"
fi

# Keep __FILE__ in engine diagnostics useful without embedding a developer's home path.
prefix_map="-ffile-prefix-map=\"$work_dir\"=localstt-engine"
"$cmake_bin" --fresh -S "$port_source" -B "$build_dir" -G 'Unix Makefiles' \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$cc" -DCMAKE_CXX_COMPILER="$cxx" \
    -DCMAKE_C_FLAGS="$prefix_map" -DCMAKE_CXX_FLAGS="$prefix_map" \
    -DCMAKE_OBJC_FLAGS="$prefix_map" -DCMAKE_OBJCXX_FLAGS="$prefix_map" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_SYSROOT="$sdk_path" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DBUILD_SHARED_LIBS=OFF -DGGML_BACKEND_DL=OFF \
    -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON \
    -DGGML_NATIVE=OFF -DGGML_CCACHE=OFF -DGGML_OPENMP=OFF \
    -DWHISPER_USE_SYSTEM_GGML=OFF -DWHISPER_COREML=OFF \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=ON -DWHISPER_BUILD_SERVER=OFF \
    -DWHISPER_CURL=OFF -DWHISPER_FFMPEG=OFF -DWHISPER_SDL2=OFF
"$cmake_bin" --build "$build_dir" --target whisper-cli --parallel "${JOBS:-$(sysctl -n hw.ncpu)}"

cli="$build_dir/bin/whisper-cli"
[[ $(xcrun lipo -archs "$cli") == arm64 ]]
printf 'whisper.cpp v1.8.2 (%s)\nCLI: %s\n' "$revision" "$cli"
