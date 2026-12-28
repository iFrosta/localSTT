#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/localstt-evaluation.XXXXXX")
trap 'rm -rf "$work"' EXIT
python3 - "$work/synthetic.wav" <<'PY'
import sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
    w.writeframes(bytes(16000))
PY
xcrun swiftc -swift-version 5 Sources/Evaluation.swift Tests/Evaluation/main.swift -o "$work/tests"
"$work/tests" "$work"
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=../.. python3 - "$work" <<'PY'
import sys
from pathlib import Path
from eval_benchmark import load_recordings
root = Path(sys.argv[1])
recording, = load_recordings(root / "eval", None)
assert recording.reference == "Тест audio" and recording.language == "ru"
assert recording.duration == recording.info["audio_seconds"] == 0.5
assert recording.info["live"] and recording.info["model"] == "test"
assert recording.id == recording.info["id"]
assert recording.audio.read_bytes() == (root / "synthetic.wav").read_bytes()
print("Evaluation store and benchmark reader passed")
PY
