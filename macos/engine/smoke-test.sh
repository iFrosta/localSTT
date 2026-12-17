#!/bin/bash
set -euo pipefail

engine_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
work_dir="$engine_dir/.work"
cli="$work_dir/build/bin/whisper-cli"
wav="$work_dir/whisper.cpp/samples/jfk.wav"
models_dir="$work_dir/models"
model="$models_dir/ggml-tiny.en.bin"
model_revision=5359861c739e955e79d9a303bcbc70fb988958b1
model_sha256=921e4cf8686fdd993dcd081a5da5b6c365bfde1162e72b08d75ac75289920b1f

if [[ ! -x "$cli" || ! -r "$wav" ]]; then
    echo "Run $engine_dir/build.sh first." >&2
    exit 1
fi

verify_model() {
    local actual
    actual=$(shasum -a 256 < "$1")
    if [[ ${actual%% *} != "$model_sha256" ]]; then
        echo "Unexpected SHA-256 for $1" >&2
        return 1
    fi
}

mkdir -p "$models_dir" "$work_dir/smoke"
if [[ ! -f "$model" ]]; then
    download=$(mktemp "$models_dir/.tiny.en.XXXXXXXX")
    trap 'rm -f -- "$download"' EXIT
    curl -fsSL --retry 3 -o "$download" \
        "https://huggingface.co/ggerganov/whisper.cpp/resolve/$model_revision/ggml-tiny.en.bin?download=true"
    verify_model "$download"
    mv -f -- "$download" "$model"
    trap - EXIT
else
    verify_model "$model"
fi

run_dir=$(mktemp -d "$work_dir/smoke/run.XXXXXXXX")
printf 'Smoke test output: %s\n' "$run_dir"
"$cli" -m "$model" -f "$wav" -l en -t 4 -otxt -of "$run_dir/transcript" \
    > "$run_dir/stdout.txt" 2> "$run_dir/metal.log"

# use_gpu=1 only reports the requested mode. Require Metal model buffers as well.
grep -F 'using Metal backend' "$run_dir/metal.log"
grep -E 'Metal +total size' "$run_dir/metal.log"
grep -Fi 'ask not what your country can do for you' "$run_dir/transcript.txt"
