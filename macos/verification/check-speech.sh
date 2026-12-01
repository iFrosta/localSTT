#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
work="$root/macos/engine/.work"
cli="$work/build/bin/whisper-cli"
model="$work/models/ggml-large-v3-turbo-q5_0.bin"
out=$(mktemp -d "$work/acceptance.XXXXXXXX")
echo "Test artifacts: $out"
synthesize() {
    say -v "$2" -r 165 -o "$out/$1.aiff" "$3"
    afconvert -f WAVE -d LEI16@16000 -c 1 "$out/$1.aiff" "$out/$1.wav"
}
synthesize english Samantha "Please leave the message in the chat until tomorrow morning."
synthesize russian Milena "Привет, как дела, пока не родила."
synthesize casual Milena "Бля, пиздец какой нахуй, я просто вахую, сука, нихуесе."
synthesize intro Milena "За окном такая солнечная погода."
synthesize ending Samantha "I'm fucking crazy."
python3 - "$out" <<'PY'
import sys, wave
from pathlib import Path
out = Path(sys.argv[1])
with wave.open(str(out / 'mixed.wav'), 'wb') as target:
    target.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
    for name in ['intro', 'ending']:
        with wave.open(str(out / (name + '.wav')), 'rb') as part:
            target.writeframes(part.readframes(part.getnframes()))
PY
for name in english russian casual mixed; do
    "$cli" -m "$model" -f "$out/$name.wav" -l auto -otxt -of "$out/$name" >"$out/$name.stdout" 2>"$out/$name.log"
    grep -Eq 'Metal +total size' "$out/$name.log"
    grep -Fq 'using Metal backend' "$out/$name.log"
    # Each short fixture fits in one encoder window, including language detection.
    grep -Eq 'encode time[[:space:]]*=.*/[[:space:]]*1 runs' "$out/$name.log"
    test -s "$out/$name.txt"
    cat "$out/$name.txt"
done
python3 "$root/macos/verification/compare.py" "$out"
