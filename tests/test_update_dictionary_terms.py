import io
import json
import re
import tempfile
import unittest
from contextlib import redirect_stdout
from datetime import datetime
from pathlib import Path

import update_dictionary_terms as update

ROOT = Path(__file__).resolve().parents[1]


class WordCount:
    """Stands in for Whisper's tokenizer: one token per word or punctuation mark."""

    def encode(self, text):
        return re.findall(r"\w+|[^\w\s]", text)


def history_rows(texts):
    stamp = datetime.now().strftime("%Y-%m-%dT%H:%M:%S")
    return "\n".join(json.dumps({"ts": stamp, "text": t}, ensure_ascii=False) for t in texts) + "\n"


class Folder:
    def __init__(self, terms, texts, auto=None, replacements=None):
        self.temp = tempfile.TemporaryDirectory()
        self.state = Path(self.temp.name)
        data = {"terms": terms, "replacements": replacements or {"Кеми": "Kimi"}}
        if auto:
            data["auto_terms"] = auto
        (self.state / "dictionary.json").write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
        (self.state / "history.jsonl").write_text(history_rows(texts), encoding="utf-8")

    def run(self, *args):
        out = io.StringIO()
        original = update.load_tokenizer
        update.load_tokenizer = lambda state, explicit: WordCount()
        try:
            with redirect_stdout(out):
                code = update.main(["--state", str(self.state), *args])
        finally:
            update.load_tokenizer = original
        return code, out.getvalue()

    def data(self):
        return json.loads((self.state / "dictionary.json").read_text(encoding="utf-8"))


class UpdateDictionaryTermsTests(unittest.TestCase):
    def test_constants_match_the_app(self):
        header = (ROOT / "native" / "dictionary.hpp").read_text(encoding="utf-8")
        source = (ROOT / "native" / "dictionary.cpp").read_text(encoding="utf-8")
        self.assertIn(f"prompt_term_budget = {update.PROMPT_TERM_BUDGET};", header)
        for prefix in update.PROMPT_PREFIXES:
            self.assertIn(f'"{prefix}"', source)

    def test_prompt_says_each_term_once_like_the_app(self):
        terms = ["Claude", "Claude Code", "git", "GitHub", "block", "block-engine", "CLAUDE", "Windows", "Windows Terminal"]
        # The same case as native/tests/dictionary.cpp.
        self.assertEqual(update.prompt_terms(terms), ["Claude Code", "git", "GitHub", "block", "block-engine", "Windows Terminal"])
        self.assertEqual(update.prompt_terms(["Claude"]), ["Claude"])

    def test_real_tokenizer_matches_the_reference(self):
        path = ROOT / "native-install" / "models" / "ctranslate2" / "large-v3-turbo" / "tokenizer.json"
        if not path.exists():
            self.skipTest("model not installed")
        tokenizer = update.Tokenizer(path)
        for case in json.loads((ROOT / "native" / "tests" / "tokenizer-reference.json").read_text(encoding="utf-8")):
            self.assertEqual(tokenizer.encode(case["text"]), case["ids"], case["text"])

    def test_only_names_are_chosen(self):
        texts = ["Проверь RPC и BE, потом Windows", "BE снова, Windows тоже, check order",
                 "Опять BE и Windows, Zabral", "BE, Windows и flow", "BE и Windows, hola, Hello",
                 "забрал, забрал, забрал, забрал, забрал, Zabral, Zabral, Zabral, Zabral, забрал",
                 "забрал забрал забрал забрал забрал забрал", "USB3 USB3 USB3", "USB3 USB3"]
        patterns = ["hola", "hello", "haha*"]
        found = {c["term"]: c["kind"] for c in update.candidates(texts, ["RPC"], patterns, 5, 3)}
        self.assertEqual(found, {"BE": "acronym", "Windows": "name"})
        self.assertNotIn("USB3", found, "two dictations are not enough")

    def test_update_keeps_your_terms_and_respects_the_budget(self):
        texts = ["BE и Windows"] * 6 + ["Tokyo3"] * 6
        folder = Folder(["Kimi", "Claude"], texts, auto=["Claude"])
        self.addCleanup(folder.temp.cleanup)
        code, out = folder.run("--dry-run")
        self.assertEqual(code, 0)
        self.assertIn("would drop Claude", out)
        self.assertEqual(folder.data()["terms"], ["Kimi", "Claude"], "dry run writes nothing")

        # "We talk about Kimi, BE, Tokyo3." is 9 words and marks; Windows needs 11.
        update_budget = update.PROMPT_TERM_BUDGET
        update.PROMPT_TERM_BUDGET = 10
        try:
            code, out = folder.run()
        finally:
            update.PROMPT_TERM_BUDGET = update_budget
        data = folder.data()
        self.assertEqual(data["terms"][0], "Kimi")
        self.assertEqual(len(data["terms"]), 3, out)
        self.assertEqual(data["auto_terms"], data["terms"][1:])
        self.assertIn("does not fit the prompt", out)
        log = (folder.state / "dictionary-changes.log").read_text(encoding="utf-8")
        self.assertIn("dropped Claude", log)
        self.assertIn("added BE", log)
        self.assertTrue(list((folder.state / "dictionary-backups").glob("dictionary-*.json")))
        self.assertEqual(data["replacements"], {"Кеми": "Kimi"}, "replacements are never touched")

    def test_removed_words_do_not_come_back(self):
        texts = ["BE и Windows"] * 6
        folder = Folder(["Kimi"], texts)
        self.addCleanup(folder.temp.cleanup)
        folder.run()
        self.assertIn("BE", folder.data()["terms"])
        code, _ = folder.run("--remove", "BE", "--remove", "Kimi", "--remove-replacement", "кеми")
        self.assertEqual(code, 0)
        data = folder.data()
        self.assertEqual(data["terms"], ["Windows"])
        self.assertEqual(data["replacements"], {})
        folder.run()
        self.assertEqual(folder.data()["terms"], ["Windows"], "blocked words stay out")
        blocklist = (folder.state / "dictionary-blocklist.txt").read_text(encoding="utf-8")
        self.assertTrue(blocklist.splitlines()[-2:] == ["be", "kimi"])
        self.assertIn("dimatorzok", blocklist, "made from the shipped list")


if __name__ == "__main__":
    unittest.main()
