#!/usr/bin/env python3
"""Word and character error rates of recognition models on your own recordings.

LocalSTT keeps the audio of recent dictations in %APPDATA%\\LocalSTT\\eval (Settings ->
Evaluation, "Keep recordings for evaluation"). Each recording is <id>.wav with <id>.json
(what was recognised, with which model and settings). Once you have checked a recording
in Settings -> Evaluation, its correct text is saved next to it as <id>.ref.txt; only
those recordings are used here.

    python3 eval_benchmark.py                          # the model in config.json
    python3 eval_benchmark.py --model large-v3 --model large-v3-turbo
    python3 eval_benchmark.py --model large-v3 --beam-size 1 --live
    python3 eval_benchmark.py --dir D:\\audio\\set       # any folder of X.wav + X.ref.txt
    python3 eval_benchmark.py --adapter command --name gigaam \\
        --command "~/venvs/gigaam/bin/python eval_adapters/gigaam.py {list} {output}"

Reported per model: WER and CER of the whole text, the same for English terms (words in
Latin script, which is where Russian dictation goes wrong most), and speed (processing
seconds per second of audio). Text is compared case-, punctuation- and ё-insensitively.

Adapters: "whisper" runs localstt-cli.exe (the native app's own recognition, dictionary
prompt and settings included). "command" runs any program, for models LocalSTT does not
ship (GigaAM, Parakeet, Nemotron; see eval_adapters/README.md): it gets a JSON list of
recordings and writes a JSON list of results, and can live in its own Python venv.

Needs only the Python standard library. Runs on Windows or in WSL; from WSL the Windows
executables are called through interop.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unicodedata
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent
IN_WSL = os.name != "nt" and "microsoft" in os.uname().release.lower()


# ------------------------------------------------------------------ paths (Windows/WSL)

def windows_path(path: Path) -> str:
    """The path as a Windows program needs it."""
    if os.name == "nt":
        return str(path)
    return subprocess.run(["wslpath", "-w", str(path)], check=True, capture_output=True, text=True).stdout.strip()


def scratch_dir() -> str | None:
    """Where temporary files go: a folder Windows programs can read as well."""
    if IN_WSL:
        return str(appdata().parent / "Local" / "Temp")
    return None


def local_path(path: str) -> Path:
    if os.name == "nt" or not re.match(r"^[A-Za-z]:\\", path):
        return Path(path)
    return Path(subprocess.run(["wslpath", "-u", path], check=True, capture_output=True, text=True).stdout.strip())


def appdata() -> Path:
    if os.name == "nt":
        return Path(os.environ["APPDATA"])
    if IN_WSL:
        cmd = shutil.which("cmd.exe") or "/mnt/c/Windows/System32/cmd.exe"
        out = subprocess.run([cmd, "/c", "echo %APPDATA%"], capture_output=True, text=True, cwd="/mnt/c").stdout.strip()
        if out and "%" not in out:
            return local_path(out)
    raise SystemExit("Cannot find %APPDATA%; pass --dir.")


# ------------------------------------------------------------------ recordings

@dataclass
class Recording:
    id: str
    audio: Path
    reference: str
    language: str
    duration: float = 0.0
    info: dict = field(default_factory=dict)


def guess_language(text: str) -> str:
    cyrillic = sum(1 for c in text if "\u0400" <= c <= "\u04ff")
    latin = sum(1 for c in text if c.isascii() and c.isalpha())
    return "ru" if cyrillic >= latin else "en"


def load_recordings(folder: Path, language: str | None) -> list[Recording]:
    """Every <id>.wav (or .flac) with an <id>.ref.txt beside it, oldest first."""
    out = []
    for ref in sorted(folder.glob("*.ref.txt")):
        stem = ref.name[: -len(".ref.txt")]
        audio = next((folder / (stem + ext) for ext in (".wav", ".flac") if (folder / (stem + ext)).exists()), None)
        if audio is None:
            continue
        info = {}
        meta = folder / (stem + ".json")
        if meta.exists():
            try:
                info = json.loads(meta.read_text(encoding="utf-8-sig"))
            except (OSError, ValueError):
                info = {}
        reference = ref.read_text(encoding="utf-8-sig").strip()
        lang = language or info.get("language") or ""
        if lang not in ("ru", "en"):
            lang = guess_language(reference)
        out.append(Recording(stem, audio, reference, lang, float(info.get("duration") or 0), info))
    return out


# ------------------------------------------------------------------ metrics

def normalize(text: str) -> list[str]:
    """Lower case, ё -> е, punctuation dropped; hyphenated and dotted words split."""
    text = unicodedata.normalize("NFKC", text).lower().replace("ё", "е")
    text = re.sub(r"[^\w\s]|_", " ", text)
    return text.split()


def is_latin(word: str) -> bool:
    return any("a" <= c <= "z" for c in word)


def edit_ops(ref: list, hyp: list) -> list[tuple[str, object, object]]:
    """Levenshtein alignment as (op, ref_item, hyp_item); op in = S D I."""
    n, m = len(ref), len(hyp)
    d = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n + 1):
        d[i][0] = i
    for j in range(m + 1):
        d[0][j] = j
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (ref[i - 1] != hyp[j - 1]))
    ops, i, j = [], n, m
    while i or j:
        if i and j and d[i][j] == d[i - 1][j - 1] + (ref[i - 1] != hyp[j - 1]):
            ops.append(("=" if ref[i - 1] == hyp[j - 1] else "S", ref[i - 1], hyp[j - 1]))
            i, j = i - 1, j - 1
        elif i and d[i][j] == d[i - 1][j] + 1:
            ops.append(("D", ref[i - 1], None))
            i -= 1
        else:
            ops.append(("I", None, hyp[j - 1]))
            j -= 1
    return ops[::-1]


@dataclass
class Score:
    errors: int = 0
    total: int = 0

    def add(self, errors: int, total: int) -> None:
        self.errors += errors
        self.total += total

    def rate(self) -> float | None:
        return self.errors / self.total if self.total else None


@dataclass
class Scores:
    wer: Score = field(default_factory=Score)
    cer: Score = field(default_factory=Score)
    term_wer: Score = field(default_factory=Score)
    term_cer: Score = field(default_factory=Score)

    def add(self, reference: str, hypothesis: str, terms: bool = True) -> dict:
        ref, hyp = normalize(reference), normalize(hypothesis)
        ops = edit_ops(ref, hyp)
        word_errors = sum(op != "=" for op, _, _ in ops)
        chars = sum(op != "=" for op, _, _ in edit_ops(list(" ".join(ref)), list(" ".join(hyp))))
        # English terms inside other-language speech: errors on reference words in Latin
        # script, plus Latin words inserted. An English recording is all terms; it is skipped.
        if not terms:
            ref, hyp, ops = [], [], []
        term_total = sum(is_latin(w) for w in ref)
        term_errors = sum(1 for op, r, h in ops if op != "=" and ((r is not None and is_latin(r)) or (r is None and is_latin(h))))
        ref_terms, hyp_terms = " ".join(w for w in ref if is_latin(w)), " ".join(w for w in hyp if is_latin(w))
        term_chars = sum(op != "=" for op, _, _ in edit_ops(list(ref_terms), list(hyp_terms)))
        words, text_length = len(normalize(reference)), len(" ".join(normalize(reference)))
        self.wer.add(word_errors, words)
        self.cer.add(chars, text_length)
        self.term_wer.add(term_errors, term_total)
        self.term_cer.add(term_chars, len(ref_terms))
        return {"wer": word_errors / words if words else 0.0, "term_errors": term_errors, "terms": term_total}


# ------------------------------------------------------------------ adapters

@dataclass
class Transcript:
    text: str
    seconds: float          # processing time the model reports (or wall time)
    error: str | None = None
    lag: list[float] = field(default_factory=list)  # live: seconds from saying each typed piece to typing it


class Adapter:
    """One recognition model. transcribe() gets every recording at once, so a model is
    loaded once per run, and returns one Transcript per recording, in order."""

    name = "adapter"

    def transcribe(self, recordings: list[Recording]) -> list[Transcript]:
        raise NotImplementedError


def native_cli() -> Path:
    for folder in (ROOT / "native-install", ROOT):
        exe = folder / "localstt-cli.exe"
        if exe.exists():
            return exe
    raise SystemExit("localstt-cli.exe not found; build LocalSTT first (install.ps1).")


class WhisperAdapter(Adapter):
    """The native app's recognition: CTranslate2 Whisper with the user's dictionary
    prompt, voice activity filter and beam size from config.json, unless overridden.
    Nothing is written to config.json or the history."""

    def __init__(self, model: str | None, beam: int | None, compute: str | None, live: bool, cli: Path | None, state: Path | None = None,
                 live_model: str | None = None):
        self.model, self.beam, self.compute, self.live, self.state, self.live_model = model, beam, compute, live, state, live_model
        self.cli = cli or native_cli()
        self.name = "whisper " + (model or "(configured)") + (f" beam {beam}" if beam else "") + (" live" if live else "") + (f" ({live_model})" if live and live_model else "")

    def base_args(self) -> list[str]:
        args = [str(self.cli)]
        if self.state:
            args += ["--state-dir", windows_path(self.state)]
        if self.model:
            args += ["--model", self.model]
        if self.beam:
            args += ["--beam-size", str(self.beam)]
        if self.compute:
            args += ["--compute-type", self.compute]
        if self.live and self.live_model:
            args += ["--live-model", self.live_model]
        return args

    def transcribe(self, recordings: list[Recording]) -> list[Transcript]:
        with tempfile.TemporaryDirectory(dir=scratch_dir()) as tmp:
            tmp = Path(tmp)
            if self.live:
                # Real-time playback through the live dictation code: as slow as the audio is long.
                out = []
                for r in recordings:
                    result = tmp / "live.json"
                    proc = subprocess.run(self.base_args() + ["--simulate-live", windows_path(r.audio), "--language", r.language,
                                                              "--output", windows_path(result)], capture_output=True)
                    if proc.returncode or not result.exists():
                        out.append(Transcript("", 0, proc.stderr.decode("utf-8", "replace").strip() or f"failed (exit code {proc.returncode:#x})"))
                        continue
                    data = json.loads(result.read_text(encoding="utf-8"))
                    # Typed pieces end where the speaker finished them (spoken_to); the last one at the end of the audio.
                    lag = [max(0.0, t["at"] - min(t["spoken_to"], data["audio_seconds"])) for t in data.get("typed", []) if t.get("text", "").strip()]
                    out.append(Transcript(data.get("text", ""), float(data.get("processing_seconds", 0)), lag=lag))
                return out
            listing = tmp / "list.json"
            listing.write_text(json.dumps([{"file": windows_path(r.audio), "language": r.language} for r in recordings]), encoding="utf-8")
            result = tmp / "result.json"
            proc = subprocess.run(self.base_args() + ["--transcribe-list", windows_path(listing), "--output", windows_path(result)], capture_output=True)
            if proc.returncode or not result.exists():
                raise SystemExit("localstt-cli failed: " + proc.stderr.decode("utf-8", "replace"))
            rows = json.loads(result.read_text(encoding="utf-8"))
            return [Transcript(row.get("text", ""), float(row.get("processing_time", 0)), row.get("error")) for row in rows]


class CommandAdapter(Adapter):
    """Any other model, run as a program (for example a script in its own Python venv).

    The command line may contain {list} and {output}: {list} is a JSON file with
    [{"id", "file", "language"}, ...] and the program writes to {output} a JSON list with
    one {"text": ..., "seconds": ...} per entry, in the same order ("error" on failure).
    With {wav} instead it is run once per recording and prints the text, or a JSON
    object with "text" and "seconds", on stdout. See eval_adapters/README.md."""

    def __init__(self, name: str, command: str):
        self.name, self.command = name, command

    def transcribe(self, recordings: list[Recording]) -> list[Transcript]:
        if "{wav}" in self.command:
            out = []
            for r in recordings:
                began = time.perf_counter()
                proc = subprocess.run(self.command.format(wav=shlex.quote(str(r.audio)), language=r.language), shell=True, capture_output=True)
                wall = time.perf_counter() - began
                text = proc.stdout.decode("utf-8", "replace").strip()
                if proc.returncode:
                    out.append(Transcript("", wall, proc.stderr.decode("utf-8", "replace").strip()))
                    continue
                try:
                    data = json.loads(text)
                    out.append(Transcript(data.get("text", ""), float(data.get("seconds", wall))))
                except ValueError:
                    out.append(Transcript(text, wall))
            return out
        with tempfile.TemporaryDirectory() as tmp:
            listing, result = Path(tmp) / "list.json", Path(tmp) / "result.json"
            listing.write_text(json.dumps([{"id": r.id, "file": str(r.audio), "language": r.language} for r in recordings], ensure_ascii=False), encoding="utf-8")
            began = time.perf_counter()
            proc = subprocess.run(self.command.format(list=shlex.quote(str(listing)), output=shlex.quote(str(result))), shell=True)
            wall = time.perf_counter() - began
            if proc.returncode or not result.exists():
                raise SystemExit(f"{self.name}: the command failed")
            rows = json.loads(result.read_text(encoding="utf-8"))
            if len(rows) != len(recordings):
                raise SystemExit(f"{self.name}: {len(rows)} results for {len(recordings)} recordings")
            return [Transcript(row.get("text", ""), float(row.get("seconds", wall / len(rows))), row.get("error")) for row in rows]


# ------------------------------------------------------------------ report

def percent(value: float | None) -> str:
    return "  -  " if value is None else f"{value * 100:5.1f}%"


def evaluate(adapter: Adapter, recordings: list[Recording], verbose: bool) -> dict:
    began = time.perf_counter()
    transcripts = adapter.transcribe(recordings)
    wall = time.perf_counter() - began
    scores, rows = Scores(), []
    for r, t in zip(recordings, transcripts):
        if t.error:
            print(f"  {r.id}: {t.error}", file=sys.stderr)
        row = scores.add(r.reference, t.text, terms=r.language != "en")
        rows.append({"id": r.id, "language": r.language, "duration": r.duration, "seconds": t.seconds, **row, "text": t.text})
        if verbose:
            print(f"  {r.id}  WER {percent(row['wer'])}  terms {row['term_errors']}/{row['terms']}  {t.seconds:.2f} s")
            print(f"     ref: {r.reference}\n     hyp: {t.text}")
    audio = sum(r.duration for r in recordings)
    processing = sum(t.seconds for t in transcripts)
    lags = sorted(x for t in transcripts for x in t.lag)
    return {"model": adapter.name, "recordings": len(recordings), "audio_seconds": audio, "processing_seconds": processing,
            "wall_seconds": wall, "wer": scores.wer.rate(), "cer": scores.cer.rate(), "term_wer": scores.term_wer.rate(),
            "term_cer": scores.term_cer.rate(), "terms": scores.term_wer.total, "words": scores.wer.total, "rows": rows,
            "lag_median": lags[len(lags) // 2] if lags else None, "lag_p90": lags[int(len(lags) * 0.9)] if lags else None}


def audio_seconds(path: Path) -> float:
    """Length of a PCM WAV; 0 for anything else (the adapter's own duration is not used)."""
    try:
        import wave
        with wave.open(str(path), "rb") as w:
            return w.getnframes() / float(w.getframerate())
    except Exception:
        return 0.0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__.split("\n\n", 1)[1])
    parser.add_argument("--dir", type=Path, help="folder of recordings (default %%APPDATA%%\\LocalSTT\\eval)")
    parser.add_argument("--adapter", choices=["whisper", "command"], default="whisper")
    parser.add_argument("--model", action="append", help="Whisper model folder name (large-v3, large-v3-turbo, medium); repeat to compare")
    parser.add_argument("--beam-size", type=int, help="override beam_size")
    parser.add_argument("--compute-type", help="override compute_type (float16, int8_float16, ...)")
    parser.add_argument("--live", action="store_true", help="run each recording through live dictation in real time")
    parser.add_argument("--live-model", help="with --live: the model live typing uses (live_model), e.g. large-v3-turbo")
    parser.add_argument("--cli", type=Path, help="localstt-cli.exe to use (default: the built one)")
    parser.add_argument("--state-dir", type=Path, help="LocalSTT settings folder to read (default %%APPDATA%%\\LocalSTT)")
    parser.add_argument("--name", default="command", help="label for --adapter command")
    parser.add_argument("--command", help="program for --adapter command, with {list} and {output}, or {wav}")
    parser.add_argument("--language", choices=["ru", "en"], help="language for every recording (default: as recorded)")
    parser.add_argument("--only", choices=["ru", "en"], help="use only recordings in this language")
    parser.add_argument("--include-live", action="store_true", help="also use recordings made in live mode")
    parser.add_argument("--json", type=Path, help="write the full results, texts included, to this file")
    parser.add_argument("-v", "--verbose", action="store_true", help="print each recording with its reference and result")
    args = parser.parse_args()

    folder = args.dir or appdata() / "LocalSTT" / "eval"
    recordings = load_recordings(folder, args.language)
    if not args.include_live:
        recordings = [r for r in recordings if not r.info.get("live")]
    if args.only:
        recordings = [r for r in recordings if r.language == args.only]
    if not recordings:
        print(f"No checked recordings in {folder}. Open Settings -> Evaluation and correct or confirm a few first.")
        return 1
    for r in recordings:
        r.duration = audio_seconds(r.audio) or r.duration

    if args.adapter == "command":
        if not args.command:
            parser.error("--adapter command needs --command")
        adapters: list[Adapter] = [CommandAdapter(args.name, args.command)]
    else:
        adapters = [WhisperAdapter(m, args.beam_size, args.compute_type, args.live, args.cli, args.state_dir, args.live_model) for m in (args.model or [None])]

    languages = sorted({r.language for r in recordings})
    print(f"{len(recordings)} recordings, {sum(r.duration for r in recordings):.0f} s of audio ({', '.join(languages)}) from {folder}\n")
    results = []
    for adapter in adapters:
        print(f"{adapter.name} ...", flush=True)
        results.append(evaluate(adapter, recordings, args.verbose))
    print()
    print(f"{'model':38} {'WER':>6} {'CER':>6} {'terms WER':>9} {'terms CER':>9} {'s/rec':>6} {'RTF':>6}")
    for r in results:
        rtf = r["processing_seconds"] / r["audio_seconds"] if r["audio_seconds"] else 0
        print(f"{r['model'][:38]:38} {percent(r['wer'])} {percent(r['cer'])} {percent(r['term_wer']):>9} {percent(r['term_cer']):>9} "
              f"{r['processing_seconds'] / max(1, r['recordings']):6.2f} {rtf:6.3f}")
    for r in results:
        if r["lag_median"] is not None:
            print(f"{r['model']}: typed {r['lag_median']:.1f} s after it was said (median), {r['lag_p90']:.1f} s (90th percentile)")
    print(f"\n{results[0]['words']} words, {results[0]['terms']} of them English terms (Latin script, in non-English recordings). "
          "RTF: processing time / audio length, lower is faster.")
    if args.json:
        args.json.write_text(json.dumps(results, ensure_ascii=False, indent=1), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
