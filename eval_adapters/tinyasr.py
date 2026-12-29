#!/usr/bin/env python3
"""eval_benchmark.py adapter for TinyASR (Telegram, Apache-2.0; github.com/dkaraush/tinyasr,
Hugging Face TelegramMessenger/TinyASR): int4 Zipformer, CPU only, ~38 MiB for en-ru-uk.

Build the small Rust wrapper in eval_adapters/tinyasr/ once (this script needs only Python's
standard library). The crates.io release is older than the models, so it builds against a
sparse checkout (the repository holds ~2 GB of models for every language):

    git clone --depth 1 --filter=blob:none --sparse https://github.com/dkaraush/tinyasr eval_adapters/tinyasr/tinyasr-src
    git -C eval_adapters/tinyasr/tinyasr-src sparse-checkout set --no-cone '/*' '!/models/*' \\
        '/models/en-ru-uk*' '/models/silero_vad*' '!/benchmark.html'
    (cd eval_adapters/tinyasr && RUSTFLAGS="-C target-cpu=native" cargo build --release)
    mkdir -p eval_adapters/tinyasr/models && for f in en-ru-uk.tzf silero_vad.onnx; do
        gunzip -c eval_adapters/tinyasr/tinyasr-src/models/$f.gz > eval_adapters/tinyasr/models/$f; done
    python3 eval_benchmark.py --adapter command --name tinyasr-en-ru-uk \\
        --command "python3 eval_adapters/tinyasr.py {list} {output}"

It uses the library's file API: the full-context pass over the whole recording, beam 4
(the library default), language from the list (ru unless it says en or uk).

Environment: TINYASR_MODELS (folder with en-ru-uk.tzf and silero_vad.onnx; default
tinyasr/models next to this file), TINYASR_BIN
(default: tinyasr/target/release/tinyasr-eval next to this file), TINYASR_BEAM,
TINYASR_THREADS (default 8), TINYASR_PHRASES (a file with one hotword per line for
context biasing, e.g. the LocalSTT dictionary terms), TINYASR_MODEL (file name, default
en-ru-uk.tzf).

Run as `tinyasr.py FILE.wav` it prints the text of one file.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent


def command(files: list[str], language: str = "ru") -> list[str]:
    models = Path(os.environ.get("TINYASR_MODELS", HERE / "tinyasr" / "models")).expanduser()
    binary = os.environ.get("TINYASR_BIN") or str(HERE / "tinyasr" / "target" / "release" / "tinyasr-eval")
    args = [os.path.expanduser(binary), "--asr", str(models / os.environ.get("TINYASR_MODEL", "en-ru-uk.tzf")),
            "--vad", str(models / "silero_vad.onnx"), "--lang", language,
            "--beam", os.environ.get("TINYASR_BEAM", "4"), "--threads", os.environ.get("TINYASR_THREADS", "8")]
    if os.environ.get("TINYASR_PHRASES"):
        args += ["--phrases", os.path.expanduser(os.environ["TINYASR_PHRASES"])]
    return args + files


def run(files: list[str], language: str) -> list[dict]:
    proc = subprocess.run(command(files, language), capture_output=True, text=True, encoding="utf-8")
    sys.stderr.write(proc.stderr)
    rows = [json.loads(line) for line in proc.stdout.splitlines() if line.startswith("{")]
    if proc.returncode or len(rows) != len(files):
        raise SystemExit(f"tinyasr-eval failed (exit code {proc.returncode}, {len(rows)} of {len(files)} results)")
    return [{k: v for k, v in row.items() if k != "file"} for row in rows]


def main() -> int:
    if len(sys.argv) == 2:
        row = run([sys.argv[1]], "ru")[0]
        print(row.get("text", row.get("error")))
        return 0
    listing, output = sys.argv[1], sys.argv[2]
    items = json.load(open(listing, encoding="utf-8"))
    results: list[dict | None] = [None] * len(items)
    # The library takes one language per recognition: one run per language, the model loaded once per run.
    by_language: dict[str, list[int]] = {}
    for i, item in enumerate(items):
        lang = item.get("language") if item.get("language") in ("en", "ru", "uk") else "ru"
        by_language.setdefault(lang, []).append(i)
    for lang, indexes in by_language.items():
        for i, row in zip(indexes, run([items[i]["file"] for i in indexes], lang)):
            results[i] = row
    json.dump(results, open(output, "w", encoding="utf-8"), ensure_ascii=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
