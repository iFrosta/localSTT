#!/usr/bin/env python3
"""Side-by-side report of several recognition models on your own LocalSTT recordings.

    python3 eval_adapters/compare_report.py --out /mnt/c/AI/LocalSTT-eval \\
        --run "gigaam-v4=~/venvs/gigaam/bin/python eval_adapters/gigaam.py --both {list} {output}" \\
        --run "tinyasr=python3 eval_adapters/tinyasr.py {list} {output}" \\
        --about "gigaam-v4=GigaAM-v4 RNNT e2e, GPU"
    python3 eval_adapters/compare_report.py --out /mnt/c/AI/LocalSTT-eval      # again from saved outputs

Recordings: <id>.wav + <id>.json from --dir (default %APPDATA%\\LocalSTT\\eval). The json
"text" (what LocalSTT's Whisper typed then) is the Whisper column; its "processing_time"
gives Whisper's speed. --run NAME=COMMAND runs a command adapter (the protocol of
eval_benchmark.py --adapter command, see template.py) and saves OUT/outputs/NAME.json;
without --run, the saved outputs are used. An output row may carry other heads next to
"text" (gigaam.py --both writes "raw"): each becomes its own column, NAME (raw).

References: <id>.ref.txt checked in Settings -> Evaluation (in --dir) come first; drafts in
--refs (default OUT/refs) fill the rest. A draft may have <id>.notes.json:
{"doubt": [{"phrase", "note"}], "decided": [{"phrase", "source"}]}; doubtful phrases get a
«проверить» marker, and WER is given on all references and on those without doubt. With
no references at all, only agreement between the models is shown.

Writes OUT/compare.html (dark, Russian) and OUT/compare.json (all texts and numbers). Text
is compared as eval_benchmark.py does: case, punctuation and ё ignored.

Copy approved drafts into LocalSTT's evaluation folder (they then count as checked there):

    python3 eval_adapters/compare_report.py --out /mnt/c/AI/LocalSTT-eval --install-refs clear   # drafts without «проверить»
    python3 eval_adapters/compare_report.py --out ... --install-refs 20261229-171438-246,20261229-194055-254
    (add --dry-run to see what it would copy). An existing .ref.txt is never overwritten; a
    recording LocalSTT has meanwhile deleted is copied back from --dir with its .wav and .json.
"""
from __future__ import annotations

import argparse
import html
import json
import re
import shutil
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
import eval_benchmark as eb  # noqa: E402

WHISPER = "LocalSTT Whisper"
NBSP = "\u00a0"


# ------------------------------------------------------------------ numbers (space-grouped thousands, decimal dot)

def num(value: float, decimals: int = 0) -> str:
    text = f"{value:,.{decimals}f}".replace(",", NBSP)
    if decimals:
        text = text.rstrip("0").rstrip(".")
    return text


def pct(value: float | None, decimals: int = 1) -> str:
    return "—" if value is None else f"{value * 100:.{decimals}f}{NBSP}%"


# ------------------------------------------------------------------ data

def load_recordings(folder: Path) -> list[dict]:
    out = []
    for meta in sorted(folder.glob("*.json")):
        stem = meta.stem
        wav = folder / (stem + ".wav")
        if not wav.exists() or stem.endswith(".notes"):
            continue
        try:
            info = json.loads(meta.read_text(encoding="utf-8-sig"))
        except ValueError:
            continue
        if info.get("live"):
            continue
        out.append({"id": stem, "wav": wav, "info": info, "duration": eb.audio_seconds(wav) or float(info.get("duration") or 0),
                    "language": info.get("language") if info.get("language") in ("ru", "en") else "ru"})
    return out


class HeadsAdapter(eb.CommandAdapter):
    """CommandAdapter that keeps every string field of a result row (extra heads)."""

    def transcribe(self, recordings):
        import shlex
        import subprocess
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            listing, result = Path(tmp) / "list.json", Path(tmp) / "result.json"
            listing.write_text(json.dumps([{"id": r.id, "file": str(r.audio), "language": r.language} for r in recordings], ensure_ascii=False), encoding="utf-8")
            proc = subprocess.run(self.command.format(list=shlex.quote(str(listing)), output=shlex.quote(str(result))), shell=True)
            if proc.returncode or not result.exists():
                raise SystemExit(f"{self.name}: the command failed")
            rows = json.loads(result.read_text(encoding="utf-8"))
        if len(rows) != len(recordings):
            raise SystemExit(f"{self.name}: {len(rows)} results for {len(recordings)} recordings")
        return rows


def run_model_heads(name: str, command: str, recordings: list[dict], out_dir: Path, about: str | None) -> None:
    rec = [eb.Recording(r["id"], r["wav"], "", r["language"], r["duration"], r["info"]) for r in recordings]
    print(f"{name}: {len(rec)} recordings ...", flush=True)
    began = time.perf_counter()
    rows = HeadsAdapter(name, command).transcribe(rec)
    wall = time.perf_counter() - began
    data = {"model": name, "about": about or "", "command": command, "wall_seconds": wall, "ran": time.strftime("%Y-%m-%d %H:%M"),
            "rows": [{"id": r.id, **row} for r, row in zip(rec, rows)]}
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / f"{name}.json").write_text(json.dumps(data, ensure_ascii=False, indent=1), encoding="utf-8")


def load_outputs(out_dir: Path, order: list[str] | None) -> list[dict]:
    """Saved model outputs; extra string heads become their own models."""
    models = []
    for path in sorted(out_dir.glob("*.json")):
        data = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data, dict) or "rows" not in data:
            continue
        by_id = {row["id"]: row for row in data["rows"]}
        models.append({"name": data["model"], "about": data.get("about", ""), "wall": data.get("wall_seconds"), "rows": by_id, "ran": data.get("ran", "")})
        heads = sorted({k for row in data["rows"] for k, v in row.items() if isinstance(v, str) and k not in ("id", "text", "error")})
        for head in heads:
            models.append({"name": f"{data['model']} ({head})", "about": (data.get("about", "") + f"; голова {head}").strip("; "),
                           "wall": None, "shared_time": data["model"], "ran": data.get("ran", ""),
                           "rows": {i: {"text": row.get(head, ""), "seconds": row.get("seconds", 0), **({"error": row["error"]} if row.get("error") else {})}
                                    for i, row in by_id.items()}})
    if order:
        rank = {n: i for i, n in enumerate(order)}
        models.sort(key=lambda m: rank.get(m["name"], len(rank)))
    return models


def load_refs(recordings: list[dict], drafts: Path | None) -> dict[str, dict]:
    refs = {}
    for r in recordings:
        checked = r["wav"].with_name(r["id"] + ".ref.txt")
        if checked.exists():
            refs[r["id"]] = {"text": checked.read_text(encoding="utf-8-sig").strip(), "kind": "checked", "doubt": [], "decided": []}
            continue
        if drafts is None:
            continue
        draft = drafts / (r["id"] + ".ref.txt")
        if draft.exists():
            notes = {}
            notes_file = drafts / (r["id"] + ".notes.json")
            if notes_file.exists():
                notes = json.loads(notes_file.read_text(encoding="utf-8"))
            refs[r["id"]] = {"text": draft.read_text(encoding="utf-8-sig").strip(), "kind": "draft",
                             "doubt": notes.get("doubt", []), "decided": notes.get("decided", [])}
    return refs


# ------------------------------------------------------------------ comparison

def agreement(a: str, b: str) -> tuple[int, int]:
    """(matching words, words in both) of the alignment of two texts."""
    wa, wb = eb.normalize(a), eb.normalize(b)
    same = sum(op == "=" for op, _, _ in eb.edit_ops(wa, wb))
    return same, len(wa) + len(wb)


def tokens(text: str) -> list[tuple[str, list[str]]]:
    """Whitespace tokens of a text with the normalized words each holds."""
    return [(tok, eb.normalize(tok)) for tok in text.split()]


def diff_html(text: str, base: str) -> tuple[str, int]:
    """The text with words that differ from base highlighted, and base words it lacks shown struck out."""
    toks = tokens(text)
    flat = [(w, i) for i, (_, ws) in enumerate(toks) for w in ws]
    ops = eb.edit_ops(eb.normalize(base), [w for w, _ in flat])
    bad: set[int] = set()
    missing: dict[int, list[str]] = {}
    j = 0
    for op, ref_word, _ in ops:
        if op == "D":
            missing.setdefault(flat[j][1] if j < len(flat) else len(toks), []).append(ref_word)
            continue
        if op != "=":
            bad.add(flat[j][1])
        j += 1
    out, changes = [], len(bad) + sum(len(v) for v in missing.values())
    for i, (tok, _) in enumerate(toks + [("", [])]):
        if i in missing:
            out.append(f'<del title="нет этого слова">{html.escape(" ".join(missing[i]))}</del>')
        if tok:
            out.append(f"<ins>{html.escape(tok)}</ins>" if i in bad else html.escape(tok))
    return " ".join(out), changes


def disputed_html(text: str, others: list[str]) -> str:
    """Base text with words that some of the other models write differently underlined."""
    toks = tokens(text)
    flat = [(w, i) for i, (_, ws) in enumerate(toks) for w in ws]
    count = [0] * len(toks)
    for other in others:
        hit: set[int] = set()
        for k, (op, _, _) in enumerate([o for o in eb.edit_ops([w for w, _ in flat], eb.normalize(other)) if o[0] != "I"]):
            if op != "=":
                hit.add(flat[k][1])
        for i in hit:
            count[i] += 1
    return " ".join(f'<span class="dis d{min(c, 3)}" title="иначе у {c} из {len(others)}">{html.escape(t)}</span>' if c else html.escape(t)
                    for (t, _), c in zip(toks, count))


def ref_html(ref: dict) -> str:
    """Reference text with «проверить» markers on doubtful phrases and sources on decided ones."""
    text = ref["text"]
    spans = []
    for kind, items in (("doubt", ref.get("doubt", [])), ("decided", ref.get("decided", []))):
        for item in items:
            start = text.find(item["phrase"])
            if start >= 0:
                spans.append((start, start + len(item["phrase"]), kind, item.get("note") or item.get("source") or ""))
    spans.sort(key=lambda s: (s[0], s[2] != "doubt"))
    out, pos = [], 0
    for start, end, kind, note in spans:
        if start < pos:
            continue
        out.append(html.escape(text[pos:start]))
        inner = html.escape(text[start:end])
        if kind == "doubt":
            out.append(f'<mark class="check" title="{html.escape(note)}">{inner}<span class="badge">проверить</span></mark>')
        else:
            out.append(f'<span class="decided" title="решено: {html.escape(note)}">{inner}</span>')
        pos = end
    out.append(html.escape(text[pos:]))
    return "".join(out)


def score(pairs: list[tuple[str, str, str]]) -> dict:
    """WER, CER and English-term scores (eval_benchmark.Scores) over (reference, hypothesis, language)."""
    s = eb.Scores()
    for ref, hyp, lang in pairs:
        s.add(ref, hyp, terms=lang != "en")
    plain = s.wer.total - s.term_wer.total  # words in Cyrillic (or any non-Latin script)
    return {"wer": s.wer.rate(), "cer": s.cer.rate(), "term_wer": s.term_wer.rate(), "term_cer": s.term_cer.rate(),
            "plain_wer": (s.wer.errors - s.term_wer.errors) / plain if plain else None,
            "words": s.wer.total, "terms": s.term_wer.total, "recordings": len(pairs)}


# ------------------------------------------------------------------ install approved drafts

def install_refs(which: str, drafts: Path, source: Path, target: Path, dry: bool) -> int:
    ids = sorted(p.name[: -len(".ref.txt")] for p in drafts.glob("*.ref.txt"))
    if which == "clear":
        def doubtful(i: str) -> bool:
            notes = drafts / f"{i}.notes.json"
            return notes.exists() and bool(json.loads(notes.read_text(encoding="utf-8")).get("doubt"))
        ids = [i for i in ids if not doubtful(i)]
    elif which != "all":
        wanted = [i.strip() for i in which.split(",") if i.strip()]
        unknown = [i for i in wanted if i not in ids]
        if unknown:
            raise SystemExit("no draft for: " + ", ".join(unknown))
        ids = wanted
    copied = 0
    for i in ids:
        if (target / f"{i}.ref.txt").exists():
            print(f"{i}: already checked in LocalSTT, left as is")
            continue
        for ext in (".wav", ".json"):
            if not (target / f"{i}{ext}").exists():
                if not (source / f"{i}{ext}").exists():
                    print(f"{i}: {ext} is in neither folder, skipped")
                    break
                print(f"{i}: copy {i}{ext} back")
                if not dry:
                    shutil.copy2(source / f"{i}{ext}", target / f"{i}{ext}")
        else:
            print(f"{i}: reference")
            if not dry:
                text = (drafts / f"{i}.ref.txt").read_text(encoding="utf-8-sig").strip()
                partial = target / f"{i}.ref.txt.partial"
                partial.write_bytes(text.encode("utf-8"))  # as LocalSTT writes it: UTF-8, no BOM, trimmed
                partial.replace(target / f"{i}.ref.txt")
            copied += 1
    print(f"{copied} reference(s) {'would be ' if dry else ''}copied to {target}")
    return 0


# ------------------------------------------------------------------ report

CSS = """
:root{color-scheme:dark;--bg:#0f1115;--card:#171a21;--line:#262b36;--fg:#dfe3ea;--dim:#8c94a3;--acc:#6cb6ff;--ins:#5a3a12;--insfg:#ffd59a;--del:#7a2f3a;--chk:#a3361f}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.55 system-ui,"Segoe UI",Roboto,sans-serif}
main{max-width:1180px;margin:0 auto;padding:24px 20px 80px}h1{font-size:24px;margin:0 0 4px}h2{font-size:18px;margin:32px 0 10px}
.sub{color:var(--dim);margin:0 0 18px}.note{color:var(--dim);font-size:13px}
table{border-collapse:collapse;width:100%;margin:8px 0 4px;font-variant-numeric:tabular-nums}th,td{padding:6px 10px;border-bottom:1px solid var(--line);text-align:right;vertical-align:top}
th:first-child,td:first-child{text-align:left}th{color:var(--dim);font-weight:600;font-size:13px}td small{color:var(--dim)}
.best{color:#8ee69a;font-weight:600}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:12px 14px;margin:12px 0}
.head{display:flex;flex-wrap:wrap;gap:6px 14px;align-items:center;margin-bottom:8px}.head .id{color:var(--dim);font-size:12px}.head .when{font-weight:600}
audio{height:32px;width:300px;max-width:100%}a{color:var(--acc)}
.line{display:grid;grid-template-columns:190px 1fr;gap:10px;padding:5px 0;border-top:1px solid var(--line)}
.line .who{color:var(--dim);font-size:13px}.line .who b{color:var(--fg);font-weight:600;display:block}
.line.ref .txt{color:#fff}.line.base .who b{color:var(--acc)}
ins{background:var(--ins);color:var(--insfg);text-decoration:none;border-radius:3px;padding:0 2px}
del{background:var(--del);color:#ffc7cf;text-decoration:line-through;border-radius:3px;padding:0 2px;font-size:13px}
.dis.d1{text-decoration:underline dotted #b48a4a 2px;text-underline-offset:3px}.dis.d2{text-decoration:underline #d99a3a 2px;text-underline-offset:3px}.dis.d3{text-decoration:underline #ff8a3a 3px;text-underline-offset:3px}
mark.check{background:#3d1b14;color:#ffd0c4;border-radius:3px;padding:0 2px;outline:1px solid var(--chk)}
.badge{display:inline-block;margin-left:4px;padding:0 6px;border-radius:9px;background:var(--chk);color:#fff;font-size:11px;vertical-align:1px}
.decided{text-decoration:underline dotted #4f7fb0;text-underline-offset:3px}
.pill{display:inline-block;padding:1px 8px;border-radius:9px;background:#232a36;color:var(--dim);font-size:12px}.pill.warn{background:#4a2117;color:#ffb8a6}
.err{color:#ff8f8f}.controls{position:sticky;top:0;background:var(--bg);padding:8px 0;z-index:2;border-bottom:1px solid var(--line)}
.controls label{margin-right:16px;color:var(--dim);font-size:14px}.hidden{display:none}
.queue li{margin:6px 0}.queue .ph{color:#ffd0c4}
"""

JS = """
const only=document.getElementById('only-check');
function apply(){document.querySelectorAll('.card.rec').forEach(c=>c.classList.toggle('hidden', only.checked && !c.dataset.check));}
only&&only.addEventListener('change',apply);
"""


def build_report(recordings, models, refs, out: Path, base_name: str) -> dict:
    names = [WHISPER] + [m["name"] for m in models]
    texts = {r["id"]: {WHISPER: r["info"].get("text", "")} for r in recordings}
    errors = {r["id"]: {} for r in recordings}
    seconds = {n: 0.0 for n in names}
    for r in recordings:
        seconds[WHISPER] += float(r["info"].get("processing_time") or 0)
        for m in models:
            row = m["rows"].get(r["id"])
            if row is None:
                errors[r["id"]][m["name"]] = "нет результата"
                texts[r["id"]][m["name"]] = ""
                continue
            texts[r["id"]][m["name"]] = row.get("text", "") or ""
            if row.get("error"):
                errors[r["id"]][m["name"]] = row["error"]
            seconds[m["name"]] += float(row.get("seconds") or 0)
    audio = sum(r["duration"] for r in recordings)
    w_info = recordings[0]["info"] if recordings else {}
    about = {WHISPER: f"текст, который LocalSTT напечатал тогда: Whisper {w_info.get('model', '?')}, beam {w_info.get('beam_size', '?')}, "
                      f"{w_info.get('compute_type', '?')}, CTranslate2 на GPU, с подсказкой из словаря"}
    about.update({m["name"]: m["about"] for m in models})

    # agreement between every pair
    pair = {}
    for a in names:
        for b in names:
            if a < b:
                same = total = 0
                for r in recordings:
                    s, t = agreement(texts[r["id"]][a], texts[r["id"]][b])
                    same, total = same + s, total + t
                pair[(a, b)] = pair[(b, a)] = 2 * same / total if total else None
    vs_whisper = {n: score([(texts[r["id"]][WHISPER], texts[r["id"]][n], r["language"]) for r in recordings]) for n in names if n != WHISPER}

    # scores against references
    with_ref = [r for r in recordings if r["id"] in refs]
    clear = [r for r in with_ref if not refs[r["id"]]["doubt"]]
    doubtful = [r for r in with_ref if refs[r["id"]]["doubt"]]
    drafts = sum(refs[r["id"]]["kind"] == "draft" for r in with_ref)
    scores = {}
    for n in names:
        scores[n] = {"all": score([(refs[r["id"]]["text"], texts[r["id"]][n], r["language"]) for r in with_ref]) if with_ref else None,
                     "clear": score([(refs[r["id"]]["text"], texts[r["id"]][n], r["language"]) for r in clear]) if clear else None}

    # ---------------- html
    h = ['<!DOCTYPE html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">',
         f"<title>Сравнение моделей распознавания: {len(recordings)} записей</title><style>{CSS}</style></head><body><main>"]
    h.append("<h1>Сравнение моделей распознавания на ваших диктовках</h1>")
    span = ""
    if recordings:
        ts = sorted(r["info"].get("ts", "") for r in recordings)
        span = f"{fmt_ts(ts[0])} — {fmt_ts(ts[-1])}, "
    h.append(f'<p class="sub">{len(recordings)} записей, {span}{num(audio / 60, 1)} мин речи. Создано {time.strftime("%d.%m.%Y %H:%M")}. '
             "Слова сравниваются без учёта регистра, знаков препинания и ё, как в eval_benchmark.py.</p>")

    # speed
    h.append("<h2>Скорость</h2><table><tr><th>Модель</th><th style='text-align:left'>Где работает</th><th>Обработка, с</th><th>Быстрее реального времени</th><th>Ошибок</th></tr>")
    for n in names:
        shared = next((m.get("shared_time") for m in models if m["name"] == n and m.get("shared_time")), None)
        fails = sum(1 for r in recordings if errors[r["id"]].get(n))
        if shared:
            h.append(f"<tr><td>{html.escape(n)}</td><td class=note style='text-align:left'>{html.escape(about.get(n, ''))}</td><td colspan=2><small>тот же проход, что {html.escape(shared)}</small></td><td>{fails}</td></tr>")
            continue
        sec = seconds[n]
        speed = f"{num(audio / sec, 0)}×" if sec else "—"
        h.append(f"<tr><td>{html.escape(n)}</td><td class=note style='text-align:left'>{html.escape(about.get(n, ''))}</td><td>{num(sec, 2)}</td><td>{speed}</td><td>{fails}</td></tr>")
    h.append(f"</table><p class=note>Время только распознавания, без загрузки модели; {num(audio, 0)} с аудио. У Whisper это processing_time из записи LocalSTT "
             "(в нём есть и фильтр голоса); у остальных то, что адаптер измерил вокруг вызова модели.</p>")

    # accuracy
    if with_ref:
        label = (f"по черновым эталонам, {len(doubtful)} из {len(with_ref)} с пометкой «проверить»" if drafts else
                 f"по эталонам, проверенным в настройках ({len(with_ref)})")
        if drafts and drafts < len(with_ref):
            label += f"; {len(with_ref) - drafts} проверены вами"
        h.append(f"<h2>Точность ({label})</h2>")
        h.append("<table><tr><th>Модель</th><th>WER</th><th>WER без терминов</th><th>CER</th><th>Термины WER</th><th>Термины CER</th>"
                 f"<th>WER без сомнительных<br><small>{len(clear)} записей</small></th><th>Термины WER<br><small>без сомнительных</small></th></tr>")
        best = {k: min((scores[n]["all"][k] for n in names if scores[n]["all"] and scores[n]["all"][k] is not None), default=None) for k in ("wer", "plain_wer", "cer", "term_wer", "term_cer")}
        best_clear = {k: min((scores[n]["clear"][k] for n in names if scores[n]["clear"] and scores[n]["clear"][k] is not None), default=None) for k in ("wer", "term_wer")}

        def cell(value, top):
            return f'<td class="best">{pct(value)}</td>' if value is not None and value == top else f"<td>{pct(value)}</td>"
        for n in names:
            a, c = scores[n]["all"], scores[n]["clear"] or {}
            h.append(f"<tr><td>{html.escape(n)}</td>" + "".join(cell(a[k], best[k]) for k in ("wer", "plain_wer", "cer", "term_wer", "term_cer"))
                     + cell(c.get("wer"), best_clear["wer"]) + cell(c.get("term_wer"), best_clear["term_wer"]) + "</tr>")
        a0 = scores[names[0]]["all"]
        h.append(f"</table><p class=note>{num(a0['words'])} слов, из них {num(a0['terms'])} английских терминов (слова латиницей). "
                 "WER: доля ошибочных слов (замены, пропуски, вставки), CER: то же по буквам; «без терминов» — ошибки только на словах не латиницей. "
                 "Меньше — лучше, лучшее выделено. "
                 + ("Черновые эталоны составлены по согласию моделей и по контексту (ваши отправленные сообщения, глоссарий), не по одному Whisper; "
                    "термины в них латиницей и без русского окончания (сказано «виэсельке» — записано WSL), поэтому модели без латиницы теряют на терминах. "
                    "Где эталон спорный, стоит «проверить»: такие записи не входят в правые столбцы." if drafts else "") + "</p>")
    else:
        h.append("<h2>Точность</h2><p>Эталонов пока нет: WER посчитать нельзя. Отметьте записи в «Настройки → Оценка» "
                 "или положите черновики в папку refs и запустите отчёт ещё раз. Ниже только согласие моделей друг с другом.</p>")

    # agreement
    h.append("<h2>Согласие моделей</h2><p class=note>Доля совпавших слов при выравнивании двух текстов (2 × совпавшие / слова обоих). "
             "Это не точность: две модели могут одинаково ошибаться.</p><table><tr><th></th>"
             + "".join(f"<th>{html.escape(n)}</th>" for n in names) + "</tr>")
    for a in names:
        h.append(f"<tr><td>{html.escape(a)}</td>" + "".join("<td>—</td>" if a == b else f"<td>{pct(pair[(a, b)])}</td>" for b in names) + "</tr>")
    h.append("</table><table><tr><th>Модель</th><th>Расхождение с Whisper (WER, если считать Whisper эталоном)</th><th>в терминах</th></tr>")
    for n in names[1:]:
        h.append(f"<tr><td>{html.escape(n)}</td><td>{pct(vs_whisper[n]['wer'])}</td><td>{pct(vs_whisper[n]['term_wer'])}</td></tr>")
    h.append("</table>")

    # queue of recordings to check
    if doubtful:
        h.append(f"<h2>Сначала послушать ({len(doubtful)})</h2><p class=note>Записи, где модели расходятся и контекст не решил спор. "
                 "Поправьте эталон в «Настройки → Оценка» (или в refs\\&lt;id&gt;.ref.txt) и уберите пометку.</p><ol class=queue>")
        for r in sorted(doubtful, key=lambda r: -len(refs[r["id"]]["doubt"])):
            items = "; ".join(f'<span class=ph>«{html.escape(d["phrase"])}»</span> — {html.escape(d["note"])}' for d in refs[r["id"]]["doubt"])
            h.append(f'<li><a href="#r{r["id"]}">{fmt_ts(r["info"].get("ts", ""))}, {num(r["duration"], 1)} с</a> '
                     f'<audio controls preload="none" src="{file_url(r["wav"])}"></audio><br>{items}</li>')
        h.append("</ol>")

    # per recording
    base_label = "эталоном" if base_name == "ref" else "Whisper"
    h.append(f'<h2>Записи</h2><div class="controls"><label><input type="checkbox" id="only-check"> только с пометкой «проверить»</label>'
             f'<span class=note>Подсвечено то, что отличается от {base_label}; <del>зачёркнуто</del> — слова {base_label}, которых у модели нет. '
             "В строке Whisper подчёркнуты слова, которые другие модели пишут иначе (чем ярче, тем у большего числа моделей).</span></div>")
    rows_json = []
    for r in sorted(recordings, key=lambda r: r["info"].get("ts", "")):
        rid, ref = r["id"], refs.get(r["id"])
        base_text = ref["text"] if base_name == "ref" and ref else texts[rid][WHISPER]
        check = bool(ref and ref["doubt"])
        h.append(f'<section class="card rec" id="r{rid}"{" data-check=1" if check else ""}><div class="head">'
                 f'<span class="when">{fmt_ts(r["info"].get("ts", ""))}</span><span class="pill">{num(r["duration"], 1)} с</span>'
                 f'<audio controls preload="none" src="{file_url(r["wav"])}"></audio><a href="{file_url(r["wav"])}">wav</a>'
                 + ('<span class="pill warn">проверить</span>' if check else "") + f'<span class="id">{rid}</span></div>')
        if ref:
            kind = "эталон, проверен" if ref["kind"] == "checked" else "эталон, черновик"
            h.append(f'<div class="line ref"><div class="who"><b>{kind}</b></div><div class="txt">{ref_html(ref)}</div></div>')
        row = {"id": rid, "ts": r["info"].get("ts"), "duration": r["duration"], "wav": str(r["wav"]),
               "reference": ref["text"] if ref else None, "reference_kind": ref["kind"] if ref else None,
               "doubt": ref["doubt"] if ref else [], "decided": ref["decided"] if ref else [], "models": {}}
        for n in names:
            text = texts[rid][n]
            err = errors[rid].get(n)
            if n == WHISPER and base_name != "ref":
                body = disputed_html(text, [texts[rid][m] for m in names if m != WHISPER])
                cls = "line base"
            else:
                body, _ = diff_html(text, base_text)
                cls = "line"
            extra = ""
            if ref:
                one = score([(ref["text"], text, r["language"])])
                extra = f"WER {pct(one['wer'], 0)}"
            else:
                s, t = agreement(text, texts[rid][WHISPER])
                extra = "" if n == WHISPER else f"совпадает с Whisper на {pct(2 * s / t if t else None, 0)}"
            if err:
                body = f'<span class="err">ошибка: {html.escape(err)}</span> ' + body
            h.append(f'<div class="{cls}"><div class="who"><b>{html.escape(n)}</b>{extra}</div><div class="txt">{body}</div></div>')
            row["models"][n] = {"text": text, **({"error": err} if err else {}),
                                **({"seconds": float(r["info"].get("processing_time") or 0)} if n == WHISPER else
                                   {"seconds": next((float(m["rows"].get(rid, {}).get("seconds") or 0) for m in models if m["name"] == n), 0)})}
            if ref:
                row["models"][n]["wer"] = score([(ref["text"], text, r["language"])])["wer"]
        h.append("</section>")
        rows_json.append(row)
    h.append(f"<script>{JS}</script></main></body></html>")
    (out / "compare.html").write_text("\n".join(h), encoding="utf-8")
    summary = {"created": time.strftime("%Y-%m-%dT%H:%M:%S"), "recordings": len(recordings), "audio_seconds": audio,
               "models": {n: {"about": about.get(n, ""), "processing_seconds": seconds[n], "x_realtime": audio / seconds[n] if seconds[n] else None,
                              "failed": sum(1 for r in recordings if errors[r["id"]].get(n)),
                              "vs_whisper": vs_whisper.get(n), "scores_all": scores[n]["all"], "scores_without_doubt": scores[n]["clear"]} for n in names},
               "agreement": {f"{a} | {b}": v for (a, b), v in pair.items() if a < b},
               "references": {"total": len(with_ref), "drafts": drafts, "with_doubt": len(doubtful)},
               "rows": rows_json}
    (out / "compare.json").write_text(json.dumps(summary, ensure_ascii=False, indent=1), encoding="utf-8")
    return summary


def fmt_ts(ts: str) -> str:
    m = re.match(r"(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d)", ts or "")
    return f"{m[3]}.{m[2]} {m[4]}:{m[5]}" if m else (ts or "")


def file_url(path: Path) -> str:
    try:
        win = eb.windows_path(path.resolve()) if eb.IN_WSL else str(path.resolve())
    except Exception:
        win = str(path.resolve())
    win = win.replace("\\", "/")
    if re.match(r"^[A-Za-z]:/", win):
        return "file:///" + win
    return path.resolve().as_uri()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__.split("\n\n", 1)[1])
    parser.add_argument("--dir", type=Path, help="recordings: <id>.wav + <id>.json (default %%APPDATA%%\\LocalSTT\\eval)")
    parser.add_argument("--out", type=Path, required=True, help="report folder (compare.html, compare.json, outputs/)")
    parser.add_argument("--refs", type=Path, help="draft references <id>.ref.txt [+ <id>.notes.json] (default OUT/refs)")
    parser.add_argument("--run", action="append", default=[], metavar="NAME=COMMAND", help="run a command adapter and save its output")
    parser.add_argument("--about", action="append", default=[], metavar="NAME=TEXT", help="where/how that model runs, for the speed table")
    parser.add_argument("--order", help="comma-separated column order of the models")
    parser.add_argument("--base", choices=["whisper", "ref"], default="whisper", help="what the word diff compares against")
    parser.add_argument("--install-refs", metavar="clear|all|ID,ID", help="copy drafts into LocalSTT's evaluation folder (see above)")
    parser.add_argument("--eval-dir", type=Path, help="with --install-refs: LocalSTT's evaluation folder (default %%APPDATA%%\\LocalSTT\\eval)")
    parser.add_argument("--dry-run", action="store_true", help="with --install-refs: only print what would be copied")
    args = parser.parse_args()

    folder = args.dir or eb.appdata() / "LocalSTT" / "eval"
    drafts = args.refs or args.out / "refs"
    if args.install_refs:
        return install_refs(args.install_refs, drafts, folder, args.eval_dir or eb.appdata() / "LocalSTT" / "eval", args.dry_run)

    recordings = load_recordings(folder)
    if not recordings:
        raise SystemExit(f"No recordings in {folder}")
    about = dict(a.split("=", 1) for a in args.about)
    for spec in args.run:
        name, command = spec.split("=", 1)
        run_model_heads(name.strip(), command, recordings, args.out / "outputs", about.get(name.strip()))
    models = load_outputs(args.out / "outputs", args.order.split(",") if args.order else None)
    for m in models:
        if m["name"] in about and not m.get("shared_time"):
            m["about"] = about[m["name"]]
    refs = load_refs(recordings, drafts if drafts.exists() else None)
    summary = build_report(recordings, models, refs, args.out, args.base)
    print(f"{len(recordings)} recordings, {len(models)} models + Whisper, {summary['references']['total']} references "
          f"({summary['references']['with_doubt']} with doubt) -> {args.out / 'compare.html'}")
    for n, m in summary["models"].items():
        s = m["scores_all"]
        print(f"  {n:28} {num(m['processing_seconds'], 2):>8} s  {('%.0fx' % m['x_realtime']) if m['x_realtime'] else '-':>6}  failed {m['failed']}"
              + (f"  WER {pct(s['wer'])}  terms {pct(s['term_wer'])}" if s else ""))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
