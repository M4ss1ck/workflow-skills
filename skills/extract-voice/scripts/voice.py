#!/usr/bin/env python3
"""voice-tool: deterministic helpers for the extract-voice and my-voice skills.

Stdlib only. Subcommands:
  stats PATH...            measure a corpus (one file = one sample)
  lint DRAFT --style FILE  check a draft against STYLE.md's voice-rules block
  clean [FILE]             redact emails, phones, secrets, tokenized URLs
  import-linkedin CSV --out DIR   split a LinkedIn Shares.csv export into samples
  holdout DIR [--move DEST]       pick the blind-test samples (20%, 1..3)
  deck validate|render|serve DECK  minimal-pair calibration deck
"""
import argparse
import csv
import hashlib
import html
import json
import os
import re
import secrets
import shutil
import statistics
import sys
import threading
import time
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

SAMPLE_EXTS = (".md", ".txt", ".html", ".htm")
CHOICES = ("a", "b", "neither", "both")

# ---------------------------------------------------------------- samples

HEADER_RE = re.compile(r"\A---\n(.*?)\n---\n?", re.S)


def parse_sample(text):
    """Split an optional `key: value` header from the body."""
    meta = {}
    m = HEADER_RE.match(text)
    if m:
        for line in m.group(1).splitlines():
            if ":" in line:
                k, v = line.split(":", 1)
                meta[k.strip().lower()] = v.strip()
        text = text[m.end():]
    return meta, text


def strip_html(text):
    text = re.sub(r"(?is)<(script|style).*?</\1>", "", text)
    text = re.sub(r"(?i)<br\s*/?>|</p>|</div>|</li>", "\n", text)
    text = re.sub(r"<[^>]+>", "", text)
    return html.unescape(text)


def iter_files(paths):
    for p in paths:
        if os.path.isdir(p):
            for root, dirs, files in os.walk(p):
                dirs.sort()
                for f in sorted(files):
                    if f.lower().endswith(SAMPLE_EXTS):
                        yield os.path.join(root, f)
        else:
            yield p


def load_samples(paths, channel=None, lang=None, include_ai=False):
    out = []
    for path in iter_files(paths):
        with open(path, encoding="utf-8", errors="replace") as f:
            raw = f.read()
        meta, body = parse_sample(raw)
        if path.lower().endswith((".html", ".htm")):
            body = strip_html(body)
        if not include_ai and meta.get("ai", "false").lower() in ("true", "yes", "1"):
            continue
        if channel and meta.get("channel", "") != channel:
            continue
        if lang and meta.get("lang", "") != lang:
            continue
        if body.strip():
            out.append({"path": path, "meta": meta, "text": body.strip()})
    return out

# ---------------------------------------------------------------- metrics

WORD_RE = re.compile(r"[^\W\d_](?:[^\W\d_]|['’-][^\W\d_])*", re.U)
SENT_SPLIT_RE = re.compile(r"(?<=[.!?…])\s+|\n+")
EMOJI_RE = re.compile(
    "[\U0001F300-\U0001FAFF\U0001F1E6-\U0001F1FF☀-➿⭐⭕]")
FIRST_PERSON = {"i", "me", "my", "mine", "i'm", "i’m", "i've", "i'd", "i'll",
                "yo", "mi", "mis", "mío", "mía", "conmigo"}
STOPWORDS = set("""a an and are as at be but by for from has have he her his i if in
into is it its me my not of on or our she so that the their them they this to
us was we were what when which who will with you your de la el en y que los las
un una por con para no se lo es al del su más como pero ya me mi yo""".split())
COUNTED = {"em_dash": "—", "en_dash": "–", "ellipsis": ("…", "..."),
           "exclamation": "!", "question": "?", "semicolon": ";", "colon": ":"}


def read_text(path):
    if path in (None, "-"):
        return sys.stdin.read()
    with open(path, encoding="utf-8") as f:
        return f.read()


def words(text):
    return WORD_RE.findall(text)


def sentences(text):
    return [s.strip() for s in SENT_SPLIT_RE.split(text) if words(s)]


def count_token(text, tok):
    if isinstance(tok, tuple):
        n = text.count(tok[0])
        return n + text.replace(tok[0], "").count(tok[1])
    return text.count(tok)


def per_k(n, total_words):
    return round(1000.0 * n / total_words, 2) if total_words else 0.0


def dist(values):
    if not values:
        return {"mean": 0, "median": 0, "p90": 0, "max": 0}
    s = sorted(values)
    return {"mean": round(statistics.mean(s), 1), "median": statistics.median(s),
            "p90": s[min(len(s) - 1, int(0.9 * len(s)))], "max": s[-1]}


def measure(texts):
    """Metrics for a list of texts (one per sample)."""
    all_text = "\n\n".join(texts)
    ws = words(all_text)
    n_words = len(ws)
    sents = [s for t in texts for s in sentences(t)]
    paras = [p for t in texts for p in re.split(r"\n\s*\n", t) if p.strip()]
    lower = [w.lower() for w in ws]
    content = Counter(w for w in lower if w not in STOPWORDS and len(w) > 2)
    openers = Counter(" ".join(w.lower() for w in words(t)[:3]) for t in texts)
    closers = Counter(sentences(t)[-1][:60] for t in texts if sentences(t))
    lowercase_starts = sum(1 for s in sents if s[0].islower())
    m = {
        "samples": len(texts),
        "words": n_words,
        "words_per_sample": dist([len(words(t)) for t in texts]),
        "sentence_words": dist([len(words(s)) for s in sents]),
        "sentences_per_paragraph": dist([len(sentences(p)) for p in paras]),
        "line_breaks_per_100_words": round(100.0 * all_text.count("\n") / n_words, 2) if n_words else 0,
        "lowercase_sentence_start_rate": round(lowercase_starts / len(sents), 2) if sents else 0,
        "first_person_per_1k": per_k(sum(1 for w in lower if w in FIRST_PERSON), n_words),
        "emoji_per_1k": per_k(len(EMOJI_RE.findall(all_text)), n_words),
        "hashtags_per_sample": round(len(re.findall(r"(?<!\w)#\w+", all_text)) / len(texts), 2) if texts else 0,
        "mentions_per_sample": round(len(re.findall(r"(?<![\w.])@\w+", all_text)) / len(texts), 2) if texts else 0,
        "top_openers": openers.most_common(8),
        "top_closers": closers.most_common(5),
        "top_words": content.most_common(25),
    }
    for name, tok in COUNTED.items():
        m[name + "_per_1k"] = per_k(count_token(all_text, tok), n_words)
    return m


def cmd_stats(args):
    samples = load_samples(args.paths, args.channel, args.lang, args.include_ai)
    if not samples:
        print("no samples found", file=sys.stderr)
        return 2
    m = measure([s["text"] for s in samples])
    groups = Counter((s["meta"].get("lang", "?"), s["meta"].get("channel", "?")) for s in samples)
    m["by_lang_channel"] = {f"{l}/{c}": n for (l, c), n in sorted(groups.items())}
    m["rough"] = m["samples"] < 8 and m["words"] < 2000
    if args.json:
        print(json.dumps(m, ensure_ascii=False, indent=2))
    else:
        for k, v in m.items():
            print(f"{k}: {json.dumps(v, ensure_ascii=False)}")
    return 0

# ---------------------------------------------------------------- lint

RULES_RE = re.compile(r"```voice-rules\s*\n(.*?)\n```", re.S)
AI_TELLS = [
    "delve", "tapestry", "testament to", "in today's fast-paced", "ever-evolving",
    "game-changer", "game changer", "unlock the power", "let's dive in", "dive into",
    "i hope this helps", "let me know if you", "in conclusion", "it's worth noting",
    "navigate the complexities", "rich tapestry", "a journey", "not just", "here's the thing",
    "en el mundo actual", "cabe destacar", "sin lugar a dudas", "en conclusión",
]


def without(phrases, removed):
    gone = {p.lower() for p in removed}
    return [p for p in phrases if p.lower() not in gone]


def load_rules(style_path, channel=None, lang=None):
    """Merge core, then language, then channel. `banned` and `warn` accumulate, and a
    narrower scope moves a phrase from one list to the other (`warn` wins within a scope)."""
    with open(style_path, encoding="utf-8") as f:
        m = RULES_RE.search(f.read())
    if not m:
        raise ValueError(f"{style_path} has no ```voice-rules block")
    data = json.loads(m.group(1))
    core = {k: v for k, v in data.items() if k not in ("languages", "channels")}
    scopes = [core, data.get("languages", {}).get(lang, {}), data.get("channels", {}).get(channel, {})]
    rules, banned, warned = {}, [], []
    for scope in scopes:
        ban, warn = scope.get("banned", []), scope.get("warn", [])
        banned = without(banned + ban, warn)
        warned = without(warned, ban + warn) + warn
        rules.update(scope)
    rules["banned"], rules["warn"] = banned, warned
    return rules


def find_phrase(lines, phrase):
    pat = re.compile(r"(?<!\w)" + re.escape(phrase.lower()) + r"(?!\w)")
    return [i + 1 for i, line in enumerate(lines) if pat.search(line.lower())]


def lint_text(text, rules):
    """Return (errors, warnings): lists of strings."""
    errors, warnings = [], []
    lines = text.splitlines()
    n_words = len(words(text))
    for phrase in rules.get("banned", []):
        hits = find_phrase(lines, phrase)
        if hits:
            errors.append(f"banned phrase {phrase!r} on line(s) {hits}")
    for phrase in rules.get("warn", []):
        hits = find_phrase(lines, phrase)
        if hits:
            warnings.append(f"phrase to justify {phrase!r} on line(s) {hits}")
    if rules.get("check_ai_tells", True):
        for phrase in AI_TELLS:
            hits = find_phrase(lines, phrase)
            if hits:
                warnings.append(f"AI tell {phrase!r} on line(s) {hits}")
    limits = {
        "max_em_dash": count_token(text, COUNTED["em_dash"]),
        "max_exclamation": text.count("!"),
        "max_emoji": len(EMOJI_RE.findall(text)),
        "max_hashtags": len(re.findall(r"(?<!\w)#\w+", text)),
        "max_words": n_words,
    }
    for key, actual in limits.items():
        if key in rules and actual > rules[key]:
            errors.append(f"{key[4:]}: {actual} > {rules[key]}")
    if "min_words" in rules and n_words < rules["min_words"]:
        errors.append(f"words: {n_words} < {rules['min_words']}")
    if "max_sentence_words" in rules:
        for s in sentences(text):
            if len(words(s)) > rules["max_sentence_words"]:
                errors.append(f"sentence over {rules['max_sentence_words']} words: {s[:60]!r}")
    if rules.get("lowercase") is True:
        caps = [s for s in sentences(text) if s[0].isupper()]
        if caps:
            warnings.append(f"{len(caps)} sentence(s) start uppercase; profile writes lowercase")
    return errors, warnings


def cmd_lint(args):
    try:
        rules = load_rules(args.style, args.channel, args.lang)
    except (OSError, ValueError, json.JSONDecodeError) as e:
        print(f"lint: {e}", file=sys.stderr)
        return 2
    text = read_text(args.draft)
    errors, warnings = lint_text(text, rules)
    if args.json:
        print(json.dumps({"errors": errors, "warnings": warnings}, ensure_ascii=False))
    else:
        for e in errors:
            print("ERROR " + e)
        for w in warnings:
            print("WARN  " + w)
        if not errors and not warnings:
            print("ok")
    return 1 if errors else 0

# ---------------------------------------------------------------- clean

REDACTIONS = [
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", re.S), "[key]"),
    (re.compile(r"\b(?:sk|pk|rk)-[A-Za-z0-9_-]{16,}\b"), "[secret]"),
    (re.compile(r"\b(?:ghp|gho|ghs|github_pat|xox[abpr])_?[A-Za-z0-9_-]{16,}\b"), "[secret]"),
    (re.compile(r"\bAKIA[0-9A-Z]{16}\b"), "[secret]"),
    (re.compile(r"https?://\S*[?&](?:token|key|sig|signature|auth|code|access_token)=\S*", re.I), "[private-url]"),
    (re.compile(r"[\w.+-]+@[\w-]+\.[\w.-]+"), "[email]"),
    (re.compile(r"(?<![\w/])\+?\d[\d\s().-]{7,}\d(?![\w/])"), "[phone]"),
]


def _phone(m):
    # Dates (2026-12-17) and years ranges have <= 8 digits; phones have more.
    return "[phone]" if sum(ch.isdigit() for ch in m.group(0)) >= 9 else m.group(0)


def clean_text(text):
    for pat, repl in REDACTIONS:
        text = pat.sub(_phone if repl == "[phone]" else repl, text)
    return text


def cmd_clean(args):
    text = read_text(args.file)
    sys.stdout.write(clean_text(text))
    return 0

# ---------------------------------------------------------------- linkedin

def slugify(text, n=40):
    s = re.sub(r"[^\w]+", "-", text.lower(), flags=re.U).strip("-")
    return s[:n].strip("-") or "post"


def cmd_import_linkedin(args):
    csv.field_size_limit(10_000_000)
    os.makedirs(args.out, exist_ok=True)
    written = 0
    with open(args.csv, encoding="utf-8-sig", newline="") as f:
        reader = csv.DictReader(f)
        col = next((c for c in (reader.fieldnames or []) if c.strip().lower() == "sharecommentary"), None)
        if col is None:
            print("import-linkedin: no ShareCommentary column (is this Shares.csv?)", file=sys.stderr)
            return 2
        date_col = next((c for c in reader.fieldnames if c.strip().lower() == "date"), None)
        for row in reader:
            body = (row.get(col) or "").strip()
            if not body:
                continue
            # The export doubles quotes inside the field on some versions.
            body = body.replace('""', '"')
            date = (row.get(date_col) or "").strip()[:10] if date_col else ""
            written += 1
            name = f"{date or 'undated'}-{written:03d}-{slugify(body)}.md"
            with open(os.path.join(args.out, name), "w", encoding="utf-8") as out:
                out.write(f"---\nchannel: linkedin\nlang: {args.lang}\ndate: {date}\nai: false\n---\n{body}\n")
    print(f"imported {written} post(s) into {args.out}")
    return 0 if written else 1

# ---------------------------------------------------------------- holdout

def pick_holdout(files, seed):
    n = max(1, min(3, round(0.2 * len(files))))
    key = lambda p: hashlib.sha256(f"{seed}:{os.path.basename(p)}".encode()).hexdigest()
    return sorted(sorted(files, key=key)[:n])


def cmd_holdout(args):
    files = list(iter_files([args.dir]))
    if len(files) < 2:
        print("holdout: need at least 2 samples", file=sys.stderr)
        return 2
    chosen = pick_holdout(files, args.seed)
    if args.move:
        os.makedirs(args.move, exist_ok=True)
        chosen = [shutil.move(p, os.path.join(args.move, os.path.basename(p))) for p in chosen]
    print(json.dumps({"holdout": chosen, "remaining": len(files) - len(chosen)}, indent=2))
    return 0

# ---------------------------------------------------------------- deck


def validate_deck(deck):
    errs = []
    if not isinstance(deck, dict) or not isinstance(deck.get("cards"), list) or not deck["cards"]:
        return ["deck needs a non-empty 'cards' list"]
    seen = set()
    for i, c in enumerate(deck["cards"]):
        for k in ("id", "a", "b"):
            if not isinstance(c.get(k), str) or not c[k].strip():
                errs.append(f"card {i}: missing '{k}'")
        if c.get("id") in seen:
            errs.append(f"card {i}: duplicate id {c.get('id')!r}")
        seen.add(c.get("id"))
        if c.get("a") == c.get("b"):
            errs.append(f"card {i}: a and b are identical")
    return errs


def load_deck(path):
    with open(path, encoding="utf-8") as f:
        deck = json.load(f)
    errs = validate_deck(deck)
    if errs:
        raise ValueError("; ".join(errs))
    return deck


def read_answers(path, deck):
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    return {"deck": deck.get("title", ""), "answers": {}, "finished": False}


def write_json_atomic(path, data):
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    os.replace(tmp, path)


PAGE = r"""<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>voice deck</title>
<style>
body{font:16px/1.5 system-ui,sans-serif;max-width:860px;margin:2rem auto;padding:0 1rem;color:#222;background:#fafafa}
.meta{color:#777;font-size:.85rem}.pair{display:grid;grid-template-columns:1fr 1fr;gap:1rem;margin:1rem 0}
@media(max-width:640px){.pair{grid-template-columns:1fr}}
.opt{white-space:pre-wrap;background:#fff;border:2px solid #ddd;border-radius:8px;padding:1rem;cursor:pointer}
.opt:hover{border-color:#888}.opt b{display:block;color:#999;font-size:.8rem}
.row{display:flex;gap:.5rem;flex-wrap:wrap}button{font:inherit;padding:.4rem .9rem;border-radius:6px;border:1px solid #bbb;background:#fff;cursor:pointer}
textarea{width:100%;box-sizing:border-box;font:inherit;margin:.5rem 0}#done{display:none}pre{white-space:pre-wrap;background:#fff;padding:1rem;border:1px solid #ddd}
</style></head><body>
<h1 id="title"></h1><p class="meta">Pick the version that sounds like you. Keys: A, B, N (neither), S (both fine). Add a note if it helps.</p>
<div id="card"><p class="meta" id="pos"></p><p id="prompt"></p>
<div class="pair"><div class="opt" id="oa" onclick="pick('a')"><b>A</b><span></span></div>
<div class="opt" id="ob" onclick="pick('b')"><b>B</b><span></span></div></div>
<textarea id="note" rows="2" placeholder="optional note, or your own wording"></textarea>
<div class="row"><button onclick="pick('neither')">Neither (N)</button><button onclick="pick('both')">Both fine (S)</button>
<button onclick="go(-1)">Back</button><button onclick="finish()">Finish</button></div></div>
<div id="done"><h2>Done</h2><p id="donemsg"></p><button id="copy" onclick="copy()">Copy answers</button><pre id="out"></pre></div>
<script>
const DECK=__DECK__, MODE=__MODE__, TOKEN=__TOKEN__;
let i=0; const ans={};
document.getElementById('title').textContent=DECK.title||'voice deck';
function show(){if(i>=DECK.cards.length){finish();return}
 const c=DECK.cards[i];document.getElementById('pos').textContent=`${i+1} / ${DECK.cards.length}`+(c.dimension?` · ${c.dimension}`:'')+(c.topic?` · ${c.topic}`:'');
 document.getElementById('prompt').textContent=c.prompt||'';
 document.querySelector('#oa span').textContent=c.a;document.querySelector('#ob span').textContent=c.b;
 document.getElementById('note').value=(ans[c.id]||{}).note||'';}
async function pick(choice){const c=DECK.cards[i];const rec={choice,note:document.getElementById('note').value};ans[c.id]=rec;
 if(MODE==='serve'){await fetch('/answer?t='+TOKEN,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({id:c.id,...rec})})}
 i++;show();}
function go(d){i=Math.max(0,Math.min(DECK.cards.length-1,i+d));show()}
async function finish(){document.getElementById('card').style.display='none';document.getElementById('done').style.display='block';
 const data={deck:DECK.title||'',answers:ans,finished:true};
 if(MODE==='serve'){await fetch('/finish?t='+TOKEN,{method:'POST'});document.getElementById('donemsg').textContent='Saved. You can close this tab and tell the agent you are done.';document.getElementById('copy').style.display='none'}
 else{document.getElementById('donemsg').textContent='Copy the answers and paste them back to the agent.';document.getElementById('out').textContent=JSON.stringify(data,null,2)}}
function copy(){navigator.clipboard.writeText(document.getElementById('out').textContent)}
document.addEventListener('keydown',e=>{if(e.target.tagName==='TEXTAREA')return;const k=e.key.toLowerCase();
 if(k==='a'||k==='b')pick(k);else if(k==='n')pick('neither');else if(k==='s')pick('both')});
show();
</script></body></html>"""


def js_literal(obj):
    # Safe inside <script>: no closing tags, no HTML comment openers.
    return json.dumps(obj, ensure_ascii=False).replace("<", "\\u003c").replace(">", "\\u003e")


def render_page(deck, mode, token=""):
    return (PAGE.replace("__DECK__", js_literal(deck))
                .replace("__MODE__", js_literal(mode))
                .replace("__TOKEN__", js_literal(token)))


def make_server(deck, answers_path, port=0, token=None):
    token = token or secrets.token_urlsafe(16)
    ids = {c["id"] for c in deck["cards"]}
    state = read_answers(answers_path, deck)
    lock = threading.Lock()
    page = render_page(deck, "serve", token).encode()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def _ok_token(self):
            return parse_qs(urlparse(self.path).query).get("t", [""])[0] == token

        def _send(self, code, body=b"", ctype="text/plain"):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            self.server.last_seen = time.time()
            if urlparse(self.path).path == "/" and self._ok_token():
                self._send(200, page, "text/html; charset=utf-8")
            else:
                self._send(404)

        def do_POST(self):
            self.server.last_seen = time.time()
            if not self._ok_token():
                return self._send(403)
            route = urlparse(self.path).path
            length = int(self.headers.get("Content-Length") or 0)
            if length > 100_000:
                return self._send(413)
            body = self.rfile.read(length)
            with lock:
                if route == "/answer":
                    try:
                        rec = json.loads(body)
                    except ValueError:
                        return self._send(400)
                    if rec.get("id") not in ids or rec.get("choice") not in CHOICES:
                        return self._send(400)
                    state["answers"][rec["id"]] = {"choice": rec["choice"], "note": str(rec.get("note", ""))[:2000]}
                    write_json_atomic(answers_path, state)
                    return self._send(204)
                if route == "/finish":
                    state["finished"] = True
                    write_json_atomic(answers_path, state)
                    self.server.finished = True
                    return self._send(204)
            self._send(404)

    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    srv.token, srv.finished, srv.last_seen = token, False, time.time()
    return srv


def cmd_deck(args):
    try:
        deck = load_deck(args.deck)
    except (OSError, ValueError) as e:
        print(f"deck: {e}", file=sys.stderr)
        return 2
    if args.action == "validate":
        print(f"ok: {len(deck['cards'])} card(s)")
        return 0
    if args.action == "render":
        out = args.out or os.path.splitext(args.deck)[0] + ".html"
        with open(out, "w", encoding="utf-8") as f:
            f.write(render_page(deck, "static"))
        print(out)
        return 0
    answers = args.answers or os.path.join(os.path.dirname(os.path.abspath(args.deck)), "answers.json")
    srv = make_server(deck, answers, args.port)
    url = f"http://127.0.0.1:{srv.server_address[1]}/?t={srv.token}"
    print(f"deck: {url}\nanswers: {answers}", flush=True)
    if not args.no_browser:
        try:
            import webbrowser
            webbrowser.open(url)
        except Exception:
            pass
    srv.timeout = 1
    while not srv.finished and time.time() - srv.last_seen < args.idle:
        srv.handle_request()
    srv.server_close()
    print("finished" if srv.finished else "idle timeout")
    return 0 if srv.finished else 3

# ---------------------------------------------------------------- main


def main(argv=None):
    p = argparse.ArgumentParser(prog="voice-tool", description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("stats", help="measure a corpus")
    s.add_argument("paths", nargs="+")
    s.add_argument("--channel")
    s.add_argument("--lang")
    s.add_argument("--include-ai", action="store_true", help="also count samples marked ai: true")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_stats)

    s = sub.add_parser("lint", help="check a draft against STYLE.md")
    s.add_argument("draft", help="file, or - for stdin")
    s.add_argument("--style", required=True)
    s.add_argument("--channel")
    s.add_argument("--lang")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_lint)

    s = sub.add_parser("clean", help="redact private data")
    s.add_argument("file", nargs="?")
    s.set_defaults(fn=cmd_clean)

    s = sub.add_parser("import-linkedin", help="split a LinkedIn Shares.csv into samples")
    s.add_argument("csv")
    s.add_argument("--out", required=True)
    s.add_argument("--lang", default="unknown")
    s.set_defaults(fn=cmd_import_linkedin)

    s = sub.add_parser("holdout", help="pick blind-test samples")
    s.add_argument("dir")
    s.add_argument("--seed", default="voice")
    s.add_argument("--move", metavar="DEST")
    s.set_defaults(fn=cmd_holdout)

    s = sub.add_parser("deck", help="minimal-pair calibration deck")
    s.add_argument("action", choices=("validate", "render", "serve"))
    s.add_argument("deck")
    s.add_argument("--out")
    s.add_argument("--answers")
    s.add_argument("--port", type=int, default=0)
    s.add_argument("--idle", type=int, default=1800, help="seconds idle before exit")
    s.add_argument("--no-browser", action="store_true")
    s.set_defaults(fn=cmd_deck)

    args = p.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
