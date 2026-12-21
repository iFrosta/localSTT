#!/usr/bin/env python3
"""Template for an eval_benchmark.py adapter: a recognition model LocalSTT does not ship.

Copy this file, fill in load() and transcribe(), and run it from the model's own venv:

    python3 eval_benchmark.py --adapter command --name gigaam-v4 \
        --command "~/venvs/gigaam/bin/python eval_adapters/gigaam.py {list} {output}"

eval_benchmark.py writes {list}, a JSON array of {"id", "file", "language"} (file is a
16 kHz mono WAV), and reads {output}, a JSON array with one {"text", "seconds"} per
entry, in the same order; "error" instead of "text" when one recording fails. The model
is loaded once per run. "seconds" is recognition time only, without loading.

Run as `adapter.py FILE.wav` it prints the text of one file, for trying it by hand.
"""
from __future__ import annotations

import json
import sys
import time


def load():
    """Load the model once; return whatever transcribe() needs."""
    raise NotImplementedError("fill in: load the model, e.g. onto the GPU")


def transcribe(model, wav_path: str, language: str) -> str:
    """Text of one recording, punctuated and cased if the model can."""
    raise NotImplementedError("fill in: run the model on wav_path")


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
            results.append({"error": str(error), "seconds": time.perf_counter() - began})
    json.dump(results, open(output, "w", encoding="utf-8"), ensure_ascii=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
