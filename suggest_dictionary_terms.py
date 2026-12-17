"""Propose dictionary terms from what LocalSTT has already transcribed.

Reads history.jsonl (kept when "Keep a history of dictations" is on) and prints two
lists, with counts:

- Latin words: names and terms Whisper already writes in Latin letters. The frequent
  ones are worth listing under "terms" in dictionary.json, so the spelling holds.
- Cyrillic forms of a Latin word: "пиар" for PR, "коммит" for commit, "мейлбокс" for
  mailbox. Each is a candidate for "replacements", or a sign that the Latin word belongs
  in "terms". The match is a phonetic guess, so read the list before copying from it.

Nothing is written: dictionary.json is only read, to mark what it already has.

    python3 suggest_dictionary_terms.py
    python3 suggest_dictionary_terms.py --term tmux --term Kimi --since 2026-12-01
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

LATIN_WORD = re.compile(r"[A-Za-z][A-Za-z0-9]*(?:[-._'][A-Za-z0-9]+)*")
CYRILLIC_WORD = re.compile(r"[А-Яа-яЁё]+")
STOPWORDS = set(
    "a an and are as at be but by do for from has have i if in is it its me my no not of "
    "on or our so that the this to up us was we what when will with you your yes ok".split()
)
TRANSLIT = dict(zip("абвгдеёзийклмнопрстуфхыэ", "abvgdeeziiklmnoprstufhie"))
TRANSLIT.update({"ж": "zh", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "sch", "ю": "iu", "я": "ia", "ъ": "", "ь": ""})
# How each Latin letter is read out in Russian, for acronyms said letter by letter: PR → пиар.
LETTER_NAMES = {
    "a": "эй", "b": "би", "c": "си", "d": "ди", "e": "и", "f": "эф", "g": "джи", "h": "эйч", "i": "ай",
    "j": "джей", "k": "кей", "l": "эл", "m": "эм", "n": "эн", "o": "оу", "p": "пи", "q": "кью", "r": "ар",
    "s": "эс", "t": "ти", "u": "ю", "v": "ви", "w": "дабл ю", "x": "икс", "y": "уай", "z": "зед",
}
# Case and plural endings, longest first, so "коммитами" and "коммит" meet at one stem.
ENDINGS = ("ами", "ями", "ого", "ему", "ом", "ем", "ой", "ей", "ах", "ях", "ам", "ям", "ов", "ев",
           "ы", "и", "а", "я", "у", "ю", "е")


def phonetic(latin: str) -> str:
    """A rough sound key for Latin-script text, so 'commit' and 'kommit' compare equal."""
    s = re.sub(r"[^a-z0-9]", "", latin.lower())
    for old, new in (("dzh", "j"), ("zh", "j"), ("dge", "j"), ("ph", "f"), ("ck", "k"), ("qu", "kv"),
                     ("q", "k"), ("x", "ks"), ("w", "v"), ("ee", "i"), ("ea", "e"), ("oo", "u"),
                     ("au", "o"), ("y", "i")):
        s = s.replace(old, new)
    s = re.sub(r"ge$", "j", s)
    s = re.sub(r"c(?=[ei])", "s", s).replace("c", "k")
    if len(s) > 3 and s.endswith("e") and s[-2] not in "aeiou":
        s = s[:-1]
    return re.sub(r"(.)\1+", r"\1", s)


def transliterate(cyrillic: str) -> str:
    return "".join(TRANSLIT.get(ch, ch) for ch in cyrillic.lower())


def stems(word: str) -> set[str]:
    word = word.lower().replace("ё", "е")
    found = {word}
    for ending in ENDINGS:
        if word.endswith(ending) and len(word) - len(ending) >= 3:
            found.add(word[: -len(ending)])
    return found


def distance(a: str, b: str) -> int:
    previous = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        current = [i]
        for j, cb in enumerate(b, 1):
            current.append(min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (ca != cb)))
        previous = current
    return previous[-1]


def allowed_distance(key: str) -> int:
    # Short keys must match exactly: Russian is full of short words that sound like
    # short English ones (так and task, нам and name).
    return 0 if len(key) < 6 else 1 if len(key) < 10 else 2


def spelled(term: str) -> str | None:
    """'PR' as said aloud in Russian, for short all-capital acronyms."""
    if 2 <= len(term) <= 5 and term.isalpha() and term.isupper():
        return "".join(LETTER_NAMES[ch] for ch in term.lower()).replace(" ", "")
    return None


def read_texts(history: Path, since: str | None) -> list[str]:
    texts = []
    with history.open(encoding="utf-8", errors="replace") as stream:
        for line in stream:
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(row, dict) or not isinstance(row.get("text"), str):
                continue
            if since and str(row.get("ts", "")) < since:
                continue
            texts.append(row["text"])
    return texts


def latin_words(texts: list[str]) -> dict[str, Counter]:
    """Lower-cased word → how often each spelling of it occurs."""
    words: dict[str, Counter] = defaultdict(Counter)
    for text in texts:
        for word in LATIN_WORD.findall(text):
            word = word.strip("-._'")
            if len(word) >= 2 and word.lower() not in STOPWORDS:
                words[word.lower()][word] += 1
    return words


def cyrillic_forms(texts: list[str], targets: list[str], min_count: int) -> dict[str, Counter]:
    """Target term → Cyrillic words that sound like it, with their counts."""
    counts = Counter(word.lower() for text in texts for word in CYRILLIC_WORD.findall(text))
    keys = []
    for target in targets:
        key = phonetic(target)
        letters = spelled(target)
        if len(key) >= 4 or letters:
            keys.append((target, key if len(key) >= 4 else None, letters))
    found: dict[str, Counter] = defaultdict(Counter)
    for word, count in counts.items():
        if count < min_count or len(word) < 3:
            continue
        candidates = stems(word)
        sounds = {phonetic(transliterate(stem)) for stem in candidates}
        for target, key, letters in keys:
            if letters and letters in candidates:
                found[target][word] += count
                continue
            if not key:
                continue
            limit = allowed_distance(key)
            for sound in sounds:
                if sound[:1] == key[:1] and abs(len(sound) - len(key)) <= limit and distance(sound, key) <= limit:
                    found[target][word] += count
                    break
    return found


def known_terms(dictionary: Path | None) -> set[str]:
    if not dictionary or not dictionary.exists():
        return set()
    try:
        data = json.loads(dictionary.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return set()
    known = {str(term).lower() for term in data.get("terms", [])}
    known.update(str(value).lower() for value in data.get("replacements", {}).values())
    return known


def default_state() -> Path | None:
    if os.environ.get("APPDATA"):
        return Path(os.environ["APPDATA"]) / "LocalSTT"
    # From WSL: the Windows profile's copy, when there is exactly one.
    found = glob.glob("/mnt/c/Users/*/AppData/Roaming/LocalSTT")
    return Path(found[0]) if len(found) == 1 else None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Propose dictionary.json terms from LocalSTT's history. Writes nothing.")
    parser.add_argument("--history", type=Path, help="history.jsonl (default: the one in %%APPDATA%%\\LocalSTT)")
    parser.add_argument("--dictionary", type=Path, help="dictionary.json to mark terms it already has")
    parser.add_argument("--term", action="append", default=[], help="also look for Cyrillic forms of this word")
    parser.add_argument("--since", help="only dictations from this date on, e.g. 2026-12-01")
    parser.add_argument("--min-count", type=int, default=2, help="ignore words seen fewer times (default 2)")
    parser.add_argument("--limit", type=int, default=80, help="rows per list (default 80)")
    args = parser.parse_args(argv)

    state = default_state()
    history = args.history or (state / "history.jsonl" if state else None)
    if not history or not history.exists():
        parser.error("history.jsonl not found; pass --history")
    dictionary = args.dictionary or (state / "dictionary.json" if state else None)
    known = known_terms(dictionary)
    texts = read_texts(history, args.since)

    latin = latin_words(texts)
    ranked = sorted(latin.items(), key=lambda item: (-sum(item[1].values()), item[0]))
    print(f"{len(texts)} dictations in {history}\n")
    print("Latin words (count, spellings; * already in the dictionary):")
    for lower, spellings in [item for item in ranked if sum(item[1].values()) >= args.min_count][: args.limit]:
        mark = "*" if lower in known else " "
        forms = ", ".join(spelling for spelling, _ in spellings.most_common())
        print(f"  {sum(spellings.values()):5} {mark} {forms}")

    # Words Whisper wrote in Latin letters often enough, the dictionary's terms, and --term.
    frequent = [spellings.most_common(1)[0][0] for _, spellings in ranked if sum(spellings.values()) >= args.min_count]
    targets = list(dict.fromkeys(frequent + sorted(known_terms_original(dictionary)) + args.term))
    forms = cyrillic_forms(texts, targets, args.min_count)
    print("\nCyrillic forms of Latin words (Latin count ← Cyrillic forms and counts):")
    rows = sorted(forms.items(), key=lambda item: (-sum(item[1].values()), item[0].lower()))
    for target, variants in rows[: args.limit]:
        latin_count = sum(latin.get(target.lower(), Counter()).values())
        listed = ", ".join(f"{word} {count}" for word, count in variants.most_common())
        mark = "*" if target.lower() in known else " "
        print(f"  {mark} {target} ({latin_count}) ← {listed}")
    return 0


def known_terms_original(dictionary: Path | None) -> set[str]:
    if not dictionary or not dictionary.exists():
        return set()
    try:
        data = json.loads(dictionary.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return set()
    return {str(term) for term in data.get("terms", []) if isinstance(term, str)}


if __name__ == "__main__":
    sys.exit(main())
