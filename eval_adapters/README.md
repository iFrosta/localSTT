# Benchmark adapters for other recognition models

`eval_benchmark.py` scores any model on the recordings checked in Settings → Evaluation.
Whisper runs through `localstt-cli.exe`; anything else is a small program that reads a
list of WAV files and writes their text (protocol in [`template.py`](template.py)). Each
model can live in its own Python venv, so nothing it needs touches LocalSTT. None of
these are installed by LocalSTT.

Candidates, in the order worth trying:

1. **GigaAM-v4 RNNT** (Sber, MIT, 238M parameters; Hugging Face `ai-sage/GigaAM-v4`,
   code `salute-developers/GigaAM`). Russian only. Two heads: `e2e` writes punctuation
   and capitals, `raw` does not, so compare `e2e` with Whisper (the benchmark ignores
   case and punctuation either way). No hotword or prompt support, so the dictionary
   cannot help it with terms. Its `to_onnx` exports full-context and streaming graphs;
   streaming works natively with 160/320/640 ms lookahead, which makes it a candidate
   for live typing too.
2. **NVIDIA parakeet-tdt-0.6b-v3** (CC-BY-4.0, multilingual incl. Russian). Runs in NeMo,
   or without Python through sherpa-onnx's C++ int8 `nemo_transducer`, which is the
   form LocalSTT could embed later.
3. **NVIDIA nemotron-3.5-asr-streaming-0.6b** (NeMo or Transformers). A streaming model.

A sketch for GigaAM (check the repository README for the current API):

```bash
python3 -m venv ~/venvs/gigaam && ~/venvs/gigaam/bin/pip install git+https://github.com/salute-developers/GigaAM
cp eval_adapters/template.py eval_adapters/gigaam.py   # load(): gigaam.load_model(...); transcribe(): model.transcribe(path)
python3 eval_benchmark.py --adapter command --name gigaam-v4-e2e \
    --command "~/venvs/gigaam/bin/python eval_adapters/gigaam.py {list} {output}"
```

Compare with Whisper on the same recordings:

```bash
python3 eval_benchmark.py --model large-v3 --model large-v3-turbo
```

English terms (words in Latin script inside Russian speech) are scored separately: a
Russian-only model will write them in Cyrillic, and that shows up there.
