# workflow-skills

A personal collection of agent skills for day-to-day programming workflows. Each skill is a small, self-contained instruction set an AI coding agent loads on demand.

The `skills/` directory is the source of truth and follows the open `SKILL.md` layout used by Claude Code, Codex, Gemini CLI, OpenCode, Antigravity, and similar tools. This repo also includes Claude Code and Codex plugin metadata for agents that prefer plugin installation.

## Skills

| Skill | What it does |
|-------|--------------|
| [report-changes](skills/report-changes/SKILL.md) | Generates a concise, flat-bullet report of the code changes made in a session — for PRs, commit messages, or handoff. |
| [keep-plans-local](skills/keep-plans-local/SKILL.md) | Keeps plans, specs, and working notes as disposable local-only guidance under `docs/plans/`, out of git — overriding skills that would commit them. |
| [follow-plan](skills/follow-plan/SKILL.md) | Executes provided plans exactly, stopping for unresolved decisions instead of improvising or silently deviating. |
| [opencode-subagent](skills/opencode-subagent/SKILL.md) | Delegate bounded, mechanically verifiable implementation work to a constrained OpenCode worker running a cheap model, then verify the result independently. Requires OpenCode 2.x (1.x is no longer supported). |
| [orchestrate](skills/orchestrate/SKILL.md) | `/orchestrate <issue or brief>` runs the whole delegation loop: fetch the ticket, branch, one verified packet per committable unit, commit and push as it lands, then a PR. |
| [compare](skills/compare/SKILL.md) | `/compare <issue or brief> <model A> <model B>` runs the same work through two models, each in its own worktree under the same supervision, then gives a factual verdict and a suggested pick, so you know which model to use for the next `/orchestrate`. |
| [frugal](skills/frugal/SKILL.md) | `/frugal <issue or brief>` works on it solo while saving tokens: read only what is needed, few tool calls, terse text, commit often. |
| [extract-voice](skills/extract-voice/SKILL.md) | `/extract-voice` learns how you write (posts, emails, a LinkedIn export) into a local profile: `SOUL.md` (what you think), `STYLE.md` (how you write, with lintable rules) and real examples. Hypotheses are checked with minimal-pair choices (same idea, one thing changed) in the chat or a local HTML deck, then with a blind holdout test. |
| [my-voice](skills/my-voice/SKILL.md) | `/my-voice <what to write>` drafts posts and messages in that voice without inventing facts, lints the draft with `voice-tool`, and turns your edits into logged corrections. |
| [propose-commit-message](skills/propose-commit-message/SKILL.md) | Proposes a Conventional Commits message for the current work (staged changes if any) without committing. Pairs with report-changes at the end of a task. |
| [context-watch](skills/context-watch/SKILL.md) | Reports how large the current Claude Code session's context is. Its companion hook warns once the context passes 200k and 400k tokens (see [Context watch](#context-watch)). |

## Install

### Cross-agent with the skills CLI (recommended)

Use the `skills` CLI when you want the repo installed into every supported agent it detects:

```bash
npx skills add https://github.com/M4ss1ck/workflow-skills.git --skill '*' --all
```

For local development from a clone:

```bash
npx skills add . --skill '*' --all
```

You can target individual agents:

```bash
npx skills add . -g -a claude-code -a codex -a gemini-cli -a opencode --skill '*'
```

### Claude Code plugin

```
/plugin marketplace add https://github.com/M4ss1ck/workflow-skills.git
/plugin install workflow-skills@workflow-skills
/plugin install context-watch@workflow-skills    # optional: the context-size warning hook alone
/plugin install opencode-mod@workflow-skills     # optional: OpenCode workers as native subagents (needs opencode-delegate on PATH)
```

### Codex plugin

Codex can install this repo as a plugin through the `.codex-plugin/plugin.json` manifest. For local testing, the repo also includes a repo-scoped marketplace at `.agents/plugins/marketplace.json`; restart Codex from this repo and open `/plugins` to browse the `workflow-skills` marketplace.

### Local symlink installer

Clone the repo and run the installer when you want direct symlinks into known agent skill directories. By default it **symlinks** each skill into `~/.claude/skills`, so edits in the repo take effect immediately.

```bash
git clone https://github.com/M4ss1ck/workflow-skills.git
cd workflow-skills
scripts/install.sh                  # ~/.claude/skills (default)
scripts/install.sh --agent codex    # ~/.agents/skills and ~/.codex/skills
scripts/install.sh --agent gemini   # ~/.gemini/skills
scripts/install.sh --agent opencode # OpenCode config dir: skills, agents, /orchestrate, /compare, /frugal, /extract-voice and /my-voice
scripts/install.sh --all            # every known target
scripts/install.sh --copy           # copy instead of symlink
scripts/install.sh --dir PATH       # custom skills directory
scripts/install.sh --list-agents
scripts/install.sh --doctor         # check CLIs, the worker, /orchestrate, /compare, /frugal, the voice commands, model-compare, voice-tool, and routing
scripts/install.sh --no-hooks       # skip every hook (delegation routing and context-watch)
scripts/install.sh --no-context-watch               # skip only the context-watch hook
scripts/install.sh --remove-hooks --agent claude   # remove only the hooks and the opencode-mod plugin it added
scripts/install.sh --remove-context-watch          # remove only the context-watch hook
scripts/install.sh --no-mod                        # skip the opencode-mod Claude Code plugin
scripts/install.sh --remove-mod                    # remove only the opencode-mod plugin it added
```

`--copy` installs one self-contained `opencode-subagent` runtime under `${XDG_DATA_HOME:-~/.local/share}/workflow-skills/`, so the `opencode-delegate` command and the hooks keep working after the clone is moved or deleted. Symlink mode runs the clone directly.

For Claude Code, the same run also sets up the `opencode-mod` plugin (OpenCode workers as the native subagent types `opencode-mod:opencode-worker` and `opencode-mod:opencode-researcher`): it links `plugins/opencode-mod` to `~/.claude/skills/opencode-mod` (under `CLAUDE_CONFIG_DIR` when set), which Claude Code loads on its own from the next session, live from the clone. `--copy` copies it instead. If `opencode-mod@workflow-skills` is installed from the marketplace, the installer leaves the mod to it. `--doctor` reports which one is active.

## Slash commands

The skill is the portable core: Claude Code loads `skills/<name>/SKILL.md` and exposes it as `/<name>`, and Codex loads the same skill and invokes it as `$orchestrate` or through `/skills`. The Claude Code plugin namespaces it as `/workflow-skills:orchestrate`.

OpenCode keeps commands in a registry separate from skills, so `scripts/install.sh --agent opencode` also writes `orchestrate.md`, `compare.md`, `frugal.md`, `extract-voice.md` and `my-voice.md` under OpenCode's config directory (`OPENCODE_CONFIG_DIR`, else `$XDG_CONFIG_HOME/opencode`, else `~/.config/opencode`). Each is generated from its own skill (`skills/orchestrate/SKILL.md`, `skills/compare/SKILL.md`, `skills/frugal/SKILL.md`) with OpenCode frontmatter and the same body, so the body has one source. They are generated copies, not symlinks: re-run the installer after editing a skill. The installer refuses to overwrite a command file it did not generate. Codex custom slash prompts are deprecated and live only under `~/.codex/prompts`, so this repo does not ship one.

## Native delegation routing

`opencode-subagent` ships hooks that make the supervisor go through the delegation policy before it starts or messages a **native** subagent. Without a recorded routing decision, the native call is denied and becomes a proposal. The supervisor records the facts (`opencode-delegate route record`), the router computes the route from them and the policy (`native`, `opencode`, `local`, `clarify`), and only a `native` route lets the next matching call through, once. That call runs the proposal exactly as first submitted. The procedure is in [the routing reference](skills/opencode-subagent/references/routing.md).

| Host | Status | Intercepted calls |
|------|--------|-------------------|
| Claude Code 2.1.270 | Verified live: create denied, continuation denied, allowed control, grant replay | `Agent`, `Task`, `SendMessage` |
| Codex CLI 0.151.0, local hooks | Verified live: create denied, continuation denied, allowed control. Grant replay (`updatedInput`) not yet verified | `collaborationspawn_agent`, `collaborationfollowup_task`, plus documented aliases |
| Codex plugin hooks | Not verified (Codex documents `hooks/hooks.json` for plugins; no live run yet) | same |
| Other hosts, skill-only installs (`--dir`, `npx skills`) | Not enforced | none |

Activation:

- **Local installer:** `scripts/install.sh --agent claude` or `--agent codex` registers the hooks in `~/.claude/settings.json` or `~/.codex/hooks.json` (following a symlinked settings file), using absolute paths for `bash` and `python3`. The hooks run through an owned shim in `${XDG_DATA_HOME:-~/.local/share}/workflow-skills/`: if the entry point breaks (the clone switched to a branch without routing, a moved install), delegation calls are denied and user prompts are not blocked. Unrelated settings and hooks are preserved and reruns replace only these entries. If the workflow-skills plugin is installed, the installer leaves hook registration to the plugin.
- **Plugins:** the Claude Code plugin loads `hooks/hooks.json` (verified live with `--plugin-dir`). The Codex manifest selects `hooks/codex-hooks.json`, which is identical except for `${PLUGIN_ROOT}` and the `codex` host. That path is unverified, and the installer warns when it finds the Codex plugin. Plugin hooks go through the same `route-hook-shim.sh`, from the plugin root, so a broken entry point never blocks a user prompt. If the shim itself is missing (a checkout on a branch from before it existed), the host fails open: the prompt runs and delegation is not routed. The Claude manifest sets no `version`, so Claude Code versions the plugin by commit and `claude plugin update` picks up every push. A plugin does not put `opencode-delegate` on PATH: also run `scripts/install.sh --no-hooks` (or add the command yourself), because the supervisor needs the command to record decisions.
- **Claude Code:** start a new session after installing.
- **Codex:** new or changed hooks are skipped until trusted. Run `/hooks` in Codex and trust the workflow-skills routing entries.
- Check with `opencode-delegate route doctor`: it reports the runtime, whether the PATH command runs the same routing code as the hooks, the policy, and each host's registrations (`not-installed`, `installed-unverified`, or `active-observed` once a hook event from the current runtime has been seen).

Failure behavior. A running hook denies recognized delegation calls when the policy, state or payload is unreadable, and leaves every other tool alone. Hosts still fail open around the hook: Claude Code allows the call if the hook cannot start or times out, and Codex skips untrusted hooks. With `python3` missing, the entry point denies delegation calls. Local work is always possible.

A consumed grant answers the host with `allow` plus the stored input. On Claude Code, `allow` also skips any permission prompt you configured for the `Agent` tool on that one call. On Codex, replaying through `updatedInput` has not been verified live yet. If Codex rejects that response it treats the hook as failed and runs the call with the retry's own arguments, which are still in the same session, worktree and target.

Limits. The router checks that the recorded source words exist and that the record is consistent with the policy; it cannot check that the supervisor classified the work truthfully. For example, recording an OpenCode assignment's work under a new `--assignment` name, or quoting an unrelated later user message as the override, gets past the "OpenCode stays OpenCode" rule. It is a procedure guard, not a security boundary: an agent that can edit its hook or state files, or start another CLI from a shell, can get around it.

## Context watch

Every turn re-reads the whole context, so a long session costs more per turn and recalls less reliably. The `context-watch` hook (Claude Code) reads the session's newest usage row after every tool call (`PostToolUse`, `PostToolUseFailure`) and on every prompt (`UserPromptSubmit`), so a long autonomous turn is caught where it crosses a threshold:

- **WARN, 200k by default:** a notice to you, and a line to the model. Crossed after a tool call, the model finishes the step it is on, stops, and tells you the size. Crossed when you send a message, it handles the message, then tells you the size.
- **URGE, 400k by default:** the same, but the model stops at the next safe point, even mid-step, and says what is left undone. Crossed when you send a message, it raises the size and asks how to proceed before starting the work.
- **Handoff prompt:** every one of those messages ends with a prompt you can paste unmodified into a new session. The model writes a handoff file (goal, what is done, the exact next step, decisions, branch and files, open questions) to `~/.local/state/workflow-skills/context-watch/handoffs/<session-id>.md`, and the prompt is `Read <that path> and continue the work described there.` If it cannot write the file, the prompt carries the whole handoff inline. Continuing in the same session is still your call.
- **When it does not stop:** if you told the model to keep going regardless of context, or the run is `/goal` or `/loop`, it writes the handoff file, gives the prompt, and carries on. Headless `claude -p` runs stop like interactive ones; set `CONTEXT_WATCH_DISABLE=1` for unattended automation.
- **Frequency:** each threshold fires once per crossing. Continuing after the stop is not interrupted again; a compaction, or a drop well below the threshold, re-arms it. Small dips around a threshold do not re-fire it. Prompts nobody typed (`/loop` ticks, background-agent reports) also trigger it.

The hook never hard-stops the turn (`continue: false`): that would end the turn before the model could write the handoff, so a model that ignores the line keeps going. The handoff file is outside your project, where Claude Code would ask before writing, so the hook also approves (`PreToolUse`) a `Write` to exactly that session's handoff file, and nothing else.

Thresholds are absolute because quality tracks absolute tokens, not the share of the window: Anthropic's Opus 4.6 system card shows the same 1M-window model dropping from 93 to 76-78 on MRCR v2 8-needle between the 128k-256k and 524k-1M bands. Claude Code's own warning on a 1M window only appears at about 947k. On a 200k-window model Claude Code auto-compacts at about 167k, before WARN, so those sessions rely on its built-in notice.

Install it as its own plugin (`context-watch@workflow-skills`) or through `scripts/install.sh --agent claude`, which registers it by default under the marker `workflow-skills-context-watch`. The two hooks are independent: either can be installed or removed without the other. Configure it through `CONTEXT_WATCH_WARN`, `CONTEXT_WATCH_URGE` and `CONTEXT_WATCH_DISABLE`, set in the environment (or `settings.json` `env`) or in `~/.config/workflow-skills/context-watch.conf`; the environment wins. Subagent prompts and tool calls are ignored. It is Claude Code only: the skill's `status` command reads Claude Code transcripts. Any failure is silent: the hook runs through a shim that always exits 0, so a broken install never blocks a prompt.

Not on OpenCode yet: the OpenCode 2.x plugin API (`setup(api)`) has no stable prompt or context hooks. Upstream lists them as a future migration step.

## Adding a skill

See [CONTRIBUTING.md](CONTRIBUTING.md). In short: copy [templates/skill-template.md](templates/skill-template.md) into `skills/<name>/SKILL.md`, fill it in, and run `scripts/lint-skills.sh`.

## Layout

```
.claude-plugin/    plugin.json + marketplace.json (install metadata)
.codex-plugin/     Codex plugin manifest
.agents/plugins/   repo-scoped Codex marketplace
skills/            one directory per skill, each with a SKILL.md
                   (optionally scripts/ and agents/ it references)
templates/         skeleton for authoring new skills
hooks/             routing hooks: hooks.json (Claude Code plugin), codex-hooks.json (Codex plugin)
plugins/           standalone plugins: context-watch (its scripts/ links to skills/context-watch/scripts)
scripts/           install.sh, lint-skills.sh, and their tests
tests/routing/     sanitized host payload fixtures for the routing tests
tests/evals/       paid behavioral scenarios (delegation-routing/, context-watch/) and recorded results
.github/workflows/ CI that lints every skill
```

## License

[MIT](LICENSE)
