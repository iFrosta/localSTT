import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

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


class MacWhisper(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name).resolve()
        contents = self.folder / "App With Spaces.app" / "Contents"
        self.cli = contents / "Helpers" / "whisper-cli"
        self.model = contents / "Resources" / "Models" / eb.MAC_MODEL
        for path in (self.cli, self.model):
            path.parent.mkdir(parents=True)
            path.touch()
        self.cli.chmod(0o755)
        self.commands = []
        run = patch.object(eb.subprocess, "run", side_effect=self.run_cli)
        run.start()
        self.addCleanup(run.stop)

    def run_cli(self, command, **kwargs):
        self.commands.append(command)
        if command[0] == "xcrun":
            return eb.subprocess.CompletedProcess(command, 0)
        if Path(command[0]).name == "simulate":
            self.assertEqual(Path(command[6]).read_text(), "hello")
            return eb.subprocess.CompletedProcess(command, 0, stdout=b'{"text":"hello","lag":[0.75]}')
        prefix = Path(command[command.index("-of") + 1])
        self.assertEqual(prefix.parent, Path(kwargs["cwd"]))
        self.assertNotEqual(prefix.parent, self.folder)
        audio = Path(command[command.index("-f") + 1])
        if audio.stem == "missing":
            # Some whisper-cli builds exit successfully even if no output was produced.
            return eb.subprocess.CompletedProcess(command, 0)
        prefix.with_suffix(".txt").write_text(f"  {audio.stem}  \n", encoding="utf-8")
        return eb.subprocess.CompletedProcess(command, 0)

    def main(self, *args):
        stdout = io.StringIO()
        with patch.object(sys, "argv", ["eval_benchmark.py", "--cli", str(self.cli), *args]):
            with contextlib.redirect_stdout(stdout):
                status = eb.main()
        return status, stdout.getvalue()

    def test_darwin_folder_uses_cli_model_and_beam_override(self):
        (self.folder / "hello world.wav").touch()
        (self.folder / "hello world.ref.txt").write_text("hello world", encoding="utf-8")
        report = self.folder / "report.json"
        model = self.folder / "other model.bin"
        model.touch()
        with patch.object(sys, "platform", "darwin"), patch.object(eb, "appdata") as appdata:
            status, _ = self.main("--dir", str(self.folder), "--model", str(model),
                                  "--beam-size", "1", "--json", str(report))
        appdata.assert_not_called()
        self.assertEqual(status, 0)
        self.assertEqual(json.loads(report.read_text())[0]["wer"], 0)
        self.assertEqual(self.commands[0][:6], [str(self.cli), "-m", str(model), "-otxt", "-bs", "1"])
        self.assertIn(str(self.folder / "hello world.wav"), self.commands[0])

    def test_command_adapter_list_format_preserves_order_and_reports_missing_output(self):
        listing = self.folder / "inputs.json"
        listing.write_text(json.dumps([
            {"id": "z", "file": "first.wav", "language": "ru"},
            {"id": "y", "file": "missing.wav", "language": "en"},
            {"id": "a", "file": "last.wav"},
        ]), encoding="utf-8")
        output = self.folder / "results.json"
        status, _ = self.main("--adapter", "whisper-cli", "--list", str(listing), "--output", str(output))
        self.assertEqual(status, 0)
        rows = json.loads(output.read_text())
        self.assertEqual([row["text"] for row in rows], ["first", "", "last"])
        self.assertIn("error", rows[1])
        self.assertGreaterEqual(rows[0]["seconds"], 0)
        self.assertEqual([cmd[cmd.index("-l") + 1] for cmd in self.commands], ["ru", "en", "auto"])
        self.assertEqual(self.commands[0][2], str(self.model))
        self.assertFalse(Path(self.commands[0][-1]).parent.exists())

    def test_live_replay_uses_alternate_model_and_reports_lag(self):
        import wave
        with wave.open(str(self.folder / "hello.wav"), "wb") as file:
            file.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
            file.writeframes(bytes(32000))
        (self.folder / "hello.ref.txt").write_text("hello", encoding="utf-8")
        live_model = self.folder / "live.bin"
        live_model.touch()
        report = self.folder / "live.json"
        status, _ = self.main("--adapter", "whisper-cli", "--dir", str(self.folder), "--live",
                              "--live-model", str(live_model), "--json", str(report))
        self.assertEqual(status, 0)
        self.assertEqual(self.commands[-1][2], live_model)
        self.assertEqual(json.loads(report.read_text())[0]["lag_median"], 0.75)

    def test_single_audio_can_run_without_reference(self):
        status, stdout = self.main("--adapter", "whisper-cli", "--audio", "hello.wav")
        self.assertEqual(status, 0)
        self.assertEqual(json.loads(stdout)["text"], "hello")


if __name__ == "__main__":
    unittest.main()
