# Benchmark adapters for other recognition models

`eval_benchmark.py` scores any model on the recordings checked in Settings → Evaluation.
Whisper runs through `localstt-cli.exe`; anything else is a small program that reads a
list of WAV files and writes their text (protocol in [`template.py`](template.py)). Each
model can live in its own Python venv, so nothing it needs touches LocalSTT. None of
these are installed by LocalSTT.

## Adapters

| Adapter | Model | Runs on | Notes |
| --- | --- | --- | --- |
| [`gigaam.py`](gigaam.py) | GigaAM-v4 RNNT (Sber, MIT; `salute-developers/GigaAM`) | GPU (PyTorch), or CPU | Russian only: English terms come out in Cyrillic («кодекс», «кими»). Two heads: `e2e` writes punctuation and capitals, `raw` does not (`--head raw`, or `--both` for both in one pass). Over 30 s it uses GigaAM's own VAD (`transcribe_longform`). |
| [`tinyasr.py`](tinyasr.py) + [`tinyasr/`](tinyasr) | TinyASR en-ru-uk (Telegram, Apache-2.0; `dkaraush/tinyasr`, HF `TelegramMessenger/TinyASR`) | CPU, int4, 38 MiB | A Rust wrapper over the library's full-context file pass (beam 4). `TINYASR_PHRASES` gives it hotwords (context biasing), the nearest thing to LocalSTT's dictionary. |
| [`parakeet.py`](parakeet.py) | NVIDIA parakeet-tdt-0.6b-v3 (CC-BY-4.0) | CPU, int8 via sherpa-onnx | Multilingual, picks the language itself. The sherpa-onnx C++ runtime is what LocalSTT could embed. |

Each file's docstring has its install commands. Typical runs:

```bash
python3 eval_benchmark.py --adapter command --name gigaam-v4-e2e \
    --command "~/venvs/gigaam/bin/python eval_adapters/gigaam.py {list} {output}"
python3 eval_benchmark.py --adapter command --name tinyasr \
    --command "python3 eval_adapters/tinyasr.py {list} {output}"
python3 eval_benchmark.py --adapter command --name parakeet-v3 \
    --command "PARAKEET_DIR=~/models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8 ~/venvs/sherpa/bin/python eval_adapters/parakeet.py {list} {output}"
```

Compare with Whisper on the same recordings:

```bash
python3 eval_benchmark.py --model large-v3 --model large-v3-turbo
```

English terms (words in Latin script inside Russian speech) are scored separately: a
Russian-only model will write them in Cyrillic, and that shows up there.

## Side-by-side report

[`compare_report.py`](compare_report.py) runs the adapters over every recording (checked
or not) and writes `compare.html` and `compare.json`: per recording a player and each
model's text, words that differ from Whisper highlighted, speed per model and how much
the models agree. The Whisper column is what LocalSTT typed at the time (`text` in the
recording's `.json`), so Whisper is not run again.

```bash
python3 eval_adapters/compare_report.py --out /mnt/c/AI/LocalSTT-eval \
    --run "gigaam-v4=~/venvs/gigaam/bin/python eval_adapters/gigaam.py --both {list} {output}" \
    --run "tinyasr=python3 eval_adapters/tinyasr.py {list} {output}" \
    --about "gigaam-v4=GigaAM-v4 RNNT e2e, GPU"
python3 eval_adapters/compare_report.py --out /mnt/c/AI/LocalSTT-eval   # rebuild from saved outputs
```

LocalSTT keeps only the newest unchecked recordings (`eval_keep`), so for a longer study
copy the `.wav` and `.json` files somewhere and pass that folder as `--dir`.

With references the report adds WER, CER and the English-term scores per model.
Recordings checked in Settings → Evaluation are used as they are; for the rest the report
reads drafts from `OUT/refs/<id>.ref.txt`, with an optional `<id>.notes.json` listing
doubtful phrases (shown with a «проверить» marker and a "listen to these first" list) and
how disputed words were decided. Scores are given on all references and on those without
doubt. Approved drafts can then be copied into LocalSTT's evaluation folder, where they
count as checked (an existing check is never overwritten):

```bash
python3 eval_adapters/compare_report.py --dir /mnt/c/AI/LocalSTT-eval/audio --out /mnt/c/AI/LocalSTT-eval \
    --install-refs clear --dry-run      # clear: drafts without «проверить»; or all, or ID,ID,...
```

## Findings so far (50 Russian dictations, 758 s; RTX 5090, Ryzen 9 9950X3D)

- Speed, recognition only: GigaAM-v4 on GPU ~160× real time (CPU, 8 threads: ~45×),
  TinyASR ~70× and parakeet int8 ~65× on 8 CPU threads, Whisper large-v3 beam 5 in
  LocalSTT ~20×.
- With cuDNN on, GigaAM spent ~0.3 s per new audio length building convolution plans,
  more than the recognition itself; `gigaam.py` turns cuDNN off (same text).
- Only Whisper, helped by the dictionary prompt, writes the terms in Latin (Codex, Kimi,
  Claude, WSL). The others write them in Cyrillic, which is most of their gap on these
  recordings; on the Cyrillic words alone they are about level with Whisper.
- Whisper and TinyASR drop filler words and repetitions («как бы», «ну»); GigaAM and
  parakeet keep them.

## Other candidates

**NVIDIA nemotron-3.5-asr-streaming-0.6b** (NeMo or Transformers), a streaming model; and
GigaAM's streaming mode (160/320/640 ms lookahead, `gigaam.load_model(..., streaming=True)`)
for live typing.
