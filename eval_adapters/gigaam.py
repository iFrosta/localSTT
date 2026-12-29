#!/usr/bin/env python3
"""eval_benchmark.py adapter for GigaAM-v4 RNNT (Sber, MIT; github.com/salute-developers/GigaAM).

    python3 -m venv ~/venvs/gigaam
    ~/venvs/gigaam/bin/pip install torch torchaudio --index-url https://download.pytorch.org/whl/cu128
    ~/venvs/gigaam/bin/pip install git+https://github.com/salute-developers/GigaAM
    python3 eval_benchmark.py --adapter command --name gigaam-v4-e2e \\
        --command "~/venvs/gigaam/bin/python eval_adapters/gigaam.py {list} {output}"

GIGAAM_HEAD=raw (or --head raw) scores the head without punctuation and capitals;
GIGAAM_MODEL picks another model (v4_rnnt by default), GIGAAM_DEVICE=cpu forces the CPU,
GIGAAM_DOWNLOAD_ROOT keeps the weights somewhere other than ~/.cache/gigaam,
GIGAAM_CUDNN=1 turns cuDNN back on (off by default: see load()).
`--both` writes both heads from one pass: {"text": e2e, "raw": raw, ...}; the benchmark
reads only "text".

The model takes up to 30 s at once; longer recordings go through transcribe_longform,
which cuts them at pauses with GigaAM's own VAD. Audio is read with soundfile when
ffmpeg (which gigaam uses by default) is not installed.

Run as `gigaam.py FILE.wav` it prints the text of one file.
"""
from __future__ import annotations

import json
import os
import shutil
import sys
import time

HEAD = os.environ.get("GIGAAM_HEAD", "e2e")
MODEL = os.environ.get("GIGAAM_MODEL", "v4_rnnt")
SHORT_LIMIT = 30.0  # seconds; gigaam.model.LONGFORM_THRESHOLD


def _soundfile_loader():
    import numpy as np
    import soundfile
    import torch

    def load_audio(path, sample_rate: int = 16000):
        data, rate = soundfile.read(str(path), dtype="float32", always_2d=True)
        data = data.mean(axis=1)
        if rate != sample_rate:
            import torchaudio.functional as F
            return F.resample(torch.from_numpy(np.ascontiguousarray(data)), rate, sample_rate)
        return torch.from_numpy(np.ascontiguousarray(data))

    return load_audio


def load():
    import torch
    import gigaam

    if shutil.which("ffmpeg") is None:
        loader = _soundfile_loader()
        for name in ("gigaam.model", "gigaam.vad_utils", "gigaam.utils", "gigaam.preprocess", "gigaam"):
            module = sys.modules.get(name)
            if module is not None and hasattr(module, "load_audio"):
                module.load_audio = loader
    device = os.environ.get("GIGAAM_DEVICE") or ("cuda" if torch.cuda.is_available() else "cpu")
    if os.environ.get("GIGAAM_CUDNN") != "1":
        # cuDNN builds a convolution plan for every new audio length (~0.3 s on an RTX 5090,
        # torch 2.11 / cu128), which made each dictation 3-4x slower than the model itself.
        # PyTorch's own kernels give the same text without that cost.
        torch.backends.cudnn.enabled = False
    model = gigaam.load_model(MODEL, device=device, download_root=os.environ.get("GIGAAM_DOWNLOAD_ROOT"))
    print(f"gigaam {MODEL} on {device}", file=sys.stderr)
    return model


def _text(result, head: str) -> str:
    if isinstance(result, dict):
        result = result.get(head) or next(iter(result.values()))
    if hasattr(result, "segments"):
        return " ".join(s.text.strip() for s in result.segments if s.text.strip())
    return result.text.strip()


def duration(wav_path: str) -> float:
    import soundfile
    info = soundfile.info(wav_path)
    return info.frames / float(info.samplerate)


def transcribe_heads(model, wav_path: str) -> dict:
    if duration(wav_path) <= SHORT_LIMIT:
        result = model.transcribe(wav_path)
    else:
        result = model.transcribe_longform(wav_path)
    if isinstance(result, dict):
        return {head: _text(result, head) for head in result}
    return {HEAD: _text(result, HEAD)}


def transcribe(model, wav_path: str, language: str) -> str:
    heads = transcribe_heads(model, wav_path)
    return heads.get(HEAD) or next(iter(heads.values()))


def main() -> int:
    global HEAD
    args = sys.argv[1:]
    both = "--both" in args
    if "--head" in args:
        i = args.index("--head")
        HEAD = args[i + 1]
        del args[i:i + 2]
    args = [a for a in args if a != "--both"]
    model = load()
    if len(args) == 1:
        print(transcribe(model, args[0], "ru"))
        return 0
    listing, output = args[0], args[1]
    items = json.load(open(listing, encoding="utf-8"))
    # Warm-up on one short and one long recording, so the first of each is not charged for CUDA start-up.
    warm = {}
    for item in items:
        try:
            warm.setdefault(duration(item["file"]) <= SHORT_LIMIT, item["file"])
        except Exception:
            pass
    for path in warm.values():
        try:
            transcribe_heads(model, path)
        except Exception:
            pass
    results = []
    for item in items:
        began = time.perf_counter()
        try:
            heads = transcribe_heads(model, item["file"])
            seconds = time.perf_counter() - began
            row = {"text": heads.get(HEAD) or next(iter(heads.values())), "seconds": seconds}
            if both:
                row.update({k: v for k, v in heads.items() if k != HEAD})
            results.append(row)
        except Exception as error:  # one bad file must not lose the others
            results.append({"error": f"{type(error).__name__}: {error}", "seconds": time.perf_counter() - began})
    json.dump(results, open(output, "w", encoding="utf-8"), ensure_ascii=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
