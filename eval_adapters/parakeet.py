#!/usr/bin/env python3
"""eval_benchmark.py adapter for NVIDIA parakeet-tdt-0.6b-v3 (CC-BY-4.0) through sherpa-onnx,
the int8 C++ runtime LocalSTT could embed later (no NeMo, no torch).

    python3 -m venv ~/venvs/sherpa && ~/venvs/sherpa/bin/pip install sherpa-onnx soundfile numpy
    # model: sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8.tar.bz2 from
    # https://github.com/k2-fsa/sherpa-onnx/releases/tag/asr-models, unpacked anywhere
    python3 eval_benchmark.py --adapter command --name parakeet-tdt-0.6b-v3 \\
        --command "PARAKEET_DIR=/path/to/unpacked ~/venvs/sherpa/bin/python eval_adapters/parakeet.py {list} {output}"

PARAKEET_DIR holds encoder/decoder/joiner(.int8).onnx and tokens.txt. PARAKEET_THREADS
sets CPU threads (default 8); PARAKEET_PROVIDER=cuda needs a CUDA build of sherpa-onnx.
The model has no language switch: it detects the language itself. Recordings are decoded
whole (the model's attention handles minutes of audio).

Run as `parakeet.py FILE.wav` it prints the text of one file.
"""
from __future__ import annotations

import json
import os
import sys
import time
from pathlib import Path


def _pick(folder: Path, stem: str) -> str:
    for name in (f"{stem}.int8.onnx", f"{stem}.onnx"):
        if (folder / name).exists():
            return str(folder / name)
    raise SystemExit(f"{stem}*.onnx not found in {folder}")


def load():
    import sherpa_onnx

    folder = Path(os.environ.get("PARAKEET_DIR", "")).expanduser()
    if not (folder / "tokens.txt").exists():
        raise SystemExit("Set PARAKEET_DIR to the unpacked sherpa-onnx parakeet model folder.")
    provider = os.environ.get("PARAKEET_PROVIDER", "cpu")
    recognizer = sherpa_onnx.OfflineRecognizer.from_transducer(
        encoder=_pick(folder, "encoder"), decoder=_pick(folder, "decoder"), joiner=_pick(folder, "joiner"),
        tokens=str(folder / "tokens.txt"), num_threads=int(os.environ.get("PARAKEET_THREADS", "8")),
        sample_rate=16000, feature_dim=80, decoding_method="greedy_search", model_type="nemo_transducer",
        provider=provider)
    print(f"parakeet ({folder.name}) on {provider}", file=sys.stderr)
    return recognizer


def transcribe(recognizer, wav_path: str, language: str) -> str:
    import numpy as np
    import soundfile

    samples, rate = soundfile.read(wav_path, dtype="float32", always_2d=True)
    stream = recognizer.create_stream()
    stream.accept_waveform(rate, np.ascontiguousarray(samples.mean(axis=1)))
    recognizer.decode_stream(stream)
    return stream.result.text.strip()


def main() -> int:
    model = load()
    if len(sys.argv) == 2:
        print(transcribe(model, sys.argv[1], "ru"))
        return 0
    listing, output = sys.argv[1], sys.argv[2]
    results = []
    for item in json.load(open(listing, encoding="utf-8")):
        began = time.perf_counter()
        try:
            text = transcribe(model, item["file"], item.get("language", "ru"))
            results.append({"text": text, "seconds": time.perf_counter() - began})
        except Exception as error:  # one bad file must not lose the others
            results.append({"error": f"{type(error).__name__}: {error}", "seconds": time.perf_counter() - began})
    json.dump(results, open(output, "w", encoding="utf-8"), ensure_ascii=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
