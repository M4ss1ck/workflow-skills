# AGENTS.md

Guidance for AI agents working in this repository. This is the single source of truth; `CLAUDE.md` just points here.

## What this repo is

A collection of agent skills. Each skill is a directory under `skills/` containing a `SKILL.md` (and any supporting files the skill references). The repo is meant to stay portable across skills-compatible agents: Claude Code, Codex, Gemini CLI, OpenCode, Antigravity, and similar tools.

The repo also includes tool-specific distribution metadata:

- Claude Code plugin and marketplace metadata under `.claude-plugin/`.
- Codex plugin metadata under `.codex-plugin/`.
- Repo-scoped Codex marketplace metadata under `.agents/plugins/`.

## Anatomy of a skill

Every skill lives at `skills/<name>/SKILL.md` and starts with YAML frontmatter:

- `name` — kebab-case, must match the directory name.
- `description` — one line stating what it does and, critically, the concrete triggers ("Use when: ...") that should activate it. The agent decides whether to load a skill from this field alone, so make the triggers specific.
- `argument-hint` — optional; describe any arguments.

The body holds the instructions the agent follows when the skill is active. Keep it focused: when to use it, the procedure, and the exact output rules.

## Conventions

- One skill = one clear purpose. If a skill tries to do two things, split it.
- The directory name and frontmatter `name` must match.
- Keep skills self-contained: reference supporting files by relative path inside the skill directory.
- Match the tone and structure of existing skills; use `templates/skill-template.md` as the starting point.
- `opencode-subagent` uses a Task/Attempt/Event layout (`subagents/task_<id>/` with `task.json`, `events.jsonl`, `attempts/attempt_NNN/`, `verifications/`), implemented in `scripts/orchestration.sh` and driven by `scripts/delegate.sh`. Pre-Task job directories (`subagents/<JOB>/` with `status`, `result.txt`, `raw.jsonl`) may still exist in the shared state root: only directories containing `task.json` are Tasks, and pruning touches only `task_*` and `opencode-*` directories.
- `opencode-subagent` exposes explicit operations (`start / run / retry / resume / status / wait / verify / decide / cancel / list / show / attempts / events / logs / recover / archive / policy / config`), `--json`, `--repo`, and a delegation policy, alongside the legacy flag forms (`--model / --cwd / --resume / --timeout / --save-default / --wait / --poll-timeout`). `scripts/install.sh` also puts it on PATH as `opencode-delegate`, which is how `SKILL.md` invokes it.
- Native delegation routing lives in `skills/opencode-subagent/scripts/routing.py`, reached only as `delegate.sh route ...` (dispatched before any Task or worker setup). `hooks/hooks.json` (Claude plugin) and `hooks/codex-hooks.json` (Codex plugin, selected in `.codex-plugin/plugin.json`) must stay identical apart from the root variable, the host argument and the Claude-only events. Both call `route-hook-shim.sh` from the plugin root; the installer registers each host's events from that host's file through an owned copy of the shim, marked `# workflow-skills-routing`. Do not add `version` to `.claude-plugin/plugin.json` or its marketplace entry: a pinned version stops GitHub installs from receiving new commits (a test enforces it). Behavioral evals (`tests/evals/delegation-routing/run.py`) are paid live host sessions: run them only deliberately, and never edit `routing.py` or `SKILL.md` while one runs (the runtime identity and skill revision are part of every decision). Routing state is under `$XDG_STATE_HOME/workflow-skills/routing/`, separate from Task directories. Tool names in `WORK_TOOLS` and the `hooks.json` matcher must stay in sync (a test enforces it). Read-only agent types (`Explore`, `Plan`, `claude-code-guide` always, plus `OPENCODE_SUBAGENT_READONLY_AGENTS` patterns) skip routing; it is a name allowlist, not a sandbox. Follow-ups to them pass only by host-assigned agent id (`recipient_kind: "agent"`), never by name: Claude Code allocates and reuses names, so a remembered name can come to mean a writer. The id is learned from a Claude-only `PostToolUse` hook on `Agent|Task` that registers only calls its own PreToolUse exempted (`readonly_uses`, by `tool_use_id`, with the agent type re-checked). `CLAUDE_ONLY_EVENTS` is the one difference between the two hook files' event sets, and `HOOK_EVENTS` lists each host's events for `route doctor`. A PostToolUse hook must never block: the router, the shim and the no-Python fallback answer only a payload whose `"hook_event_name"` key is `PreToolUse`, matched as the key, never the bare word. Unreadable input is the one exception: it is denied whatever the event, which cannot block a PostToolUse.
- `opencode-subagent` has two roles, one OpenCode agent each: `worker` (`agents/workflow-worker.md`, edits, no network) and `researcher` (`agents/workflow-researcher.md`, read-only bash allowlist, `websearch`/`webfetch`, no edits, no `.env`). `delegate.sh --role` picks one; the Task stores it as `task.json .agent` and `retry`/`resume` reuse it. OpenCode 2.x checks each command of a compound line (`;`, `&&`, `|`) on its own and the last matching rule wins, so the researcher's allowlist starts with `"*": deny`, anchors each allowed command with a trailing space (`"git diff *"`, so `git difftool` stays out), and ends with its denies. `scripts/test-subagent-scripts.sh` replays a must-allow / must-deny corpus against those rules: extend it when you change them. Routing sends research and review to the researcher by default and never routes a review `local`.
- A skill may ship OpenCode agent definitions in `skills/<name>/agents/*.md`. `scripts/install.sh --agent opencode` installs them into `<OpenCode config>/agent/`, where OpenCode config is `OPENCODE_CONFIG_DIR`, else `$XDG_CONFIG_HOME/opencode`, else `~/.config/opencode` (`opencode_config_dir` in the installer is the one authority), and `opencode-subagent/scripts/delegate.sh` re-syncs its own before every launch. OpenCode 2.x refuses an unknown `--agent NAME` (1.x fell back to the unconstrained default agent), so the definition must be on disk before launching.
- OpenCode keeps slash commands in a registry separate from skills. A skill is still the portable core (Claude Code exposes `skills/<name>/SKILL.md` as `/<name>`, and Codex loads the same file), so `scripts/install.sh --agent opencode` also generates `<OpenCode config>/commands/<name>.md` for each skill in its command list (`orchestrate`, `compare`, `frugal`) from `skills/<name>/SKILL.md`: OpenCode frontmatter with `description`, the skill body unchanged, and a marker comment. It is a generated copy, not a symlink, so re-run the installer after editing the skill; it refuses to overwrite a file without the marker. The skill body is the single source, and `scripts/test-install.sh` covers the generated file, the divergent XDG_CONFIG_HOME, and the permission and doctor paths under it. A command skill's body must carry no `$` and no line starting with `!`, since OpenCode expands both. `compare` also ships `scripts/compare.sh`, which the installer links as `model-compare` on PATH (an owned copy in copy mode), the same way as `opencode-delegate`.
- `opencode-subagent` supports OpenCode 2.x only (version-gated in `delegate.sh` preflight). An unlinked Task launches `opencode run --standalone` (no `--dir`: the runner `cd`s into the Task's tree), reads the session back with `opencode session export --standalone`, and falls back to the 2.x JSON stream, which has no `step_finish` after the closing text. A linked Task (`OPENCODE_SUBAGENT_LINK=auto` and an `OPENCODE_SESSION_ID` its host server knows) is created with `session.create` as a child of the calling session, moved into the Task's tree, and run, exported and archived only through the server that hosts the chat (`--server <server_url>`), never `--standalone` and never another server: OpenCode wakes the parent, and shows the child live, only in the server process that hosts the parent, and all servers share one database, so `session.get` alone cannot tell the host apart. The host is the nearest listening ancestor of the delegating shell (`discover_host_server`) or `OPENCODE_SUBAGENT_SERVER`; the suite defaults that variable to a stub URL and stubs `ss` for discovery. The test stub refuses any `--standalone` call on a session it created with a `parentID`, and the suite unsets ambient `OPENCODE_*` variables. Linked Sessions are never archived. Do not reintroduce `opencode db` or `--dir`; the test stub in `scripts/test-subagent-scripts.sh` models the 2.x CLI.

- `context-watch` is a Claude Code hook on `PostToolUse`, `PostToolUseFailure` and `UserPromptSubmit`, plus `PreToolUse` (matcher `Write`), which approves a main-session write to exactly that session's handoff file (outside the project, so Claude Code would otherwise prompt) and is silent for everything else. Every firing returns `systemMessage` for the user plus an `additionalContext` line for the model: WARN says finish the step and stop, URGE says stop now even mid-step, and both demand a handoff prompt pointing at a handoff file under `<state dir>/handoffs/<session-id>.md`, with an inline fallback when the file cannot be written. Do not reintroduce `continue: false`: Claude Code drops every other field of a halting output, so the model could never write the handoff. Each threshold fires once per crossing. Its one core is `skills/context-watch/scripts/context_watch.py`, reached only through `context-watch-shim.sh`, which always exits 0 (exit 2 from this event blocks the user's prompt). `plugins/context-watch/` is a second plugin in the same marketplace that ships the hook and nothing else. Its `scripts` is a symlink to the skill's scripts, which plugin installs copy through (verified on Claude Code 2.1.289). Keep the skill out of `plugins/`, or it loads twice. The installer registers it under the marker `workflow-skills-context-watch`, independent of the routing marker. Context size is the newest non-synthetic, non-sidechain assistant usage row. A newer `compact_boundary` means "just compacted": its `postTokens` counts only the summary, not the system prompt and tools, so it is never reported as the size. Ownership in `merge_hooks` is the trailing `# marker` comment, never a substring: a checkout path can contain either marker.
- `extract-voice` and `my-voice` share one stdlib CLI, `skills/extract-voice/scripts/voice.py` (stats, lint, clean, import-linkedin, holdout, deck validate|render|serve). The installer links it on PATH as `voice-tool` (an owned copy under `XDG_DATA_HOME/workflow-skills/voice-tool` in copy mode, never `.../voice`, which holds user profiles) and generates OpenCode commands for both skills, so their bodies must carry no `$` and no line starting with `!` (a test enforces it). Numbers in a profile come from `voice-tool stats`; `lint` reads the single ```` ```voice-rules ```` JSON block in STYLE.md, merging core, then language, then channel (`banned` accumulates; a narrower `warn` list turns a ban into a warning). `deck serve` binds 127.0.0.1 only and requires its per-run token on every request. Profiles live outside the repo, in the user's data dir.
- The Claude Code **mod** is its own plugin, `plugins/opencode-mod/` (#50): its `hooks/hooks.json` names `./register.js` under `modules`, and the main plugin's `hooks/hooks.json` carries only the settings hooks, so installing both never duplicates a hook. `scripts/install.sh --agent claude` links it to `${CLAUDE_CONFIG_DIR:-~/.claude}/skills/opencode-mod`, which Claude Code loads as `opencode-mod@skills-dir`, live from the checkout (`--copy` copies it with the `.installed-by-workflow-skills` marker; `--no-mod` skips it, `--remove-mod` removes only an owned link or copy, `--doctor` prints a `mod` line); a marketplace install of `opencode-mod@workflow-skills` wins and the installer drops its own link. It registers the subagent types `opencode-worker` and `opencode-researcher` (seen by Claude as `opencode-mod:opencode-worker` and `opencode-mod:opencode-researcher`; `PREFIXES` still maps the old `workflow-skills:` prefix). Engine (`delegatePath`, `RESOLVE_SCRIPT`, resolved once per load, retried after a failure): `<plugin root>/../../skills/opencode-subagent/scripts/delegate.sh` (the same checkout through the link, or `~/.claude/skills/opencode-subagent` for a copy), else `opencode-delegate` on PATH, else exit 127 with `NO_ENGINE`, which names the install fix; with no engine a spawn is refused because the policy read fails. Contract: `agent.spawn` records `{ role, prompt }` by `agentId` in the mod store (and in memory). `turn.step` answers only those agents' requests: the first step runs `delegate.sh start --json --role R --cwd <the agent's cwd from $.agent.list(), its worktree under isolation> --launched-by claude-mod --agent-id ID -- PROMPT`, and each step while the Attempt runs answers with one Bash row, `bash '<engine>' wait TASK --poll-timeout 50 --json`, titled `model · elapsed · last activity`. Once `status --json` says the Attempt is no longer running, the step hands back the final report (status line, report, changed files, Task id, Session id, `recommended_action`, a verify-and-decide reminder). Hand-back (#49): Claude Code delivers a subagent's report only through a `SubagentHandback` tool call (plain closing text is dropped), so both types register `tools: ['Bash', 'SubagentHandback']` and every final or error report is one `SubagentHandback({ message })` tool use, stored as `handback` on the record. A step that still arrives afterwards (a Claude Code without the tool, or a refused call) answers the stored report as text and runs nothing, so a re-prompt cannot loop or start an Attempt; a SendMessage retry clears `handback`. `tool.check` allows exactly that wait command for that agent, `tool.call` allows the wait and, once `handback` is set, `SubagentHandback`, and both refuse every other tool call of a mod agent. Every hook passes anything that is not a mod agent to `next(e)`, including when the store or a process call throws, and ends a mod agent with an `[opencode-ROLE] error ·` report, handed back the same way. `tool.check` carries the tool's arguments under `e.input`; `tool.call` carries them as fields. Lifecycle (#32): an `agent.spawn` with `e.resume` for a mod agent stores the message, and its next step runs `delegate.sh retry TASK --json --reason <first line> -- <message>` on the same Session; while the Attempt still runs the resume is denied with a wait-or-stop reason. A `turn.complete` with `isAborted` runs `cancel TASK --keep-task --json` once. Records live in the store, so a reload continues the same Task. Background runs use the same step protocol. Guards (#33): a new `agent.spawn` of `opencode-worker` with `e.permissionMode === 'plan'` is denied (`opencode-researcher` is allowed), and either type is denied when `delegate.sh config --json --cwd <e.cwd>` reports the effective policy `off` or cannot be read (fail closed). Other agents never trigger the config read. Failures (#34): a delegate.sh exit 127, 2 or a failed or timed-out `$.process.run` ends the turn with an error report (Task id when one exists, `recover`, and for 127 the installer's `--doctor`), never another wait row; a status with exit 124, 4, 130, a `no_report` worker or `liveness.possibly_stalled` (reported as exit 5, nothing cancelled) ends it with the final report plus `Outcome:` and `Next:` lines (`recovery` and `outcomeLines` in `register.js`). Finishing (#35): in auto mode only (`permissionMode` on the step, else the one stored at spawn), the final report goes through one `$.model.complete` call to `haiku` told to copy it, used only when the reply is character-exact; any other reply, a failed call, or a report over `HANDBACK_MAX` (20,000, no call) falls back to the mod's own text, and no other mode calls a model. `/opencode-setup` (`command.register` at `session.start`) reports the mod, the Claude Code version against `MIN_CLAUDE`, `opencode-delegate` on PATH, policy and models (`config --json`) and routing hooks (`route doctor --json`); `setupReport` is pure for tests. The manual check is in `skills/opencode-subagent/references/claude-mod.md`. The routing hook lets a new Agent call of either type through, bare or prefixed with `opencode-mod:` or `workflow-skills:` (`MOD_BARE_TYPES` and `MOD_PREFIXES` in `routing.py`, audited as `allow_mod_agent`) under `explicit` and `auto`, denies them under `off`, and passes follow-ups to them by host-assigned id only, through the read-only id tracking. Its denial for other native calls appends `MOD_HINT` only when the mod is installed (`mod_loaded()`: a skills-dir `opencode-mod/.claude-plugin/plugin.json` or an `opencode-mod@` entry in `plugins/installed_plugins.json`, under `CLAUDE_CONFIG_DIR` or `~/.claude`); without it the plain text stays, frozen by a test.

## Before you finish

Run the linter — CI runs the same check:

```bash
bash scripts/lint-skills.sh
```

It verifies every skill has a `SKILL.md` beginning with frontmatter that defines a non-empty `name` and `description`.

Run the installer tests when changing `scripts/install.sh`:

```bash
bash scripts/test-install.sh
```

Run the linter tests when changing `scripts/lint-skills.sh`:

```bash
bash scripts/test-lint-skills.sh
```

Run the subagent script tests when changing any `skills/*-subagent/scripts/delegate.sh`:

```bash
bash scripts/test-subagent-scripts.sh
```

Run the compare helper tests when changing `skills/compare/scripts/compare.sh`:

```bash
bash scripts/test-compare.sh
```

Run the routing tests when changing `skills/opencode-subagent/scripts/routing.py`, `route-hook-shim.sh`, `hooks/*.json`, the `route` dispatch in `delegate.sh`, or the opencode-subagent `SKILL.md` routing section (deterministic, no model calls, under 2s):

```bash
python3 scripts/test-routing.py
```

Run the mod tests when changing anything under `plugins/opencode-mod/` (deterministic, no OpenCode, model or network: `$.process.run` and the store are stubbed). CI does not install the `claude` CLI, so it cannot run them: run them locally, together with `claude plugin validate .` and `claude plugin validate plugins/opencode-mod`:

```bash
claude plugin test plugins/opencode-mod
```

Run the voice tests when changing anything under `skills/extract-voice/` or `skills/my-voice/` (deterministic, under 1s):

```bash
python3 scripts/test-voice.py
```

`tests/evals/voice/run.py` is the paid behavioral eval (a fictional author, a headless extract, then a blind judge choosing between the real held-back post and the generated one; it passes at a fool rate of 30% or more that also beats a no-profile baseline). Run it only deliberately.

Run the context-watch tests when changing anything under `skills/context-watch/` or `plugins/context-watch/` (deterministic, under 1s):

```bash
python3 scripts/test-context-watch.py
```

`tests/evals/context-watch/run.py` is the paid behavioral eval: live Claude sessions checking that WARN and URGE stop the model with a working handoff prompt, that a user who said "keep going" is not stopped, and that an unwritable handoff path falls back to an inline handoff. Run it only deliberately.

## Planning artifacts

Design docs and implementation plans stay local under `docs/plans/` (git-ignored). Do not commit intermediate planning files; commit finished work.

## Claude Code specifics

This repo is both a Claude Code plugin (`.claude-plugin/plugin.json`) and its own marketplace (`.claude-plugin/marketplace.json`, `"source": "./"`), so it installs from itself:

```
/plugin marketplace add /path/to/workflow-skills
/plugin install workflow-skills@workflow-skills
```

- Invoke a skill with the `Skill` tool; never `Read` a `SKILL.md` to "use" it.
- Skills are read when loaded, not live — after editing one, reload it before relying on the change.

## Codex specifics

Codex reads the plugin manifest at `.codex-plugin/plugin.json`, which points at `./skills/`. It can also discover the repo-scoped marketplace at `.agents/plugins/marketplace.json` when Codex is launched from this repository.

Codex local skill discovery also supports symlinked skills. Use:

```bash
bash scripts/install.sh --agent codex
```

That installs into both `~/.agents/skills` and `~/.codex/skills` for broad compatibility.

## Cross-agent installer

Prefer the `skills` CLI for public cross-agent install instructions:

```bash
npx skills add https://github.com/M4ss1ck/workflow-skills.git --skill '*' --all
```

Keep `scripts/install.sh` as the local development helper for direct symlinks or copies. Use `bash scripts/install.sh --list-agents` to see supported local targets.
