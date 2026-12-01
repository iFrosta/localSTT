#!/bin/bash
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
dir="$root/macos/engine/.work/models"
mkdir -p "$dir"
file="$dir/ggml-silero-v5.1.2.bin"
sha=29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf
if [ ! -f "$file" ]; then
    tmp=$(mktemp "$dir/.vad.XXXXXXXX")
    trap 'rm -f "$tmp"' EXIT
    curl -fLsS --retry 3 'https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/ggml-silero-v5.1.2.bin' -o "$tmp"
    echo "$sha  $tmp" | shasum -a 256 -c -
    mv "$tmp" "$file"
else
    echo "$sha  $file" | shasum -a 256 -c -
fi
