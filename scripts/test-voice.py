#!/usr/bin/env python3
"""Gate tests for skills/extract-voice/scripts/voice.py (stdlib, no network beyond 127.0.0.1)."""
import importlib.util
import io
import json
import os
import shutil
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from contextlib import redirect_stdout

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "skills", "extract-voice", "scripts", "voice.py")
spec = importlib.util.spec_from_file_location("voice", SCRIPT)
voice = importlib.util.module_from_spec(spec)
spec.loader.exec_module(voice)


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def run(argv):
    buf = io.StringIO()
    with redirect_stdout(buf):
        code = voice.main(argv)
    return code, buf.getvalue()


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="voice-test-")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write(self, name, text):
        path = os.path.join(self.tmp, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        return path


class Stats(Base):
    def test_metrics(self):
        m = voice.measure(["ok so. I shipped it — finally!\n\nWhat broke? Nothing.", "honestly, #ai wins 🚀"])
        self.assertEqual(m["samples"], 2)
        self.assertEqual(m["words"], 12)
        self.assertGreater(m["em_dash_per_1k"], 0)
        self.assertGreater(m["emoji_per_1k"], 0)
        self.assertEqual(m["hashtags_per_sample"], 0.5)
        self.assertEqual(m["top_openers"][0][1], 1)
        self.assertGreater(m["lowercase_sentence_start_rate"], 0)

    def test_ellipsis_not_double_counted(self):
        self.assertEqual(voice.count_token("wait… and... then", voice.COUNTED["ellipsis"]), 2)

    def test_filters_and_ai_exclusion(self):
        self.write("c/a.md", "---\nchannel: linkedin\nlang: en\n---\nmine one")
        self.write("c/b.md", "---\nchannel: linkedin\nlang: en\nai: true\n---\nghost written")
        self.write("c/c.md", "---\nchannel: email\nlang: es\n---\nhola equipo")
        self.write("c/d.html", "<p>from <b>html</b></p><script>x()</script>")
        d = os.path.join(self.tmp, "c")
        self.assertEqual([s["text"] for s in voice.load_samples([d], channel="linkedin")], ["mine one"])
        self.assertEqual(len(voice.load_samples([d])), 3)
        self.assertEqual(len(voice.load_samples([d], include_ai=True)), 4)
        self.assertIn("from html", [s["text"] for s in voice.load_samples([d])][2])
        code, out = run(["stats", d, "--json"])
        self.assertEqual(code, 0)
        data = json.loads(out)
        self.assertTrue(data["rough"])
        self.assertEqual(data["by_lang_channel"]["es/email"], 1)

    def test_no_samples(self):
        self.assertEqual(run(["stats", self.tmp])[0], 2)


STYLE = """# Style
```voice-rules
{"banned": ["synergy"], "max_em_dash": 0, "max_sentence_words": 8, "max_hashtags": 1,
 "channels": {"linkedin": {"banned": ["circle back"], "max_hashtags": 3}},
 "languages": {"es": {"banned": ["sinergia"]}}}
```
"""


class Lint(Base):
    def test_rules_merge(self):
        p = self.write("STYLE.md", STYLE)
        r = voice.load_rules(p, channel="linkedin", lang="es")
        self.assertEqual(sorted(r["banned"]), ["circle back", "sinergia", "synergy"])
        self.assertEqual(r["max_hashtags"], 3)
        self.assertEqual(voice.load_rules(p)["max_hashtags"], 1)

    def test_violations(self):
        p = self.write("STYLE.md", STYLE)
        errors, warnings = voice.lint_text(
            "Real synergy here — wow.\nThis sentence is far too long for this author to write.\nLet's delve.",
            voice.load_rules(p))
        joined = " ".join(errors)
        self.assertIn("synergy", joined)
        self.assertIn("em_dash: 1 > 0", joined)
        self.assertIn("sentence over 8", joined)
        self.assertTrue(any("delve" in w for w in warnings))

    def test_channel_warn_downgrades_ban(self):
        style = self.write("STYLE.md", """```voice-rules
{"banned": ["synergy"], "languages": {"es": {"banned": ["creo que"]}},
 "channels": {"email": {"warn": ["Creo que"]}, "linkedin": {"max_words": 9}}}
```
""")
        draft = self.write("d.txt", "Creo que el enlace no funciona.")
        code, out = run(["lint", draft, "--style", style, "--lang", "es", "--channel", "email"])
        self.assertEqual(code, 0)
        self.assertIn("WARN", out)
        self.assertIn("creo que", out.lower())
        self.assertEqual(out.lower().count("creo que"), 1)
        for other in (["--channel", "linkedin"], []):
            self.assertEqual(run(["lint", draft, "--style", style, "--lang", "es"] + other)[0], 1)
        bad = self.write("b.txt", "pure synergy.")
        self.assertEqual(run(["lint", bad, "--style", style, "--channel", "email"])[0], 1)

    def test_channel_ban_beats_language_warn(self):
        style = self.write("STYLE.md", """```voice-rules
{"languages": {"en": {"warn": ["I think"]}}, "channels": {"linkedin": {"banned": ["I think"]}}}
```
""")
        r = voice.load_rules(style, channel="linkedin", lang="en")
        self.assertEqual((r["banned"], r["warn"]), (["I think"], []))
        self.assertEqual(voice.load_rules(style, lang="en")["warn"], ["I think"])

    def test_warn_wins_within_core(self):
        style = self.write("STYLE.md", """```voice-rules
{"banned": ["synergy", "leverage"], "warn": ["Synergy"]}
```
""")
        r = voice.load_rules(style)
        self.assertEqual((r["banned"], r["warn"]), (["leverage"], ["Synergy"]))

    def test_word_boundary(self):
        errors, _ = voice.lint_text("synergyx is fine", {"banned": ["synergy"]})
        self.assertEqual(errors, [])

    def test_cli_exit_codes(self):
        p = self.write("STYLE.md", STYLE)
        good = self.write("good.txt", "short and clean.")
        bad = self.write("bad.txt", "pure synergy.")
        self.assertEqual(run(["lint", good, "--style", p])[0], 0)
        self.assertEqual(run(["lint", bad, "--style", p])[0], 1)
        self.assertEqual(run(["lint", good, "--style", self.write("x.md", "no rules")])[0], 2)


class Clean(Base):
    def test_redactions(self):
        out = voice.clean_text(
            "mail me: ana@example.com, call +34 612 345 678 on 2026-12-17.\n"
            "key sk-abcdefghijklmnop1234 and https://x.io/doc?token=abc123 but https://x.io/blog stays")
        self.assertIn("[email]", out)
        self.assertIn("[phone]", out)
        self.assertIn("2026-12-17", out)
        self.assertIn("[secret]", out)
        self.assertIn("[private-url]", out)
        self.assertIn("https://x.io/blog", out)
        self.assertNotIn("612", out)


class LinkedIn(Base):
    def test_import(self):
        csv_path = self.write("Shares.csv",
                              'Date,ShareLink,ShareCommentary,SharedUrl\n'
                              '2026-01-02 10:00:00,https://l/1,"first line\nsecond, with ""quote""",\n'
                              '2026-02-03 10:00:00,https://l/2,,\n')
        out = os.path.join(self.tmp, "corpus")
        code, msg = run(["import-linkedin", csv_path, "--out", out, "--lang", "en"])
        self.assertEqual(code, 0)
        files = os.listdir(out)
        self.assertEqual(len(files), 1)
        self.assertTrue(files[0].startswith("2026-01-02-001-"))
        with open(os.path.join(out, files[0]), encoding="utf-8") as f:
            meta, body = voice.parse_sample(f.read())
        self.assertEqual(meta["channel"], "linkedin")
        self.assertEqual(meta["lang"], "en")
        self.assertIn('second, with "quote"', body)

    def test_wrong_csv(self):
        self.assertEqual(run(["import-linkedin", self.write("x.csv", "a,b\n1,2\n"), "--out", self.tmp])[0], 2)


class Holdout(Base):
    def test_sizes_and_determinism(self):
        for n, want in ((2, 1), (8, 2), (30, 3)):
            files = [f"s{i}.md" for i in range(n)]
            pick = voice.pick_holdout(files, "seed")
            self.assertEqual(len(pick), want)
            self.assertEqual(pick, voice.pick_holdout(list(reversed(files)), "seed"))

    def test_move(self):
        for i in range(5):
            self.write(f"c/s{i}.md", f"sample {i}")
        code, out = run(["holdout", os.path.join(self.tmp, "c"), "--move", os.path.join(self.tmp, "h")])
        self.assertEqual(code, 0)
        self.assertEqual(len(os.listdir(os.path.join(self.tmp, "h"))), 1)
        self.assertEqual(len(os.listdir(os.path.join(self.tmp, "c"))), 4)


DECK = {"title": "t", "cards": [
    {"id": "c1", "dimension": "opener", "topic": "x", "a": "Hook first. </script><b>", "b": "Context first."},
    {"id": "c2", "a": "one", "b": "two"}]}


class Deck(Base):
    def test_validate(self):
        self.assertEqual(voice.validate_deck(DECK), [])
        bad = {"cards": [{"id": "x", "a": "same", "b": "same"}, {"id": "x", "a": "", "b": "y"}]}
        errs = " ".join(voice.validate_deck(bad))
        self.assertIn("identical", errs)
        self.assertIn("duplicate", errs)
        self.assertIn("missing 'a'", errs)
        self.assertTrue(voice.validate_deck({}))

    def test_render_escapes(self):
        p = self.write("deck.json", json.dumps(DECK))
        code, out = run(["deck", "render", p])
        self.assertEqual(code, 0)
        with open(out.strip(), encoding="utf-8") as f:
            page = f.read()
        self.assertEqual(page.count("</script>"), 1)
        self.assertIn("Context first.", page)
        self.assertIn('"static"', page)

    def test_serve_roundtrip(self):
        answers = os.path.join(self.tmp, "answers.json")
        srv = voice.make_server(DECK, answers, token="tok")
        base = f"http://127.0.0.1:{srv.server_address[1]}"
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            def post(path, body=b""):
                req = urllib.request.Request(base + path, data=body, method="POST",
                                             headers={"Content-Type": "application/json"})
                try:
                    return urllib.request.urlopen(req, timeout=2).status
                except urllib.error.HTTPError as e:
                    return e.code

            self.assertIn(b"Hook first", urllib.request.urlopen(base + "/?t=tok", timeout=2).read())
            self.assertEqual(post("/answer?t=bad", b'{"id":"c1","choice":"a"}'), 403)
            self.assertEqual(post("/answer?t=tok", b'{"id":"zz","choice":"a"}'), 400)
            self.assertEqual(post("/answer?t=tok", b'{"id":"c1","choice":"maybe"}'), 400)
            self.assertEqual(post("/answer?t=tok", b'{"id":"c1","choice":"neither","note":"mine"}'), 204)
            self.assertEqual(load(answers)["answers"]["c1"], {"choice": "neither", "note": "mine"})
            self.assertEqual(post("/finish?t=tok"), 204)
            self.assertTrue(load(answers)["finished"])
            self.assertTrue(srv.finished)
        finally:
            srv.shutdown()
            srv.server_close()


class SkillBodies(unittest.TestCase):
    """OpenCode expands `$` and lines starting with `!` in command bodies."""

    def test_no_opencode_expansions(self):
        for name in ("extract-voice", "my-voice"):
            with open(os.path.join(ROOT, "skills", name, "SKILL.md"), encoding="utf-8") as f:
                body = f.read()
            self.assertNotIn("$", body, name)
            self.assertFalse(any(l.startswith("!") for l in body.splitlines()), name)


if __name__ == "__main__":
    unittest.main(verbosity=1)
