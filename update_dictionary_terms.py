"""Keep dictionary.json's term list in step with what you actually dictate.

Run once a day (install-dictionary-update.ps1 schedules it). It reads the last 7 days of
history.jsonl (the 7 days LocalSTT keeps by default) and adds, at the end of "terms", Latin-script names that keep coming up:
acronyms (RPC, BE), words with digits or inner capitals (USB3, SyncDev) and names that
are written with a capital letter in the middle of a sentence (Windows). Everything else
is left alone:

- Your own terms stay first, in your order, and are never removed or moved.
- Terms it added are listed under "auto_terms" as well, and are dropped again once they
  stop occurring.
- Replacements are never added. Words in the blocklist are never added.
- A term goes in only if the whole list still fits the part of Whisper's prompt LocalSTT
  gives the terms, measured with the model's own tokenizer, so the app drops nothing.

Before each write dictionary.json is copied to dictionary-backups\\, and every change is
appended to dictionary-changes.log, both next to dictionary.json in %APPDATA%\\LocalSTT.
LocalSTT re-reads the file before each dictation, so no restart is needed.

    python3 update_dictionary_terms.py --dry-run        # what would change
    python3 update_dictionary_terms.py                  # apply it
    python3 update_dictionary_terms.py --list           # terms and replacements
    python3 update_dictionary_terms.py --remove WORD    # remove a term and block it
    python3 update_dictionary_terms.py --remove-replacement PHRASE
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import shutil
import sys
import time
from collections import Counter, defaultdict
from datetime import datetime, timedelta
from pathlib import Path

import suggest_dictionary_terms as suggest

HERE = Path(__file__).resolve().parent
# These mirror native/dictionary.hpp and dictionary.cpp (Dictionary::initial_prompt); a
# test keeps them equal.
PROMPT_TERM_BUDGET = 176
# The lead-ins LocalSTT puts before the terms, and the period after them (dictionary.cpp).
PROMPT_PREFIXES = ("Говорим о ", "We talk about ")
BLOCKLIST = "dictionary-blocklist.txt"
CHANGES = "dictionary-changes.log"
BACKUPS = "dictionary-backups"
KEEP_BACKUPS = 30
SENTENCE_END = re.compile(r"(^|[.!?…:;\n])\s*$")


# --- Whisper's tokenizer (byte-level BPE), enough to count prompt tokens ------------------
class Tokenizer:
    PATTERN = re.compile(r"""'s|'t|'re|'ve|'m|'ll|'d| ?[^\W\d_]+| ?\d+| ?[^\s\w]+|\s+(?!\S)|\s+""")

    def __init__(self, path: Path):
        data = json.loads(path.read_text(encoding="utf-8"))
        self.vocab = data["model"]["vocab"]
        merges = data["model"]["merges"]
        self.ranks = {tuple(m.split(" ") if isinstance(m, str) else m): i for i, m in enumerate(merges)}
        printable = list(range(ord("!"), ord("~") + 1)) + list(range(ord("¡"), ord("¬") + 1)) + list(range(ord("®"), ord("ÿ") + 1))
        chars, extra = printable[:], 0
        for byte in range(256):
            if byte not in printable:
                printable.append(byte)
                chars.append(256 + extra)
                extra += 1
        self.byte_char = {b: chr(c) for b, c in zip(printable, chars)}

    def _bpe(self, word: str) -> list[str]:
        parts = list(word)
        while len(parts) > 1:
            rank, index = min((self.ranks.get((parts[i], parts[i + 1]), float("inf")), i) for i in range(len(parts) - 1))
            if rank == float("inf"):
                break
            parts[index:index + 2] = [parts[index] + parts[index + 1]]
        return parts

    def encode(self, text: str) -> list[int]:
        ids = []
        for piece in self.PATTERN.findall(text):
            ids += [self.vocab[p] for p in self._bpe("".join(self.byte_char[b] for b in piece.encode("utf-8")))]
        return ids


def load_tokenizer(state: Path, explicit: Path | None) -> Tokenizer:
    candidates = [explicit] if explicit else []
    config = read_json(state / "config.json", {})
    custom = config.get("native_ct2_model_path") or ""
    model = config.get("model") or "large-v3-turbo"
    if custom:
        candidates.append(windows_to_wsl(custom) / "tokenizer.json")
    for root in (HERE / "native-install", HERE):
        candidates.append(root / "models" / "ctranslate2" / model / "tokenizer.json")
    for path in candidates:
        if path and path.exists():
            tokenizer = Tokenizer(path)
            # The app counts with its own C++ tokenizer; refuse to guess if this one differs.
            reference = HERE / "native" / "tests" / "tokenizer-reference.json"
            if reference.exists():
                for case in json.loads(reference.read_text(encoding="utf-8")):
                    if tokenizer.encode(case["text"]) != case["ids"]:
                        raise RuntimeError(f"tokenizer at {path} does not match the reference")
            return tokenizer
    raise RuntimeError("tokenizer.json of the model not found; pass --tokenizer")


def windows_to_wsl(path: str) -> Path:
    match = re.match(r"^([A-Za-z]):[\\/](.*)$", path)
    if match and not os.environ.get("APPDATA"):
        return Path(f"/mnt/{match.group(1).lower()}/{match.group(2).replace(chr(92), '/')}")
    return Path(path)


def word_char(ch: str) -> bool:
    return ch.isalnum() or ch in "_-"


def inside(term: str, other: str) -> bool:
    """Whether `term` is a whole word of `other` (Claude in Claude Code, not git in GitHub)."""
    pos = other.find(term)
    while pos != -1:
        end = pos + len(term)
        if (pos == 0 or not word_char(other[pos - 1])) and (end == len(other) or not word_char(other[end])):
            return True
        pos = other.find(term, pos + 1)
    return False


def prompt_terms(terms: list[str]) -> list[str]:
    """The terms as the app writes them into the prompt: each said once."""
    lowered = [t.lower() for t in terms]
    return [t for i, t in enumerate(terms)
            if not any(j < i if lowered[i] == other else inside(lowered[i], other) for j, other in enumerate(lowered) if j != i)]


def prompt_tokens(tokenizer: Tokenizer, terms: list[str]) -> int:
    """The tokens the app's prompt takes, in whichever lead-in is longer."""
    if not terms:
        return 0
    listed = ", ".join(prompt_terms(terms))
    return max(len(tokenizer.encode(" " + prefix + listed + ".")) for prefix in PROMPT_PREFIXES)


# --- Files --------------------------------------------------------------------------------
def read_json(path: Path, fallback):
    try:
        return json.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, json.JSONDecodeError):
        return fallback


def now() -> str:
    return datetime.now().strftime("%Y-%m-%dT%H:%M:%S")


def log_change(state: Path, line: str) -> None:
    with (state / CHANGES).open("a", encoding="utf-8", newline="\n") as stream:
        stream.write(f"{now()} {line}\n")


def backup(state: Path, dictionary: Path) -> Path | None:
    if not dictionary.exists():
        return None
    folder = state / BACKUPS
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / f"dictionary-{datetime.now().strftime('%Y-%m-%dT%H-%M-%S')}.json"
    shutil.copy2(dictionary, target)
    for old in sorted(folder.glob("dictionary-*.json"))[:-KEEP_BACKUPS]:
        old.unlink()
    return target


def write_dictionary(state: Path, dictionary: Path, data: dict) -> None:
    backup(state, dictionary)
    temp = dictionary.with_name(dictionary.name + ".tmp")
    temp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")
    # The app may be reading the file this instant; Windows refuses the rename until it is done.
    for attempt in range(20):
        try:
            os.replace(temp, dictionary)
            return
        except PermissionError:
            if attempt == 19:
                raise
            time.sleep(0.25)


def blocklist_path(state: Path) -> Path:
    return state / BLOCKLIST


def read_blocklist(state: Path) -> list[str]:
    path = blocklist_path(state)
    if not path.exists():
        path = HERE / BLOCKLIST
    if not path.exists():
        return []
    lines = path.read_text(encoding="utf-8-sig").splitlines()
    return [line.strip().lower() for line in lines if line.strip() and not line.strip().startswith("#")]


def block(state: Path, word: str) -> None:
    path = blocklist_path(state)
    if not path.exists():
        if (HERE / BLOCKLIST).exists():
            shutil.copyfile(HERE / BLOCKLIST, path)
        else:
            path.write_text("# Words the daily dictionary update must never add.\n", encoding="utf-8")
    if blocked(word, read_blocklist(state)):
        return
    with path.open("a", encoding="utf-8", newline="\n") as stream:
        if not path.read_text(encoding="utf-8-sig").endswith("\n"):
            stream.write("\n")
        stream.write(word.lower() + "\n")


def blocked(word: str, patterns: list[str]) -> bool:
    return any(fnmatch.fnmatchcase(word.lower(), pattern) for pattern in patterns)


# --- Choosing terms -----------------------------------------------------------------------
def recent_texts(history: Path, days: int) -> list[str]:
    since = (datetime.now() - timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%S")
    return suggest.read_texts(history, since)


def occurrences(texts: list[str]) -> dict[str, dict]:
    """Per lower-cased Latin word: total count, dictations, and spellings outside sentence starts."""
    words: dict[str, dict] = defaultdict(lambda: {"count": 0, "dictations": 0, "inner": Counter(), "all": Counter()})
    for text in texts:
        seen = set()
        for match in suggest.LATIN_WORD.finditer(text):
            word = match.group(0).strip("-._'")
            if len(word) < 2:
                continue
            entry = words[word.lower()]
            entry["count"] += 1
            entry["all"][word] += 1
            if not SENTENCE_END.search(text[: match.start()]):
                entry["inner"][word] += 1
            if word.lower() not in seen:
                seen.add(word.lower())
                entry["dictations"] += 1
    return words


def shape(spellings: Counter) -> tuple[str, str] | None:
    """(spelling, kind) when the word looks like a name or term, else None."""
    spelling = spellings.most_common(1)[0][0]
    letters = [c for c in spelling if c.isalpha()]
    if any(c.isdigit() for c in spelling):
        return spelling, "digits"
    if letters and all(c.isupper() for c in letters):
        return (spelling, "acronym") if 2 <= len(letters) <= 5 else None
    if any(c.isupper() for c in spelling[1:]) and any(c.islower() for c in spelling):
        return spelling, "inner capital"
    total = sum(spellings.values())
    capitalised = sum(n for s, n in spellings.items() if s[:1].isupper())
    if spelling[:1].isupper() and total >= 2 and capitalised >= 0.8 * total:
        return spelling, "name"
    return None


def candidates(texts: list[str], existing: list[str], patterns: list[str], min_count: int, min_dictations: int) -> list[dict]:
    have = {term.lower() for term in existing}
    found = []
    for lower, entry in occurrences(texts).items():
        if lower in have or blocked(lower, patterns):
            continue
        if entry["count"] < min_count or entry["dictations"] < min_dictations:
            continue
        # Mid-sentence spellings say whether it is a name; sentence starts capitalise anything.
        judged = shape(entry["inner"] or entry["all"])
        if not judged:
            continue
        spelling, kind = judged
        if kind == "name":
            if lower in suggest.STOPWORDS:
                continue
            # A Russian word heard as Latin (забрал → Zabral) shows up far more often in Cyrillic.
            forms = suggest.cyrillic_forms(texts, [spelling], 1).get(spelling, Counter())
            if sum(forms.values()) >= 3 * entry["count"]:
                continue
        found.append({"term": spelling, "count": entry["count"], "kind": kind})
    return sorted(found, key=lambda c: (-c["count"], c["term"].lower()))


def plan(data: dict, texts: list[str], patterns: list[str], tokenizer: Tokenizer | None, args) -> dict:
    terms = [t for t in data.get("terms", []) if isinstance(t, str)]
    auto = [t for t in data.get("auto_terms", []) if isinstance(t, str) and t in terms]
    mine = [t for t in terms if t not in auto]
    counts = {lower: entry["count"] for lower, entry in occurrences(texts).items()}
    keep, dropped = [], []
    for term in auto:
        count = counts.get(term.lower(), 0)
        if count < args.keep_count:
            dropped.append((term, count, f"{count} times in {args.days} days"))
        elif blocked(term, patterns):
            dropped.append((term, count, "blocked"))
        else:
            keep.append(term)
    added, skipped = [], []
    for candidate in candidates(texts, mine + keep, patterns, args.min_count, args.min_dictations):
        trial = mine + keep + [c["term"] for c in added] + [candidate["term"]]
        if tokenizer is None:
            skipped.append((candidate, "no tokenizer to measure the prompt"))
        elif prompt_tokens(tokenizer, trial) <= PROMPT_TERM_BUDGET:
            added.append(candidate)
        else:
            skipped.append((candidate, "does not fit the prompt"))
    final = mine + keep + [c["term"] for c in added]
    return {"mine": mine, "keep": keep, "dropped": dropped, "added": added, "skipped": skipped, "terms": final,
            "auto": keep + [c["term"] for c in added],
            "tokens": prompt_tokens(tokenizer, final) if tokenizer else None,
            "mine_tokens": prompt_tokens(tokenizer, mine) if tokenizer else None}


# --- Commands -----------------------------------------------------------------------------
def locate(args) -> tuple[Path, Path, Path]:
    state = args.state or suggest.default_state()
    if not state or not state.exists():
        raise RuntimeError("LocalSTT's data folder not found; pass --state")
    dictionary = state / "dictionary.json"
    if not dictionary.exists():
        for fallback in (HERE / "dictionary.json", HERE / "native-install" / "dictionary.json"):
            if fallback.exists():
                shutil.copyfile(fallback, dictionary)
                break
    return state, dictionary, state / "history.jsonl"


def remove_term(state: Path, dictionary: Path, word: str, dry_run: bool) -> bool:
    data = read_json(dictionary, {})
    terms = [t for t in data.get("terms", []) if isinstance(t, str)]
    gone = [t for t in terms if t.lower() == word.lower()]
    if dry_run:
        print(f"would remove {gone[0] if gone else word} and block it")
        return True
    if gone:
        data["terms"] = [t for t in terms if t.lower() != word.lower()]
        data["auto_terms"] = [t for t in data.get("auto_terms", []) if t.lower() != word.lower()]
        if not data["auto_terms"]:
            data.pop("auto_terms")
        write_dictionary(state, dictionary, data)
    block(state, gone[0] if gone else word)
    log_change(state, f"removed by you: {gone[0] if gone else word} (blocked)")
    print(f"removed {gone[0]}" if gone else f"{word} was not a term", "and blocked it")
    return True


def remove_replacement(state: Path, dictionary: Path, phrase: str, dry_run: bool) -> bool:
    data = read_json(dictionary, {})
    replacements = data.get("replacements", {})
    keys = [k for k in replacements if k.lower() == phrase.lower()]
    if not keys:
        print(f"no replacement for {phrase!r}; see --list")
        return False
    if dry_run:
        print(f"would remove replacement {keys[0]} → {replacements[keys[0]]}")
        return True
    value = replacements.pop(keys[0])
    write_dictionary(state, dictionary, data)
    log_change(state, f"removed replacement by you: {keys[0]} → {value}")
    print(f"removed replacement {keys[0]} → {value}")
    return True


def show(dictionary: Path) -> None:
    data = read_json(dictionary, {})
    auto = set(data.get("auto_terms", []))
    print(f"{dictionary}\n\nTerms (A = added automatically):")
    for term in data.get("terms", []):
        print(f"  {'A' if term in auto else ' '} {term}")
    print("\nReplacements:")
    for key, value in data.get("replacements", {}).items():
        print(f"    {key} → {value}")


def update(args, state: Path, dictionary: Path, history: Path) -> int:
    if not history.exists():
        raise RuntimeError(f"{history} not found: turn on 'Keep a history of dictations'")
    data = read_json(dictionary, None)
    if not isinstance(data, dict):
        raise RuntimeError(f"{dictionary} is not a JSON object; fix it by hand first")
    try:
        tokenizer = load_tokenizer(state, args.tokenizer)
    except (OSError, RuntimeError, KeyError, json.JSONDecodeError) as error:
        tokenizer = None
        print(f"cannot measure the prompt, so nothing will be added: {error}")
    patterns = read_blocklist(state)
    result = plan(data, recent_texts(history, args.days), patterns, tokenizer, args)

    for term, count, why in result["dropped"]:
        print(f"{'would drop' if args.dry_run else 'drop'} {term} ({why})")
    for c in result["added"]:
        print(f"{'would add' if args.dry_run else 'add'} {c['term']} ({c['count']} times in {args.days} days, {c['kind']})")
    for c, why in result["skipped"]:
        print(f"not added: {c['term']} ({c['count']} times, {c['kind']}): {why}")
    if result["tokens"] is not None:
        print(f"prompt: {result['tokens']} of {PROMPT_TERM_BUDGET} tokens; your own terms take {result['mine_tokens']}")
        if result["mine_tokens"] > PROMPT_TERM_BUDGET:
            print("your own terms alone are over the budget: the app ignores the last of them")
    changed = result["terms"] != data.get("terms", []) or result["auto"] != data.get("auto_terms", [])
    if not changed:
        print("no change")
    if args.dry_run or not changed:
        if not args.dry_run and not args.quiet_log:
            log_change(state, f"daily update: no change ({len(result['terms'])} terms, {len(result['auto'])} automatic)")
        return 0
    data["terms"] = result["terms"]
    if result["auto"]:
        data["auto_terms"] = result["auto"]
    else:
        data.pop("auto_terms", None)
    write_dictionary(state, dictionary, data)
    for term, count, why in result["dropped"]:
        log_change(state, f"dropped {term} ({why})")
    for c in result["added"]:
        log_change(state, f"added {c['term']} ({c['count']} times in {args.days} days)")
    for c, why in result["skipped"]:
        log_change(state, f"not added {c['term']} ({c['count']} times): {why}")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Add frequent Latin-script names from the history to dictionary.json.")
    parser.add_argument("--dry-run", action="store_true", help="show what would change, write nothing")
    parser.add_argument("--list", action="store_true", help="show the terms and replacements")
    parser.add_argument("--remove", action="append", default=[], metavar="WORD", help="remove a term and block it from coming back")
    parser.add_argument("--remove-replacement", action="append", default=[], metavar="PHRASE", help="remove a replacement")
    parser.add_argument("--state", type=Path, help="LocalSTT's data folder (default %%APPDATA%%\\LocalSTT)")
    parser.add_argument("--tokenizer", type=Path, help="the model's tokenizer.json")
    # Matches LocalSTT's default history retention: older entries are deleted anyway.
    parser.add_argument("--days", type=int, default=7, help="how far back to look (default 7, LocalSTT's history retention)")
    parser.add_argument("--min-count", type=int, default=5, help="times a word must occur to be added (default 5)")
    parser.add_argument("--min-dictations", type=int, default=3, help="separate dictations it must occur in (default 3)")
    parser.add_argument("--keep-count", type=int, default=2, help="an added term is dropped below this count (default 2)")
    parser.add_argument("--quiet-log", action="store_true", help="do not log runs that change nothing")
    args = parser.parse_args(argv)
    state = None
    try:
        state, dictionary, history = locate(args)
        if args.list:
            show(dictionary)
            return 0
        if args.remove or args.remove_replacement:
            ok = all([remove_term(state, dictionary, w, args.dry_run) for w in args.remove]
                     + [remove_replacement(state, dictionary, p, args.dry_run) for p in args.remove_replacement])
            return 0 if ok else 1
        return update(args, state, dictionary, history)
    except Exception as error:  # a scheduled run has nobody watching: leave a trace
        print(f"error: {error}", file=sys.stderr)
        if state and state.exists() and not args.dry_run:
            try:
                log_change(state, f"error: {error}")
            except OSError:
                pass
        return 1


if __name__ == "__main__":
    sys.exit(main())
