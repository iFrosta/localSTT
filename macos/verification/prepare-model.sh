#!/bin/bash
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
dir="$root/macos/engine/.work/models"
mkdir -p "$dir"
file="$dir/ggml-large-v3-turbo-q5_0.bin"
sha=394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2
check() { echo "$sha  $1" | shasum -a 256 -c -; }
if [ ! -f "$file" ]; then
    tmp=$(mktemp "$dir/.turbo.XXXXXXXX")
    trap 'rm -f "$tmp"' EXIT
    curl -fLsS --retry 3 'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin?download=true' -o "$tmp"
    check "$tmp"
    mv "$tmp" "$file"
else
    check "$file"
fi

"$root/macos/verification/prepare-vad.sh"
