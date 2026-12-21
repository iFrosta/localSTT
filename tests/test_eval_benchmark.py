import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import eval_benchmark as eb  # noqa: E402


class Metrics(unittest.TestCase):
    def test_normalization_ignores_case_punctuation_and_yo(self):
        self.assertEqual(eb.normalize("Ещё раз, ПРИВЕТ! Во-первых: API."), ["еще", "раз", "привет", "во", "первых", "api"])

    def test_word_and_character_errors(self):
        s = eb.Scores()
        row = s.add("сохраняет результат в PostgreSQL", "сохраняет результаты в постгрес")
        self.assertEqual(row["wer"], 0.5)
        self.assertEqual((s.wer.errors, s.wer.total), (2, 4))
        self.assertEqual((s.term_wer.errors, s.term_wer.total), (1, 1))
        self.assertGreater(s.cer.rate(), 0)

    def test_inserted_latin_word_is_a_term_error(self):
        s = eb.Scores()
        s.add("добавь кэш в Redis", "добавь кэш Redis в Redis")
        self.assertEqual((s.term_wer.errors, s.term_wer.total), (1, 1))

    def test_english_recording_has_no_terms(self):
        s = eb.Scores()
        s.add("Merge the branch", "Merge the bench", terms=False)
        self.assertEqual(s.term_wer.total, 0)
        self.assertEqual(s.wer.errors, 1)

    def test_only_checked_recordings_are_loaded(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            for name in ("a", "b"):
                (d / f"{name}.wav").write_bytes(b"")
                (d / f"{name}.json").write_text('{"language": "ru", "live": false}', encoding="utf-8")
            (d / "a.ref.txt").write_text("Правильный текст", encoding="utf-8")
            (d / "c.ref.txt").write_text("no audio", encoding="utf-8")
            recordings = eb.load_recordings(d, None)
            self.assertEqual([r.id for r in recordings], ["a"])
            self.assertEqual(recordings[0].language, "ru")


if __name__ == "__main__":
    unittest.main()
