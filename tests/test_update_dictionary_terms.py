import io
import json
import re
import tempfile
import unittest
from contextlib import redirect_stdout
from datetime import datetime, timedelta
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
        self.assertFalse((folder.state / update.STATS).exists(), "nor the stats")

        # "We talk about BE, Tokyo3, Windows." is 9 words and marks; Kimi would make it 11.
        update_budget = update.PROMPT_TERM_BUDGET
        update.PROMPT_TERM_BUDGET = 10
        try:
            code, out = folder.run()
        finally:
            update.PROMPT_TERM_BUDGET = update_budget
        data = folder.data()
        self.assertEqual(data["terms"], ["BE", "Tokyo3", "Windows", "Kimi"], out)
        self.assertEqual(data["auto_terms"], ["BE", "Tokyo3", "Windows"])
        self.assertIn("out of the prompt: Kimi (0.0)", out, "your own term stays in the file, past the budget")
        log = (folder.state / "dictionary-changes.log").read_text(encoding="utf-8")
        self.assertIn("dropped Claude", log)
        self.assertIn("added BE", log)
        self.assertIn("reordered by usefulness: in the prompt (3 terms", log)
        self.assertTrue(list((folder.state / "dictionary-backups").glob("dictionary-*.json")))
        self.assertEqual(data["replacements"], {"Кеми": "Kimi"}, "replacements are never touched")
        self.assertTrue((folder.state / update.STATS).exists())

    def test_a_candidate_that_does_not_make_the_cut_is_not_added(self):
        texts = ["Kimi, Kimi и BE"] * 6
        folder = Folder(["Kimi"], texts)
        self.addCleanup(folder.temp.cleanup)
        update_budget = update.PROMPT_TERM_BUDGET
        update.PROMPT_TERM_BUDGET = 5  # "We talk about Kimi." only
        try:
            _, out = folder.run()
        finally:
            update.PROMPT_TERM_BUDGET = update_budget
        self.assertEqual(folder.data()["terms"], ["Kimi"])
        self.assertIn("not added: BE (6 times, acronym, score 6.0): does not fit the prompt", out)

    def test_list_shows_scores(self):
        folder = Folder(["Kimi", "git"], ["Kimi и Кимми"] * 3, replacements={"Кимми": "Kimi"})
        self.addCleanup(folder.temp.cleanup)
        code, out = folder.run("--list")
        self.assertEqual(code, 0)
        self.assertRegex(out, r"in\s+6\.00\s+3\.0\s+0\.0\s+Kimi", "three mentions of a replaced term weigh two each")
        self.assertIn("Кимми → Kimi", out)
        self.assertEqual(folder.data()["terms"], ["Kimi", "git"], "--list writes nothing")


T0 = datetime(2026, 12, 30, 13, 0, 0)


def at(days_ago, text, hours=0):
    return ((T0 - timedelta(days=days_ago, hours=hours)).strftime("%Y-%m-%dT%H:%M:%S"), text)


class RankingTests(unittest.TestCase):
    def test_errors_weigh_more_than_mentions(self):
        rows = [at(1, "сделай commit"), at(1, "ещё commit"), at(1, "и commit"), at(1, "commit"), at(1, "commit"),
                at(1, "сделай деплой"), at(1, "потом деплоить")]
        stats = update.update_stats({}, rows, ["commit", "deploy"], {}, T0)
        commit, deploy = stats["terms"]["commit"], stats["terms"]["deploy"]
        self.assertAlmostEqual(commit["mentions"], 5 * update.decay(1), places=6)
        self.assertEqual(commit["errors"], 0)
        self.assertAlmostEqual(deploy["errors"], 2 * update.decay(1), places=6)
        self.assertGreater(update.score(deploy, False), update.score(commit, False), "two misheard beat five right")
        self.assertEqual(update.score(commit, True), 2 * update.score(commit, False), "a replaced term's mentions count twice")

    def test_misheard_forms(self):
        misheard = update.Misheard(["Claude", "Searchers", "PR", "git"], {"Клод": "Claude"})
        self.assertEqual(misheard.errors("Claud сказал"), {"Claude": 1}, "a Latin spelling that sounds the same")
        self.assertEqual(misheard.errors("один searcher и Searchers's"), {}, "the term with or without an ending is no error")
        self.assertEqual(misheard.errors("Клод и пиары"), {"PR": 1}, "a replacement key is not counted, an acronym said aloud is")
        self.assertEqual(misheard.errors("гит"), {}, "short words are left alone")

    def test_stats_count_each_entry_once_and_decay(self):
        rows = [at(2, "Kimi"), at(0, "Kimi Kimi", hours=1)]
        first = update.update_stats({}, rows, ["Kimi"], {}, T0)
        again = update.update_stats(first, rows, ["Kimi"], {}, T0)
        self.assertEqual(first["terms"], again["terms"], "running twice adds nothing")
        later = update.update_stats(first, rows, ["Kimi"], {}, T0 + timedelta(days=30))
        self.assertAlmostEqual(later["terms"]["kimi"]["mentions"], first["terms"]["kimi"]["mentions"] / 2, places=6)
        # The history moves on: old rows are deleted, a new one comes; only the new one is added.
        newer = rows[1:] + [at(-1, "Kimi")]
        after = update.update_stats(first, newer, ["Kimi"], {}, T0 + timedelta(days=1))
        expected = first["terms"]["kimi"]["mentions"] * update.decay(1) + 1
        self.assertAlmostEqual(after["terms"]["kimi"]["mentions"], expected, places=6)
        self.assertEqual(after["terms"]["kimi"]["last_seen"], newer[-1][0])

    def test_a_new_term_is_counted_over_the_whole_history(self):
        rows = [at(3, "Jito и Kimi"), at(1, "Jito")]
        first = update.update_stats({}, rows, ["Kimi"], {}, T0)
        both = update.update_stats(first, rows, ["Kimi", "Jito"], {}, T0)
        self.assertAlmostEqual(both["terms"]["jito"]["mentions"], update.decay(3) + update.decay(1), places=6)
        self.assertEqual(both["terms"]["kimi"], first["terms"]["kimi"])

    def test_terms_not_said_lately_sink_and_pins_stay_first(self):
        rows = [at(90, "Odysseus " * 4), at(1, "Jito")]
        stats = update.update_stats({}, rows, ["Odysseus", "Jito", "Kimi"], {}, T0)
        scores = {k: update.score(v, False) for k, v in stats["terms"].items()}
        self.assertLess(scores["odysseus"], scores["jito"], "four mentions three months ago weigh less than one yesterday")
        self.assertEqual(update.ranked(["Odysseus", "Jito", "Kimi"], [], scores), ["Jito", "Odysseus", "Kimi"])
        self.assertEqual(update.ranked(["Odysseus", "Jito", "Kimi"], ["kimi", "Gone"], scores), ["Kimi", "Jito", "Odysseus"],
                         "pinned first whatever the score; a pin no longer in the terms is ignored")
        self.assertEqual(update.ranked(["B", "A"], [], {}), ["B", "A"], "ties keep the current order")

    def test_pinned_and_auto_terms_in_one_ranking(self):
        folder = Folder(["Claude Code", "Claude", "Odysseus"], ["Claude и BE"] * 6, replacements={})
        self.addCleanup(folder.temp.cleanup)
        data = folder.data()
        data["pinned"] = ["Odysseus"]
        (folder.state / "dictionary.json").write_text(json.dumps(data), encoding="utf-8")
        folder.run()
        data = folder.data()
        self.assertEqual(data["terms"], ["Odysseus", "Claude", "BE", "Claude Code"])
        self.assertEqual(data["pinned"], ["Odysseus"], "the pins are kept as written")
        self.assertEqual(update.prompt_terms(data["terms"]), ["Odysseus", "BE", "Claude Code"], "a contained term is said once")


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
