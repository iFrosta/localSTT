import io
import json
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

import suggest_dictionary_terms as suggest


class SuggestDictionaryTermsTests(unittest.TestCase):
    def test_transliterations_meet_their_latin_word(self):
        self.assertEqual(suggest.phonetic("commit"), suggest.phonetic(suggest.transliterate("коммит")))
        self.assertEqual(suggest.phonetic("deploy"), suggest.phonetic(suggest.transliterate("деплой")))
        self.assertEqual(suggest.phonetic("Claude"), suggest.phonetic(suggest.transliterate("клод")))
        self.assertEqual(suggest.phonetic("merge"), suggest.phonetic(suggest.transliterate("мерж")))
        self.assertEqual(suggest.spelled("PR"), "пиар")
        self.assertIn("коммит", suggest.stems("коммитами"))

    def test_forms_and_counts(self):
        texts = ["Сделай коммит и PR", "Два коммита, пиар готов", "Там так и надо", "пиар"]
        forms = suggest.cyrillic_forms(texts, ["commit", "PR", "task", "name"], min_count=1)
        self.assertEqual(forms["commit"], {"коммит": 1, "коммита": 1})
        self.assertEqual(forms["PR"], {"пиар": 2})
        self.assertNotIn("task", forms, "short words must match exactly, not так")
        self.assertEqual(suggest.latin_words(texts)["pr"]["PR"], 1)

    def test_reads_history_and_leaves_the_dictionary_alone(self):
        with tempfile.TemporaryDirectory() as folder:
            history = Path(folder) / "history.jsonl"
            dictionary = Path(folder) / "dictionary.json"
            rows = [{"ts": "2026-12-01T10:00:00", "text": "Открой mailbox, мейлбокс"},
                    {"ts": "2026-12-02T10:00:00", "text": "mailbox и мейлбокс снова"}]
            history.write_text("\n".join(json.dumps(r, ensure_ascii=False) for r in rows) + "\nnot json\n", encoding="utf-8")
            dictionary.write_text(json.dumps({"terms": ["mailbox"]}), encoding="utf-8")
            before = dictionary.read_bytes()
            output = io.StringIO()
            with redirect_stdout(output):
                self.assertEqual(suggest.main(["--history", str(history), "--dictionary", str(dictionary)]), 0)
            self.assertEqual(dictionary.read_bytes(), before)
            text = output.getvalue()
            self.assertIn("2 dictations", text)
            self.assertIn("* mailbox (2) ← мейлбокс 2", text)
            self.assertEqual(len(suggest.read_texts(history, "2026-12-02")), 1)


if __name__ == "__main__":
    unittest.main()
