# Claude Code mod: OpenCode workers as native subagents

The `opencode-mod` plugin (`plugins/opencode-mod/`, set up by `scripts/install.sh --agent claude` or installed as `opencode-mod@workflow-skills`) registers two subagent types, `opencode-worker` and `opencode-researcher` (shown as `opencode-mod:opencode-worker` and `opencode-mod:opencode-researcher`). Claude starts them with the Agent tool; each one runs an `opencode-delegate` Task, shows its progress as Bash rows, and ends with the Task's report. The code is `plugins/opencode-mod/hooks/register.js`; its tests run with `claude plugin test plugins/opencode-mod`.

## Setup check

Run `/opencode-setup` in a Claude Code session. It prints one line per prerequisite:

- the mod loaded (the command only exists when it did);
- the Claude Code version against the tested minimum (`MIN_CLAUDE` in `register.js`), `OLD` when below;
- `opencode-delegate` on PATH, with the install fix when missing;
- the effective delegation policy and the worker and research models, with where each is set;
- the routing hooks registered in Claude Code settings, and any missing events (`opencode-delegate route doctor` for details).

## Auto mode hand-back

In auto mode only, the final report goes through one call to Haiku told to copy it unchanged, so Claude Code's auto-mode review sees model output. Only a character-exact copy is used. Any other reply, a failed call, or a report over 20,000 characters (no call) falls back to the report the mod says itself; the text the parent receives is the same either way. In every other mode no model is called.

## Manual check

`claude plugin test plugins/opencode-mod` stubs the host. Before a release, check each type (`opencode-worker` and `opencode-researcher`) by hand on each surface: the CLI, the Desktop app's Code tab, and the VS Code extension's chat panel. On each, confirm:

1. **Row**: asking Claude to use the type shows one subagent row named after it.
2. **Progress rows**: while the Attempt runs, Bash rows titled `model · elapsed · last activity` follow each other, never silent for more than about a minute.
3. **Background completion notice**: started in the background, the subagent's completion notice arrives when the Attempt ends.
4. **`SendMessage`**: a follow-up after it finished starts a retry on the same Task and Session; while it still runs, the follow-up is refused with the wait-or-stop reason.
5. **Stop**: stopping the subagent cancels the Attempt and keeps the Task (`opencode-delegate show TASK`).
6. **Report**: the Agent result is the report on the first call, with no "ended without delivering a report" notice and no `SendMessage` needed (the mod hands it back through `SubagentHandback`, #49); it carries the status line, report, changed files, Task id, Session id and recommended action. In auto mode it is unchanged from the other modes.

Record the Claude Code version and surface for each pass; raise `MIN_CLAUDE` only after a full pass on the new version.
