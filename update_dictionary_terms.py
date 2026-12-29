"""Keep dictionary.json's term list in step with what you actually dictate.

Run once a day (install-dictionary-update.ps1 schedules it). Only the first terms fit the
part of Whisper's prompt LocalSTT gives them (the rest are left out from the end), so it
orders "terms" by how useful each is in the prompt, and adds Latin-script names that keep
coming up: acronyms (RPC, BE), words with digits or inner capitals (USB3, SyncDev) and
names written with a capital letter in the middle of a sentence (Windows).

- Every term gets a score from history.jsonl, remembered in term-stats.json with a 30-day
  half-life, so it outlasts the 7 days of history: how often you said it, and, weighing
  more, how often Whisper got it wrong (see score()). Terms not said lately sink.
- Terms listed under "pinned" in dictionary.json stay first, in that order.
- Your own terms are never removed; one that sinks past the budget stays in the file.
- Terms it added are listed under "auto_terms" as well, compete in the same ranking, go in
  only if they land inside the budget, and are dropped again once they stop occurring.
- Replacements are never added. Words in the blocklist are never added.
- The budget is measured with the model's own tokenizer, as the app measures it.

Before each write dictionary.json is copied to dictionary-backups\\, and every change is
appended to dictionary-changes.log, both next to dictionary.json in %APPDATA%\\LocalSTT.
LocalSTT re-reads the file before each dictation, so no restart is needed.

    python3 update_dictionary_terms.py --dry-run        # what would change
    python3 update_dictionary_terms.py                  # apply it
    python3 update_dictionary_terms.py --list           # terms with scores, and replacements
    python3 update_dictionary_terms.py --remove WORD    # remove a term and block it
    python3 update_dictionary_terms.py --remove-replacement PHRASE
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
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
STATS = "term-stats.json"
# Ranking (see score()): an error weighs four mentions, a mention of a term you have had to
# write replacements for weighs two, and everything halves every 30 days.
HALF_LIFE_DAYS = 30.0
MENTION_WEIGHT = 1.0
REPLACED_MENTION_WEIGHT = 2.0
ERROR_WEIGHT = 4.0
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


# --- Usefulness: stats kept across runs -------------------------------------------------
def read_rows(history: Path) -> list[tuple[str, str]]:
    """(timestamp, text) of every dictation in the history, oldest first."""
    rows = []
    with history.open(encoding="utf-8", errors="replace") as stream:
        for line in stream:
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(row, dict) and isinstance(row.get("text"), str) and isinstance(row.get("ts"), str):
                rows.append((row["ts"], row["text"]))
    return sorted(rows)


def row_id(ts: str, text: str) -> str:
    return ts + "|" + hashlib.sha1(text.encode("utf-8")).hexdigest()[:12]


def parse_time(ts: str) -> datetime | None:
    try:
        return datetime.strptime(ts[:19], "%Y-%m-%dT%H:%M:%S")
    except ValueError:
        return None


def decay(days: float) -> float:
    return 0.5 ** (max(0.0, days) / HALF_LIFE_DAYS)


def count_word(term: str, text: str) -> int:
    """Whole-word, case-insensitive occurrences of `term` in `text`."""
    term, text = term.lower(), text.lower()
    count, pos = 0, text.find(term)
    while pos != -1:
        end = pos + len(term)
        if (pos == 0 or not word_char(text[pos - 1])) and (end == len(text) or not word_char(text[end])):
            count += 1
        pos = text.find(term, pos + 1)
    return count


class Misheard:
    """Words in recognised text that are a term Whisper got wrong and nothing fixed: a Cyrillic
    form that sounds like it (коммит for commit, as suggest_dictionary_terms.py finds them) or
    a Latin spelling that sounds the same but is written differently (Claud for Claude)."""

    def __init__(self, terms: list[str], replacements: dict):
        known = {t.lower() for t in terms} | {str(v).lower() for v in replacements.values()} | {str(k).lower() for k in replacements}
        self.known = known
        self.keys = []
        for term in terms:
            if not suggest.LATIN_WORD.fullmatch(term):
                continue  # several words, or not Latin: replacements are the only signal
            key, letters = suggest.phonetic(term), suggest.spelled(term)
            if len(key) >= 4 or letters:
                self.keys.append((term, key if len(key) >= 4 else None, letters))
        self.cache: dict[str, list[str]] = {}

    def _sounds_like(self, word: str, cyrillic: bool) -> list[str]:
        candidates = suggest.stems(word) if cyrillic else {word}
        sounds = {suggest.phonetic(suggest.transliterate(stem) if cyrillic else stem) for stem in candidates}
        found = []
        for term, key, letters in self.keys:
            # The term with or without a plural or possessive ending (searcher, Searchers's) is no error.
            if not cyrillic and any(a == b + end for a, b in ((word, term.lower()), (term.lower(), word)) for end in ("s", "es", "'s")):
                continue
            if cyrillic and letters and letters in candidates:
                found.append(term)
                continue
            if not key:
                continue
            limit = suggest.allowed_distance(key)
            if any(s[:1] == key[:1] and abs(len(s) - len(key)) <= limit and suggest.distance(s, key) <= limit for s in sounds):
                found.append(term)
        return found

    def errors(self, text: str) -> Counter:
        found = Counter()
        for word in suggest.CYRILLIC_WORD.findall(text) + [w.strip("-._'") for w in suggest.LATIN_WORD.findall(text)]:
            lower = word.lower()
            if len(lower) < 3 or lower in self.known or lower in suggest.STOPWORDS:
                continue
            if lower not in self.cache:
                self.cache[lower] = self._sounds_like(lower, bool(suggest.CYRILLIC_WORD.fullmatch(lower)))
            for term in self.cache[lower]:
                found[term] += 1
        return found


def replaced_terms(replacements: dict) -> set[str]:
    """Terms a replacement writes: ones Whisper has been seen to get wrong."""
    return {str(value).lower() for value in replacements.values()}


def update_stats(stats: dict, rows: list[tuple[str, str]], terms: list[str], replacements: dict, at: datetime) -> dict:
    """The stats with every history entry not yet counted added, decayed to `at`. Idempotent:
    an entry is counted once, however often this runs; a term seen for the first time is
    counted over the whole history there is."""
    stats = json.loads(json.dumps(stats)) if isinstance(stats, dict) else {}
    table = stats.get("terms") if isinstance(stats.get("terms"), dict) else {}
    updated = parse_time(str(stats.get("updated", ""))) or at
    factor = decay((at - updated).total_seconds() / 86400)
    for entry in table.values():
        entry["mentions"] = float(entry.get("mentions", 0)) * factor
        entry["errors"] = float(entry.get("errors", 0)) * factor
    watermark = parse_time(str(stats.get("watermark", "")))
    seen = set(stats.get("seen", [])) if isinstance(stats.get("seen"), list) else set()
    fresh = [t for t in terms if t.lower() not in table]
    misheard = Misheard(terms, replacements)

    def counted(ts: str, text: str) -> bool:
        when = parse_time(ts)
        if watermark is None or when is None:
            return False
        return when <= watermark - timedelta(days=1) or row_id(ts, text) in seen

    for term in terms:
        table.setdefault(term.lower(), {"term": term, "mentions": 0.0, "errors": 0.0, "last_seen": None})["term"] = term
    newest = watermark
    for ts, text in rows:
        when = parse_time(ts)
        if when is None or when > at:
            continue
        newest = when if newest is None or when > newest else newest
        weight = decay((at - when).total_seconds() / 86400)
        targets = terms if not counted(ts, text) else fresh
        if not targets:
            continue
        errors = misheard.errors(text)
        for term in targets:
            mentions, wrong = count_word(term, text), errors.get(term, 0)
            if mentions or wrong:
                entry = table[term.lower()]
                entry["mentions"] += mentions * weight
                entry["errors"] += wrong * weight
                entry["last_seen"] = max(filter(None, [entry.get("last_seen"), ts[:19]]))
    # Forget what no term keeps any more of; a term in the dictionary always stays.
    keep = {t.lower() for t in terms}
    table = {k: v for k, v in table.items() if k in keep or v["mentions"] + v["errors"] >= 0.01}
    if newest is not None:
        stats["watermark"] = newest.strftime("%Y-%m-%dT%H:%M:%S")
        stats["seen"] = sorted(row_id(ts, text) for ts, text in rows
                               if (parse_time(ts) or datetime.min) >= newest - timedelta(days=2))
    stats.update({"version": 1, "half_life_days": HALF_LIFE_DAYS, "updated": at.strftime("%Y-%m-%dT%H:%M:%S"), "terms": table})
    return stats


def score(entry: dict | None, replaced: bool) -> float:
    """How much a term gains from being in the prompt. An error (a form of it Whisper wrote
    and nothing fixed) weighs four mentions: the prompt is what keeps Whisper from mangling a
    word, and a word it already spells right gains little. A mention of a term that has
    replacements weighs two: you wrote them because Whisper got it wrong, and the text keeps
    no trace of which mentions they fixed."""
    if not entry:
        return 0.0
    mention = REPLACED_MENTION_WEIGHT if replaced else MENTION_WEIGHT
    return round(entry.get("mentions", 0) * mention + entry.get("errors", 0) * ERROR_WEIGHT, 3)


def ranked(terms: list[str], pinned: list[str], scores: dict[str, float]) -> list[str]:
    """Pinned first, in their order; then by score, ties in the current order."""
    pins = [t for p in pinned for t in terms if t.lower() == p.lower()]
    pins = list(dict.fromkeys(pins))
    rest = [t for t in terms if t not in pins]
    return pins + sorted(rest, key=lambda t: (-scores.get(t.lower(), 0.0), rest.index(t)))


def fitting(tokenizer: Tokenizer | None, terms: list[str]) -> int:
    """How many terms from the start fit the budget, counted as the app counts them."""
    if tokenizer is None:
        return len(terms)
    fitted = 0
    while fitted < len(terms) and prompt_tokens(tokenizer, terms[: fitted + 1]) <= PROMPT_TERM_BUDGET:
        fitted += 1
    return fitted


def plan(data: dict, rows: list[tuple[str, str]], patterns: list[str], tokenizer: Tokenizer | None, args,
         stats: dict | None = None, at: datetime | None = None) -> dict:
    at = at or datetime.now()
    since = (at - timedelta(days=args.days)).strftime("%Y-%m-%dT%H:%M:%S")
    texts = [text for ts, text in rows if ts >= since]
    terms = [t for t in data.get("terms", []) if isinstance(t, str)]
    auto = [t for t in data.get("auto_terms", []) if isinstance(t, str) and t in terms]
    pinned = [t for t in data.get("pinned", []) if isinstance(t, str)]
    replacements = data.get("replacements", {}) if isinstance(data.get("replacements"), dict) else {}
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
    found = candidates(texts, mine + keep, patterns, args.min_count, args.min_dictations)
    # A new name can only go in once the prompt can be measured.
    offered = [c["term"] for c in found] if tokenizer is not None else []
    pool = mine + keep + offered
    stats = update_stats(stats or {}, rows, pool, replacements, at)
    replaced = replaced_terms(replacements)
    scores = {t.lower(): score(stats["terms"].get(t.lower()), t.lower() in replaced) for t in pool}
    order = ranked(pool, pinned, scores)
    fitted = fitting(tokenizer, order)
    inside_budget = set(order[:fitted])
    added = [c for c in found if c["term"] in offered and c["term"] in inside_budget]
    skipped = [(c, "no tokenizer to measure the prompt") for c in found if tokenizer is None]
    skipped += [(dict(c, score=scores[c["term"].lower()]), "does not fit the prompt")
                for c in found if c["term"] in offered and c["term"] not in inside_budget]
    final = [t for t in order if t not in offered or t in inside_budget]
    fitted = fitting(tokenizer, final)
    added_terms = [c["term"] for c in added]
    return {"mine": mine, "keep": keep, "dropped": dropped, "added": added, "skipped": skipped, "terms": final,
            "auto": [t for t in final if t in keep or t in added_terms], "stats": stats, "scores": scores,
            "pinned": [t for t in final if any(t.lower() == p.lower() for p in pinned)],
            "in_prompt": final[:fitted] if tokenizer else None, "out_of_prompt": final[fitted:] if tokenizer else [],
            "tokens": prompt_tokens(tokenizer, final[:fitted]) if tokenizer else None,
            "mine_tokens": prompt_tokens(tokenizer, mine) if tokenizer else None}


def describe(result: dict) -> list[str]:
    """The new order for the log and the console: what is in the prompt, what is out."""
    scores = result["scores"]
    label = lambda t: f"{t} ({scores.get(t.lower(), 0):.1f})"
    lines = []
    if result["in_prompt"] is not None:
        lines.append(f"in the prompt ({len(result['in_prompt'])} terms, {result['tokens']} of {PROMPT_TERM_BUDGET} tokens): "
                     + ", ".join(label(t) for t in result["in_prompt"]))
        lines.append("out of the prompt: " + (", ".join(label(t) for t in result["out_of_prompt"]) or "none"))
    else:
        lines.append("order: " + ", ".join(label(t) for t in result["terms"]))
    return lines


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


def stats_path(state: Path) -> Path:
    return state / STATS


def write_stats(state: Path, stats: dict) -> None:
    path = stats_path(state)
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(json.dumps(stats, ensure_ascii=False, indent=1) + "\n", encoding="utf-8", newline="\n")
    os.replace(temp, path)


def prepare(args, state: Path, dictionary: Path, history: Path):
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
    result = plan(data, read_rows(history), read_blocklist(state), tokenizer, args, read_json(stats_path(state), {}))
    return data, result, tokenizer


def show(args, state: Path, dictionary: Path, history: Path) -> None:
    data, result, tokenizer = prepare(args, state, dictionary, history)
    current = [t for t in data.get("terms", []) if isinstance(t, str)]
    auto, pinned = set(data.get("auto_terms", [])), {p.lower() for p in data.get("pinned", []) if isinstance(p, str)}
    inside_prompt = set(current[: fitting(tokenizer, current)]) if tokenizer else set()
    entries = result["stats"]["terms"]
    print(f"{dictionary}\n\nTerms in the file's order (P pinned, A added automatically; in = in the prompt now).")
    print("Score = mentions x1 (x2 with replacements) + errors x4, halving every 30 days.")
    print(f"  {'':2} {'':3} {'score':>7} {'said':>6} {'wrong':>6}  term")
    for term in data.get("terms", []):
        entry = entries.get(term.lower(), {})
        marks = ("P" if term.lower() in pinned else " ") + ("A" if term in auto else " ")
        where = "in " if term in inside_prompt else "   " if tokenizer else "?  "
        print(f"  {marks} {where} {result['scores'].get(term.lower(), 0):7.2f} {entry.get('mentions', 0):6.1f} {entry.get('errors', 0):6.1f}  {term}")
    if result["terms"] != data.get("terms", []):
        print("\nThe next run reorders them; --dry-run shows how.")
    print("\nReplacements:")
    for key, value in data.get("replacements", {}).items():
        print(f"    {key} → {value}")


def update(args, state: Path, dictionary: Path, history: Path) -> int:
    data, result, _ = prepare(args, state, dictionary, history)
    for term, count, why in result["dropped"]:
        print(f"{'would drop' if args.dry_run else 'drop'} {term} ({why})")
    for c in result["added"]:
        print(f"{'would add' if args.dry_run else 'add'} {c['term']} ({c['count']} times in {args.days} days, {c['kind']})")
    for c, why in result["skipped"]:
        detail = f", score {c['score']:.1f}" if "score" in c else ""
        print(f"not added: {c['term']} ({c['count']} times, {c['kind']}{detail}): {why}")
    if result["tokens"] is not None:
        print(f"prompt: {result['tokens']} of {PROMPT_TERM_BUDGET} tokens; your own terms would take {result['mine_tokens']}")
    order_changed = result["terms"] != data.get("terms", [])
    changed = order_changed or result["auto"] != data.get("auto_terms", [])
    if changed:
        print(("would order" if args.dry_run else "order") + " the terms:")
    for line in describe(result):
        print("  " + line)
    if not changed:
        print("no change")
    if args.dry_run:
        return 0
    write_stats(state, result["stats"])
    if not changed:
        if not args.quiet_log:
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
        log_change(state, f"not added {c['term']} ({c['count']} times" + (f", score {c['score']:.1f}" if "score" in c else "") + f"): {why}")
    if order_changed:
        for line in describe(result):
            log_change(state, "reordered by usefulness: " + line)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Order dictionary.json's terms by usefulness and add frequent Latin-script names from the history.")
    parser.add_argument("--dry-run", action="store_true", help="show what would change, write nothing")
    parser.add_argument("--list", action="store_true", help="show the terms with their scores, and the replacements")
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
            show(args, state, dictionary, history)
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
