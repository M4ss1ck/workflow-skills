#!/usr/bin/env python3
"""Paid behavioral eval for extract-voice + my-voice. Run it only deliberately.

1. Build a profile for a fictional author (fixture.json) with extract-voice,
   headless, with the skill's user questions answered from the fixture oracle.
2. For each held-back post, write a post on the same topic with the same facts:
   once with my-voice (the profile), once as a plain baseline (no profile).
3. A blind judge sees real training examples plus the real held-back post and
   one generated post, in both orders, and picks which one the author wrote.

fool rate = share of judgments where the judge picked the generated post (chance 50%).
PASS when voice fool rate >= 0.30 and it beats the baseline fool rate.

Usage: python3 tests/evals/voice/run.py [--model M] [--judge-model M] [--keep]
Needs the `claude` CLI. Results are printed and saved under a temp dir.
"""
import argparse
import importlib.util
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
spec = importlib.util.spec_from_file_location("voice", os.path.join(REPO, "skills/extract-voice/scripts/voice.py"))
voice = importlib.util.module_from_spec(spec)
spec.loader.exec_module(voice)


def claude(prompt, model, cwd, tools=None):
    args = ["claude", "-p", prompt, "--model", model, "--plugin-dir", REPO, "--output-format", "text"]
    if tools:
        args += ["--permission-mode", "acceptEdits", "--allowedTools", *tools]
    r = subprocess.run(args, cwd=cwd, capture_output=True, text=True, timeout=1800)
    if r.returncode != 0:
        raise RuntimeError(f"claude failed ({r.returncode}): {r.stderr[-2000:]}")
    return r.stdout


def fenced(text):
    blocks = re.findall(r"```[^\n]*\n(.*?)\n```", text, re.S)
    return (blocks[0] if blocks else text).strip()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="sonnet")
    ap.add_argument("--judge-model", default="sonnet")
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--seed", default="eval")
    a = ap.parse_args()
    if not shutil.which("claude"):
        sys.exit("claude CLI not found")

    with open(os.path.join(HERE, "fixture.json"), encoding="utf-8") as f:
        fx = json.load(f)
    work = tempfile.mkdtemp(prefix="voice-eval-")
    profile = os.path.join(work, "profile")
    samples = os.path.join(work, "samples")
    os.makedirs(samples)
    names = []
    for i, p in enumerate(fx["posts"]):
        name = f"2026-01-{i + 1:02d}-{voice.slugify(p['topic'])}.md"
        names.append(name)
        with open(os.path.join(samples, name), "w", encoding="utf-8") as f:
            f.write(f"---\nchannel: linkedin\nlang: en\nai: false\n---\n{p['text']}\n")
    held = set(os.path.basename(n) for n in voice.pick_holdout(names, a.seed))
    held_posts = [p for n, p in zip(names, fx["posts"]) if n in held]
    train_posts = [p for n, p in zip(names, fx["posts"]) if n not in held]
    for n in held:
        os.remove(os.path.join(samples, n))  # the profile never sees them

    tools = ["Read", "Write", "Edit", "Glob", "Grep", "Bash(python3:*)", "Bash(voice-tool:*)",
             "Bash(git:*)", "Bash(mkdir:*)", "Bash(ls:*)", "Bash(cp:*)"]
    claude(
        f"Run the extract-voice skill non-interactively. Profile directory: {profile}. "
        f"Samples: {samples} (all linkedin, en). No user is present: skip the holdout step "
        f"(samples were already held back), never start the deck server, and wherever the "
        f"skill asks the user, answer from this oracle instead: {fx['oracle']} "
        f"Skip step 7. Write SOUL.md, STYLE.md with its voice-rules block, and examples/.",
        a.model, work, tools)
    if not os.path.exists(os.path.join(profile, "STYLE.md")):
        sys.exit(f"FAIL: no STYLE.md in {profile}")

    gen = {"voice": [], "baseline": []}
    for p in held_posts:
        ask = f"a LinkedIn post about: {p['topic']}. Facts to use: {p['facts']}."
        gen["voice"].append(fenced(claude(
            f"Use the my-voice skill with the profile at {profile} to write {ask} "
            f"No user is present: pick the first opening yourself and do not ask questions.",
            a.model, work, tools)))
        gen["baseline"].append(fenced(claude(f"Write {ask} Reply with the post in one fenced block.",
                                             a.model, work)))

    rng = random.Random(a.seed)
    shots = "\n\n---\n\n".join(p["text"] for p in train_posts[:4])
    results = {}
    for cond, outs in gen.items():
        fooled, total = 0, 0
        for p, g in zip(held_posts, outs):
            for gen_first in (True, False):
                A, B = (g, p["text"]) if gen_first else (p["text"], g)
                reply = claude(
                    "These posts were written by one author:\n\n" + shots +
                    f"\n\nExactly one of the next two posts was written by that same author. "
                    f"The other was written by an AI.\n\nA:\n{A}\n\nB:\n{B}\n\n"
                    "Answer with a single letter: A or B, the one the author wrote.",
                    a.judge_model, work).strip().upper()
                pick = "A" if reply.startswith("A") else "B" if reply.startswith("B") else rng.choice("AB")
                fooled += (pick == "A") == gen_first
                total += 1
        results[cond] = {"fooled": fooled, "total": total, "rate": round(fooled / total, 2)}

    ok = results["voice"]["rate"] >= 0.30 and results["voice"]["rate"] > results["baseline"]["rate"]
    out = {"pass": ok, "results": results, "model": a.model, "judge": a.judge_model,
           "generated": gen, "work": work}
    with open(os.path.join(work, "results.json"), "w", encoding="utf-8") as f:
        json.dump(out, f, indent=2, ensure_ascii=False)
    print(json.dumps({"pass": ok, "results": results, "saved": os.path.join(work, "results.json")}, indent=2))
    if not a.keep and ok:
        shutil.rmtree(profile, ignore_errors=True)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
