---
name: compare
description: 'Run the same work through two subagents on different models, each in its own worktree and under the same supervision, then give the user a factual verdict and a suggested pick. Manual command: invoke it explicitly with /compare in Claude Code or OpenCode, or through the skill selector in Codex.'
argument-hint: '[issue or brief] [model A] [model B]'
disable-model-invocation: true
---

# Compare

Run one piece of work twice, once per **candidate** (a different model each), supervise both the same way, then write a **verdict** the user picks from. The point is to learn which model suits this kind of work. Terms are in the "Compare" section of `GLOSSARY.md`.

Any size of work is in scope, including a full `/orchestrate`-sized change. Doubling the work is already the expensive part: never add to it. Supervise each candidate by the `/orchestrate` rules (packets, verify, commit per unit), except where this skill says otherwise.

`model-compare` is on PATH after `scripts/install.sh`; otherwise call `bash <this skill dir>/scripts/compare.sh` with the same arguments.

## Resuming

If the user says you were running a comparison, or runs `/compare` with no arguments, run `model-compare status` first. One comparison listed: run `model-compare status SLUG` and read its `brief.md` (the path is `dir` plus `brief.md`), then carry on from the state it shows. Several: ask which. None, and no work given: ask for the work and the two models. A native candidate whose agent is gone is **interrupted at unit N**: offer to restart it from unit N+1 on the same branch with a fresh subagent of the same model; that is the user's call, and a restart is logged.

## 1. Candidates

The user names two different models. If either is missing, stop and suggest a pair: the configured worker model (`opencode-delegate config`) against the strongest other model you can confirm is available, with one line on why that pair is informative. Start only on their answer.

- `provider/model` runs on OpenCode through `opencode-delegate`. Check `opencode-delegate policy` first: under `off` an OpenCode candidate cannot run; stop and ask.
- Before a native candidate, run `opencode-delegate route doctor` when the routing hooks are installed; a problem it reports means stop and ask.
- A bare `opus`, `sonnet` or `haiku` runs as a native Claude Code subagent of type `general-purpose` with that model, only where this harness has one. Never `Explore` or `Plan`: they cannot edit.
- A model or provider the current harness cannot run: stop and ask. Never substitute.
- The same model on two runtimes (`sonnet` native and `anthropic/claude-sonnet-...` on OpenCode) is allowed; label it a **harness comparison** in the verdict.

## 2. Brief

Before any candidate starts:

1. Fetch the ticket if one was given and state its title.
2. Write any failing repro test or shared scaffolding yourself and commit it on the current branch. Both candidates start from that commit.
3. Run `model-compare init SLUG MODEL_A MODEL_B --base <that commit>`. It refuses a reused slug, two identical models and a branch-name clash; it creates both worktrees outside the checkout and prints their paths and the brief path.
4. Bootstrap both worktrees identically (dependency install, codegen) and note the commands.
5. Write `brief.md` once, never edit it afterwards:
   - the work, as the user gave it;
   - the **acceptance criteria**, frozen now;
   - the plan: one packet per committable unit, written from the base commit, naming base paths, line ranges and interfaces only;
   - the bootstrap commands;
   - the **gate**: the touched module's tests, lint and typecheck.

Default to one shared plan. Let each candidate plan the work itself only when the user explicitly asks for it; never choose that on your own.

## 3. Supervise

Run both at once. Never block on one: OpenCode candidates through `opencode-delegate start` and `wait --any`, native candidates as background subagents. Handle whichever reports first. Inside a chat hosted by OpenCode (OpenChamber, TUI, web), an OpenCode candidate's Task is linked: start it with `start`, never loop on `wait --any`, and act on each candidate's `background-result` message as it arrives, resolving the Session id it carries to the Task (`opencode-delegate status SESSION_ID`). Native candidates and other hosts keep the flow above. A native unit gets a fresh subagent; a correction goes to the same one by message.

- **Same packets.** Each unit's packet text comes from the brief, plus the absolute worktree path and the worker rules below, identical for both. Anything you tell only one candidate is a **correction** and counts against its budget.
- **Corrections** come from that candidate's own failure, never from what the other one did. Budget: 2 per unit. Past it, the candidate is **blocked at unit N** and stops; the other continues. Never take over a candidate's unit.
- **Native routing.** With the routing hooks installed, a native call (each unit and each correction) is denied first. Make the call with its final prompt, already set to run in the background, since the hook replays the first submission as it was. Run the record command the denial prints, keeping its proposal and skill revision, and add `--work-kind implementation --authorization user --requested-provider native`, `--source-excerpt` quoting the user's whole message that named the models (at least 12 characters), and `--assignment compare-SLUG-a-uN` (`b` for the second candidate). Then repeat the call once, unchanged. Any route other than native marks that candidate **failed**; never run its unit elsewhere.
- **Expired grants.** A recorded grant ends on any new user message, a policy change, compaction, resume, or after 30 minutes. Before the next native call after that, ask: "Continue the native candidate MODEL on comparison SLUG?" and quote the answer as the new excerpt.
- **Same limits.** A native unit gets the same 1800 s wall clock an OpenCode job has. Check its elapsed time each time you poll; past the limit, stop the subagent, log a `timeout`, and count it as a failed attempt.
- **Native isolation.** After each native unit, check that the candidate's HEAD has not moved and that the main checkout is clean. A violation is a failed attempt.
- **Verify and commit** each unit yourself in that candidate's worktree, with trailers `Compare-Unit: N` and `Compare-Candidate: <model>`. Run the gate for one candidate at a time, never both at once.
- **Log** every correction, restart and end state: `model-compare log SLUG CAND EVENT TEXT`.
- **Push nothing** until the user picks.
- **Cancelling** a candidate is the user's call. Suggest it when one is finished and the other is far behind.

A candidate ends **finished**, **blocked** at unit N, **cancelled**, **failed** or **interrupted** at unit N. Units it completed still count.

Worker rules, in every packet:

- Work only in the absolute worktree path given. Never commit, checkout, switch, reset or stash.
- Run only the narrowest check that proves the unit: one test file or test name, plus typecheck or lint for the touched package. Nothing over about 60 s.
- Touch only the listed files; if more are needed, stop and report blocked.
- Report tersely: files changed, commands run, exit codes, open questions.

## 4. Verdict

When both candidates have ended, write the verdict, in chat and later in the PR body. Keep raw evidence in the comparison's `evidence/` directory.

Per candidate: end state, units accepted out of the total, the gate result, corrections used, worker time (from the Task attempt timestamps or the subagent's reported duration, never commit times), wall time from launch to end state, cost and tokens (n/a when the runtime does not report them), diff size and files touched, notes against each acceptance criterion. State a cancelled or interrupted candidate at the top. Then the suggested pick, with the facts it rests on.

End with exactly one line: "For this kind of task, X is a better subagent than Y, because Z." Say it rests on one comparison.

The user picks. Then:

1. Push only the picked branch, with `git push -u origin BRANCH` so the cleanup commands can find its remote, and open the PR from it.
2. Print `model-compare cleanup-cmds SLUG CAND` for the other candidate, and `model-compare cleanup-cmds SLUG CAND --picked` for the picked one to run after its PR merges. Give its output to the user as printed. Never run those commands yourself.
