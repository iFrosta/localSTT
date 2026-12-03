"""Check the known synthetic recordings while ignoring punctuation and case."""
import re
import sys
import unicodedata
from pathlib import Path


def words(text):
    text = unicodedata.normalize("NFC", text).casefold().replace("’", "'")
    return re.findall(r"[^\W_]+(?:'[^\W_]+)?", text)


reference = {
    "english": "Please leave the message in the chat until tomorrow morning.",
    "russian": "Привет как дела пока не родила",
    "casual": "Бля пиздец какой нахуй я просто вахую сука нихуесе",
    "mixed": "За окном такая солнечная погода, I'm fucking crazy.",
}
failures = []
for name, expected in reference.items():
    actual = (Path(sys.argv[1]) / (name + ".txt")).read_text(encoding="utf-8")
    if words(actual) != words(expected):
        failures.append(f"{name}: expected {expected!r}, got {actual.strip()!r}")
if failures:
    sys.exit("\n".join(failures))
print("PASS: normalized words match in all four synthesized utterances.")
