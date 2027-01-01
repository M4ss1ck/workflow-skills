#!/usr/bin/env bash
# Validate the local installer against temporary agent homes.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_root="$(mktemp -d)"
# --doctor runs the real CLIs; opencode keeps writing its cache into the fake
# HOME for a moment after exiting, so retry the cleanup once.
trap 'rm -rf "$tmp_root" 2>/dev/null || { sleep 2; rm -rf "$tmp_root"; }' EXIT
# A space in HOME: every generated path and hook command must survive it.
tmp_home="$tmp_root/home dir"
mkdir -p "$tmp_home"
# Never let a developer's XDG dirs leak the runtime or state out of the sandbox.
export XDG_DATA_HOME="$tmp_home/.local/share"
export XDG_CONFIG_HOME="$tmp_home/.config"
export XDG_STATE_HOME="$tmp_home/.local/state"
# Nor the developer's Claude Code config dir: the mod link must land in the sandbox.
unset CLAUDE_CONFIG_DIR

fail() { echo "FAIL  $1" >&2; exit 1; }

assert_skill_installed() {
  local target="$1"
  local skill="$2"

  if [ ! -e "$target/$skill/SKILL.md" ]; then
    echo "FAIL  expected $target/$skill/SKILL.md" >&2
    exit 1
  fi
}

HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent codex >/dev/null
assert_skill_installed "$tmp_home/.agents/skills" report-changes

HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent opencode >/dev/null
assert_skill_installed "$tmp_home/.config/opencode/skills" report-changes

# the opencode target also installs agent definitions shipped by skills,
# otherwise `opencode run --agent NAME` fails (or, on 1.x, falls back to the default agent)
worker="$tmp_home/.config/opencode/agent/workflow-worker.md"
[ -e "$worker" ] || { echo "FAIL  expected $worker" >&2; exit 1; }
grep -q '^name: workflow-worker$' "$worker" \
  || { echo "FAIL  $worker is not the worker agent definition" >&2; exit 1; }

# OpenCode commands are a separate registry from skills, so the opencode target
# must materialize one command per skill from that skill's body, with OpenCode
# frontmatter. Each command gets the same checks.
orchestrate_cmd="$tmp_home/.config/opencode/commands/orchestrate.md"
compare_cmd="$tmp_home/.config/opencode/commands/compare.md"
frugal_cmd="$tmp_home/.config/opencode/commands/frugal.md"
for name in orchestrate compare frugal extract-voice my-voice; do
  cmd="$tmp_home/.config/opencode/commands/$name.md"
  [ -f "$cmd" ] || { echo "FAIL  expected $cmd" >&2; exit 1; }
  grep -q '^description: .' "$cmd" \
    || { echo "FAIL  $cmd has no description" >&2; exit 1; }
  # the generated frontmatter is YAML: one description line and two delimiters,
  # with the description kept as the quoted scalar the skill declares
  [ "$(sed -n '1p' "$cmd")" = "---" ] \
    || { echo "FAIL  $cmd does not start with frontmatter" >&2; exit 1; }
  [ "$(sed -n '4p' "$cmd")" = "---" ] \
    || { echo "FAIL  $cmd frontmatter is not three lines" >&2; exit 1; }
  sed -n '3p' "$cmd" | grep -q "^description: '.*'$" \
    || { echo "FAIL  $cmd description is not a quoted scalar" >&2; exit 1; }
  [ "$(grep -c '^description:' "$cmd")" -eq 1 ] \
    || { echo "FAIL  $cmd has more than one description" >&2; exit 1; }
  # a conditional real parse: the shell checks prove shape, not YAML semantics
  if python3 -c 'import yaml' >/dev/null 2>&1; then
    python3 - "$cmd" <<'PY'
import sys, yaml
text = open(sys.argv[1]).read()
frontmatter = text.split("---", 2)[1]
data = yaml.safe_load(frontmatter)
if set(data) != {"description"}:
    raise SystemExit(f"unexpected frontmatter keys: {sorted(data)}")
PY
  fi
  # OpenCode expands $ and runs !`command` blocks in a command body. The body is
  # copied verbatim from the skill, so guard that it carries no expansion tokens.
  [ "$(grep -o '\$' "$cmd" | wc -l | tr -d ' ')" -eq 0 ] \
    || { echo "FAIL  $cmd has an unexpected dollar expansion" >&2; exit 1; }
  if grep -q '^!' "$cmd"; then
    echo "FAIL  $cmd has a shell block that OpenCode would execute" >&2
    exit 1
  fi
  # the body is generated, not retyped: compare it to the skill's body exactly
  skill_body="$(awk 'NR==1 && $0=="---" { in_fm=1; next } in_fm && $0=="---" { in_fm=0; next } !in_fm' \
    "$repo_root/skills/$name/SKILL.md" | sed '/./,$!d')"
  command_body="$(awk 'NR==1 && $0=="---" { in_fm=1; next } in_fm && $0=="---" { in_fm=0; next } !in_fm' \
    "$cmd" | sed '/./,$!d')"
  [ "$skill_body" = "$command_body" ] \
    || { echo "FAIL  $cmd body drifted from skills/$name/SKILL.md" >&2; exit 1; }
  if grep -q "^name: $name\$" "$cmd"; then
    echo "FAIL  $cmd kept skill-only frontmatter" >&2
    exit 1
  fi
done
# rewriting on rerun keeps one frontmatter block and the marker
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent opencode >/dev/null
for name in orchestrate compare frugal extract-voice my-voice; do
  cmd="$tmp_home/.config/opencode/commands/$name.md"
  [ "$(sed -n '1p' "$cmd")" = "---" ] && [ "$(sed -n '4p' "$cmd")" = "---" ] \
    || { echo "FAIL  $cmd frontmatter duplicated on rerun" >&2; exit 1; }
done

# user-authored commands with our names must survive an install untouched
foreign_home="$tmp_root/foreign home"
mkdir -p "$foreign_home/.config/opencode/commands"
for name in orchestrate compare frugal extract-voice my-voice; do
  printf 'user command\n' >"$foreign_home/.config/opencode/commands/$name.md"
done
out="$(HOME="$foreign_home" XDG_CONFIG_HOME="$foreign_home/.config" XDG_DATA_HOME="$foreign_home/.local/share" XDG_STATE_HOME="$foreign_home/.local/state" \
  "$repo_root/scripts/install.sh" --agent opencode --no-hooks 2>&1)"
for name in orchestrate compare frugal extract-voice my-voice; do
  [ "$(cat "$foreign_home/.config/opencode/commands/$name.md")" = "user command" ] \
    || { echo "FAIL  install overwrote a user-authored $name command" >&2; exit 1; }
  echo "$out" | grep -q "command  $name NOT installed" \
    || { echo "FAIL  install did not announce the foreign $name command" >&2; exit 1; }
done

# OpenCode resolves its global config through XDG_CONFIG_HOME; every path the
# installer writes for it must follow that root, not a hardcoded ~/.config.
xdg_home="$tmp_root/xdg home"
xdg_config="$tmp_root/xdg config"
mkdir -p "$xdg_home"
HOME="$xdg_home" XDG_CONFIG_HOME="$xdg_config" XDG_DATA_HOME="$xdg_home/.local/share" XDG_STATE_HOME="$xdg_home/.local/state" \
  "$repo_root/scripts/install.sh" --agent opencode --no-hooks >/dev/null
[ -f "$xdg_config/opencode/commands/orchestrate.md" ] \
  || { echo "FAIL  OpenCode command ignored XDG_CONFIG_HOME" >&2; exit 1; }
[ -f "$xdg_config/opencode/skills/report-changes/SKILL.md" ] \
  || { echo "FAIL  OpenCode skills ignored XDG_CONFIG_HOME" >&2; exit 1; }
[ -f "$xdg_config/opencode/agent/workflow-worker.md" ] \
  || { echo "FAIL  OpenCode agents ignored XDG_CONFIG_HOME" >&2; exit 1; }
if [ -e "$xdg_home/.config/opencode" ]; then
  echo "FAIL  installer wrote OpenCode files under HOME/.config despite XDG_CONFIG_HOME" >&2
  exit 1
fi

# the permission file and --doctor follow the same root as the rest
HOME="$xdg_home" XDG_CONFIG_HOME="$xdg_config" XDG_DATA_HOME="$xdg_home/.local/share" XDG_STATE_HOME="$xdg_home/.local/state" \
  "$repo_root/scripts/install.sh" --agent opencode --subagent-permissions --no-hooks >/dev/null
[ -f "$xdg_config/opencode/opencode.json" ] \
  || { echo "FAIL  OpenCode permissions ignored XDG_CONFIG_HOME" >&2; exit 1; }
out="$(HOME="$xdg_home" XDG_CONFIG_HOME="$xdg_config" XDG_DATA_HOME="$xdg_home/.local/share" XDG_STATE_HOME="$xdg_home/.local/state" \
  "$repo_root/scripts/install.sh" --doctor)"
echo "$out" | grep -Fq "$xdg_config/opencode/commands/orchestrate.md" \
  || { echo "FAIL  --doctor looked for the command outside XDG_CONFIG_HOME" >&2; exit 1; }

# OPENCODE_CONFIG_DIR wins over XDG_CONFIG_HOME, as OpenCode does
oc_dir="$tmp_root/custom oc"
oc_xdg="$tmp_root/oc xdg"
HOME="$xdg_home" XDG_CONFIG_HOME="$oc_xdg" OPENCODE_CONFIG_DIR="$oc_dir" XDG_DATA_HOME="$xdg_home/.local/share" XDG_STATE_HOME="$xdg_home/.local/state" \
  "$repo_root/scripts/install.sh" --agent opencode --no-hooks >/dev/null
[ -f "$oc_dir/commands/orchestrate.md" ] \
  || { echo "FAIL  OpenCode command ignored OPENCODE_CONFIG_DIR" >&2; exit 1; }
[ -f "$oc_dir/skills/report-changes/SKILL.md" ] \
  || { echo "FAIL  OpenCode skills ignored OPENCODE_CONFIG_DIR" >&2; exit 1; }
if [ -e "$oc_xdg/opencode" ]; then
  echo "FAIL  installer wrote under XDG_CONFIG_HOME despite OPENCODE_CONFIG_DIR" >&2
  exit 1
fi

HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent gemini >/dev/null
assert_skill_installed "$tmp_home/.gemini/skills" report-changes

out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --all 2>&1)"
assert_skill_installed "$tmp_home/.claude/skills" report-changes
assert_skill_installed "$tmp_home/.agents/skills" report-changes
assert_skill_installed "$tmp_home/.codex/skills" report-changes
assert_skill_installed "$tmp_home/.gemini/skills" report-changes
assert_skill_installed "$tmp_home/.gemini/antigravity/skills" report-changes
assert_skill_installed "$tmp_home/.config/opencode/skills" report-changes
# the PATH note is printed once for however many commands were installed
[ "$(printf '%s\n' "$out" | grep -c 'is not on your PATH' || true)" -le 1 ] \
  || { echo "FAIL  the PATH note was printed more than once" >&2; exit 1; }

# the compare skill's PATH command, same shape as opencode-delegate
compare_repo_script="$repo_root/skills/compare/scripts/compare.sh"
compare_bin="$tmp_home/.local/bin/model-compare"
[ -L "$compare_bin" ] || fail "expected $compare_bin"
[ "$(readlink "$compare_bin")" = "$compare_repo_script" ] \
  || fail "model-compare does not point at the checkout: $(readlink "$compare_bin")"
voice_bin="$tmp_home/.local/bin/voice-tool"
[ -L "$voice_bin" ] || fail "expected $voice_bin"
[ "$(readlink "$voice_bin")" = "$repo_root/skills/extract-voice/scripts/voice.py" ] \
  || fail "voice-tool does not point at the checkout: $(readlink "$voice_bin")"
"$voice_bin" deck -h >/dev/null || fail "voice-tool does not run"

HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent codex --copy >/dev/null
if [ -L "$tmp_home/.agents/skills/report-changes" ]; then
  echo "FAIL  --copy created a symlink" >&2
  exit 1
fi

HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent opencode --copy >/dev/null
[ -f "$orchestrate_cmd" ] || { echo "FAIL  --copy removed $orchestrate_cmd" >&2; exit 1; }
[ -f "$compare_cmd" ] || { echo "FAIL  --copy removed $compare_cmd" >&2; exit 1; }
[ -f "$frugal_cmd" ] || { echo "FAIL  --copy removed $frugal_cmd" >&2; exit 1; }
for cmd in "$orchestrate_cmd" "$compare_cmd" "$frugal_cmd"; do
  if [ -L "$cmd" ]; then
    echo "FAIL  --copy turned the generated command into a symlink" >&2
    exit 1
  fi
done

# the PATH entry is installed and actually RUNS from another cwd — asserting the
# symlink exists would miss the script failing to find its own skill directory
delegate_bin="$tmp_home/.local/bin/opencode-delegate"
[ -L "$delegate_bin" ] || { echo "FAIL  expected $delegate_bin" >&2; exit 1; }
out="$(cd / && HOME="$tmp_home" XDG_CONFIG_HOME="$tmp_home/.config" PATH="$tmp_home/.local/bin:$PATH" opencode-delegate policy 2>&1)" \
  || { echo "FAIL  opencode-delegate on PATH does not run: $out" >&2; exit 1; }
echo "$out" | grep -q '^DELEGATION_POLICY:' \
  || { echo "FAIL  opencode-delegate ran but lost its skill dir: $out" >&2; exit 1; }

# repointing an existing link at a different checkout is announced, not silent
ln -sfn /nonexistent/other/checkout/delegate.sh "$delegate_bin"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null)"
echo "$out" | grep -q 'REPOINTED' || { echo "FAIL  repointing was not announced: $out" >&2; exit 1; }

# --subagent-permissions writes claude allow rules, idempotently
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --subagent-permissions </dev/null >/dev/null
grep -q 'opencode-subagent/scripts/delegate.sh' "$tmp_home/.claude/settings.json" \
  || { echo "FAIL  claude settings.json missing delegate allow rule" >&2; exit 1; }
# the bare PATH name matches neither the path rule nor the *delegate.sh* glob,
# so it needs its own rule or every delegation starts prompting again
grep -q 'Bash(opencode-delegate:\*)' "$tmp_home/.claude/settings.json" \
  || { echo "FAIL  claude settings.json missing opencode-delegate allow rule" >&2; exit 1; }
grep -q 'Bash(model-compare:\*)' "$tmp_home/.claude/settings.json" \
  || { echo "FAIL  claude settings.json missing model-compare allow rule" >&2; exit 1; }
grep -q 'Bash(voice-tool:\*)' "$tmp_home/.claude/settings.json" \
  || { echo "FAIL  claude settings.json missing voice-tool allow rule" >&2; exit 1; }
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --subagent-permissions </dev/null >/dev/null
count="$(grep -c 'Bash(bash .*opencode-subagent/scripts/delegate.sh' "$tmp_home/.claude/settings.json")"
if [ "$count" -ne 1 ]; then
  echo "FAIL  claude allow rule duplicated on second run (count=$count)" >&2
  exit 1
fi

# --subagent-permissions enables codex network access, idempotently
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent codex --subagent-permissions </dev/null >/dev/null
grep -q 'network_access = true' "$tmp_home/.codex/config.toml" \
  || { echo "FAIL  codex config.toml missing network_access" >&2; exit 1; }
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent codex --subagent-permissions </dev/null >/dev/null
count="$(grep -c '^\[sandbox_workspace_write\]' "$tmp_home/.codex/config.toml")"
if [ "$count" -ne 1 ]; then
  echo "FAIL  codex sandbox section duplicated (count=$count)" >&2
  exit 1
fi

# --subagent-permissions writes opencode bash permission, idempotently
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent opencode --subagent-permissions </dev/null >/dev/null
grep -q 'delegate.sh' "$tmp_home/.config/opencode/opencode.json" \
  || { echo "FAIL  opencode.json missing delegate.sh permission" >&2; exit 1; }
grep -q 'opencode-delegate' "$tmp_home/.config/opencode/opencode.json" \
  || { echo "FAIL  opencode.json missing opencode-delegate permission" >&2; exit 1; }
grep -q 'model-compare' "$tmp_home/.config/opencode/opencode.json" \
  || { echo "FAIL  opencode.json missing model-compare permission" >&2; exit 1; }

# without the flag and without a TTY, no permissions are written
rm -rf "$tmp_home/.claude/settings.json"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
if grep -q '"permissions"' "$tmp_home/.claude/settings.json" 2>/dev/null; then
  echo "FAIL  permissions written without consent" >&2
  exit 1
fi

# --doctor reports the worker agent install state
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --doctor)"
echo "$out" | grep -q 'worker' || { echo "FAIL  --doctor missing worker agent line" >&2; exit 1; }
echo "$out" | grep -q '^orchestrate ' || { echo "FAIL  --doctor missing orchestrate command line" >&2; exit 1; }
echo "$out" | grep -q '^link ' || { echo "FAIL  --doctor missing link line" >&2; exit 1; }
echo "$out" | grep -q '^compare ' || { echo "FAIL  --doctor missing compare command line" >&2; exit 1; }
echo "$out" | grep -q '^frugal ' || { echo "FAIL  --doctor missing frugal command line" >&2; exit 1; }
echo "$out" | grep -q '^model-compare ' || { echo "FAIL  --doctor missing model-compare line" >&2; exit 1; }
echo "$out" | grep -q '^voice-tool ' || { echo "FAIL  --doctor missing voice-tool line" >&2; exit 1; }

# --doctor reports on the three CLIs and jq
out="$("$repo_root/scripts/install.sh" --doctor)"
for tool in claude codex opencode jq; do
  echo "$out" | grep -q "$tool" || { echo "FAIL  --doctor missing $tool" >&2; exit 1; }
done

# --doctor flags an OpenCode that opencode-subagent cannot drive
old_oc="$tmp_root/old-opencode"
mkdir -p "$old_oc"
printf '#!/bin/sh\necho 1.18.32\n' >"$old_oc/opencode"
chmod +x "$old_oc/opencode"
out="$(PATH="$old_oc:$PATH" HOME="$tmp_home" "$repo_root/scripts/install.sh" --doctor)"
echo "$out" | grep -q 'OpenCode 1.18.32 is not supported' || { echo "FAIL  --doctor did not flag OpenCode 1.x: $out" >&2; exit 1; }

# --doctor reports the subagent model conf
mkdir -p "$tmp_home/.config/workflow-skills"
echo 'OPENCODE_SUBAGENT_MODEL=stub/model' >"$tmp_home/.config/workflow-skills/subagents.conf"
out="$(XDG_CONFIG_HOME="$tmp_home/.config" HOME="$tmp_home" "$repo_root/scripts/install.sh" --doctor)"
echo "$out" | grep -q 'stub/model' || { echo "FAIL  --doctor missing conf contents" >&2; exit 1; }

# ------------------------------------------------- hooks: retired router, shared rules

settings="$tmp_home/.claude/settings.json"
codex_hooks="$tmp_home/.codex/hooks.json"
old_shim="$XDG_DATA_HOME/workflow-skills/route-hook-shim.sh"

marked_commands() {  # FILE MARKER: the hook commands ending in "# MARKER", one per line
  [ -f "$1" ] || return 0
  python3 - "$1" "$2" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
for groups in data.get("hooks", {}).values():
    for group in groups:
        for h in group["hooks"]:
            if h["command"].rstrip().endswith("# " + sys.argv[2]):
                print(h["command"])
PY
}
hook_commands() { marked_commands "$1" workflow-skills-routing; }

# What install.sh registered before the router was removed, next to a user hook.
seed_old_routing() {  # FILE HOST EVENT...
  local file="$1" host="$2"
  shift 2
  mkdir -p "$(dirname "$file")" "$(dirname "$old_shim")"
  # the shim as it shipped: a failing entry point denies every native subagent
  cat >"$old_shim" <<'SHIM'
#!/usr/bin/env bash
payload="$(cat)"
out="$(printf '%s' "$payload" | bash "$1" route hook --host "$2" 2>/dev/null)" && [ -z "$out" ] && exit 0
echo '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"}}'
SHIM
  python3 - "$file" "$old_shim" "$repo_root/skills/opencode-subagent/scripts/delegate.sh" "$host" "$@" <<'PY'
import json, shlex, sys
path, shim, entry, host, *events = sys.argv[1:]
cmd = f"OPENCODE_DELEGATE_PYTHON=/usr/bin/python3 /usr/bin/env bash {shlex.quote(shim)} {shlex.quote(entry)} {host} # workflow-skills-routing"
hooks = {e: [{"hooks": [{"type": "command", "command": cmd, "timeout": 10}]}] for e in events}
hooks.setdefault("PreToolUse", []).append({"matcher": "Bash", "hooks": [{"type": "command", "command": "echo unrelated"}]})
json.dump({"model": "keep-me", "hooks": hooks}, open(path, "w"))
PY
}
seed_claude() { seed_old_routing "$settings" claude UserPromptSubmit SessionStart PreToolUse PostToolUse; }
seed_codex() { seed_old_routing "$codex_hooks" codex UserPromptSubmit SessionStart PreToolUse; }

# before the installer runs again, the old hooks must let native subagents through
rm -rf "$settings" "$XDG_DATA_HOME"
seed_claude
cmd="$(hook_commands "$settings" | head -1)"
for event in PreToolUse UserPromptSubmit; do
  out="$(env -i HOME="$tmp_home" PATH="/usr/bin:/bin" /bin/sh -c "cd / && $cmd" <<<"{\"hook_event_name\":\"$event\",\"tool_name\":\"Agent\"}")" \
    || fail "an old routing hook exited non-zero on $event"
  [ -z "$out" ] || fail "an old routing hook still answers $event: $out"
done

# installing deletes them from both hosts and keeps everything else; the shim
# goes with the last host that used it
seed_codex
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --doctor)"
echo "$out" | grep -q 'settings.json still has the removed routing hooks' \
  || fail "--doctor does not report leftover routing hooks"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null)"
echo "$out" | grep -q 'claude: deleted 4 leftover routing hook entries' || fail "claude routing cleanup not reported: $out"
[ -z "$(hook_commands "$settings")" ] || fail "install left routing entries in the claude settings"
grep -q 'echo unrelated' "$settings" || fail "routing cleanup removed an unrelated hook"
grep -q '"keep-me"' "$settings" || fail "routing cleanup lost an unrelated setting"
[ -e "$old_shim" ] || fail "the routing shim was deleted while codex still uses it"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent codex </dev/null)"
echo "$out" | grep -q 'codex: deleted 3 leftover routing hook entries' || fail "codex routing cleanup not reported: $out"
[ -z "$(hook_commands "$codex_hooks")" ] || fail "install left routing entries in the codex hooks"
grep -q 'echo unrelated' "$codex_hooks" || fail "codex routing cleanup removed an unrelated hook"
[ ! -e "$old_shim" ] || fail "the routing shim outlived its last user"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null)"
! echo "$out" | grep -qi 'routing' || fail "a clean install still talks about routing: $out"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --doctor)"
! echo "$out" | grep -qi 'routing' || fail "--doctor still talks about routing when clean"

# --no-hooks and --remove-hooks delete them too
seed_claude
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --no-hooks </dev/null >/dev/null
[ -z "$(hook_commands "$settings")" ] || fail "--no-hooks kept the removed routing hooks"
seed_claude
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-hooks --agent claude </dev/null >/dev/null
[ -z "$(hook_commands "$settings")" ] || fail "--remove-hooks left routing entries"
grep -q 'echo unrelated' "$settings" || fail "--remove-hooks removed an unrelated hook"

# a codex install with nothing to clean creates no hooks file
rm -f "$codex_hooks"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent codex </dev/null >/dev/null
[ ! -e "$codex_hooks" ] || fail "a codex install wrote a hooks file"

# an unreadable hooks file is reported and left alone; the install still finishes
mkdir -p "$(dirname "$codex_hooks")"
echo '{broken "# workflow-skills-routing"' >"$codex_hooks"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent codex </dev/null 2>&1)" || fail "a broken hooks file aborted the install: $out"
echo "$out" | grep -q 'codex: could not delete the removed routing hooks' || fail "a broken hooks file was not reported: $out"
! echo "$out" | grep -q 'codex: deleted' || fail "a failed cleanup was reported as done: $out"
grep -q '{broken' "$codex_hooks" || fail "a broken hooks file was rewritten"
rm -f "$codex_hooks"

printf '%s' '{broken' >"$settings"
set +e
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-hooks --agent claude </dev/null 2>&1)"
status=$?
set -e
[ "$status" -ne 0 ] && echo "$out" | grep -q 'nothing was removed from it' || fail "--remove-hooks hid a broken settings file (exit $status): $out"
! echo "$out" | grep -q 'hooks    claude: removed' || fail "--remove-hooks claimed success on a broken settings file: $out"
rm -f "$settings"

# an installed plugin from before the removal keeps its own router: say so
plugin_dir="$tmp_root/plugin cache/workflow-skills"
mkdir -p "$tmp_home/.claude/plugins" "$plugin_dir/skills/opencode-subagent/scripts"
printf '{"version": 2, "plugins": {"workflow-skills@market": [{"installPath": "%s"}]}}\n' "$plugin_dir" >"$tmp_home/.claude/plugins/installed_plugins.json"
: >"$plugin_dir/skills/opencode-subagent/scripts/route-hook-shim.sh"
for args in "--agent claude" --doctor; do
  # shellcheck disable=SC2086
  out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" $args </dev/null 2>&1)"
  echo "$out" | grep -q 'claude plugin update workflow-skills@market' || fail "install.sh $args does not report an old router plugin: $out"
done
rm "$plugin_dir/skills/opencode-subagent/scripts/route-hook-shim.sh"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null 2>&1)"
! echo "$out" | grep -q 'still blocks' || fail "an updated plugin is reported as old: $out"
rm -rf "$tmp_home/.claude/plugins"
mkdir -p "$tmp_home/.codex/plugins/cache/x/skills/opencode-subagent/scripts"
printf '[plugins."workflow-skills@local"]\nenabled = true\n' >"$tmp_home/.codex/config.toml"
: >"$tmp_home/.codex/plugins/cache/x/skills/opencode-subagent/scripts/route-hook-shim.sh"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --doctor)"
echo "$out" | grep -q 'update it in Codex' || fail "--doctor does not report an old router plugin in codex: $out"
rm -rf "$tmp_home/.codex/config.toml" "$tmp_home/.codex/plugins"

# no python3: the leftovers are reported, not half-edited
nopy="$tmp_root/nopython"
mkdir -p "$nopy"
for tool in bash sh dirname basename mkdir ln rm cp mv readlink grep sed cat head wc env; do
  src="$(command -v "$tool" || true)"
  [ -n "$src" ] && ln -sf "$src" "$nopy/$tool"
done
seed_codex
out="$(HOME="$tmp_home" PATH="$nopy" "$nopy/bash" "$repo_root/scripts/install.sh" --agent codex </dev/null 2>&1)"
echo "$out" | grep -q 'python3 is required to delete them' || fail "missing python3 not reported: $out"
[ "$(hook_commands "$codex_hooks" | wc -l)" -eq 3 ] || fail "codex hooks changed without python3"
rm -f "$codex_hooks" "$old_shim"

# a symlinked settings.json (dotfiles) is edited through the link, keeping its mode
dotfiles="$tmp_root/dotfiles"
mkdir -p "$dotfiles"
echo '{"model": "linked"}' >"$dotfiles/settings.json"
chmod 640 "$dotfiles/settings.json"
rm -f "$settings"
ln -s "$dotfiles/settings.json" "$settings"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ -L "$settings" ] || fail "symlinked settings.json was replaced by a regular file"
[ "$(marked_commands "$dotfiles/settings.json" workflow-skills-context-watch | wc -l)" -eq 4 ] || fail "hooks not written through the settings symlink"
[ "$(stat -c %a "$dotfiles/settings.json")" = 640 ] || fail "settings.json mode changed: $(stat -c %a "$dotfiles/settings.json")"
rm "$settings"

# copy mode: one owned runtime that survives the checkout disappearing
checkout="$tmp_root/checkout copy"
mkdir -p "$checkout"
cp -R "$repo_root/scripts" "$repo_root/skills" "$repo_root/plugins" "$checkout/"
rm -rf "$XDG_DATA_HOME" "$settings"
HOME="$tmp_home" "$checkout/scripts/install.sh" --agent claude --copy </dev/null >/dev/null
runtime="$XDG_DATA_HOME/workflow-skills/opencode-subagent"
[ -f "$runtime/.installed-by-workflow-skills" ] || fail "copy mode did not install the owned runtime"
[ "$(readlink "$tmp_home/.local/bin/opencode-delegate")" = "$runtime/scripts/delegate.sh" ] \
  || fail "copy-mode PATH command does not point at the runtime: $(readlink "$tmp_home/.local/bin/opencode-delegate")"
compare_runtime="$XDG_DATA_HOME/workflow-skills/compare"
[ -f "$compare_runtime/.installed-by-workflow-skills" ] || fail "copy mode did not mark the owned compare runtime"
[ -f "$compare_runtime/compare.sh" ] || fail "copy mode did not copy compare.sh"
[ "$(readlink "$tmp_home/.local/bin/model-compare")" = "$compare_runtime/compare.sh" ] \
  || fail "copy-mode model-compare does not point at the owned copy: $(readlink "$tmp_home/.local/bin/model-compare")"
rm -rf "$checkout"
out="$(cd / && HOME="$tmp_home" PATH="$tmp_home/.local/bin:$PATH" opencode-delegate policy)" \
  || fail "copy-mode PATH command broke after removing the checkout: $out"
echo "$out" | grep -q '^DELEGATION_POLICY:' || fail "copy-mode PATH command does not answer: $out"

# rerunning copy mode replaces the owned runtime; an unowned directory is never overwritten
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --copy </dev/null >/dev/null
rm -rf "$runtime" "$settings" "$tmp_home/.local/bin/opencode-delegate"
mkdir -p "$runtime" && echo mine >"$runtime/keep.txt"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --copy </dev/null 2>&1)"
echo "$out" | grep -q 'was not installed by workflow-skills' || fail "unowned runtime conflict not reported: $out"
[ -f "$runtime/keep.txt" ] || fail "unowned runtime directory was overwritten"
[ ! -e "$tmp_home/.local/bin/opencode-delegate" ] || fail "PATH command installed despite runtime conflict"
rm -rf "$runtime"

# ---------------------------------------------------------------- context-watch hook

cw_commands() { marked_commands "$1" workflow-skills-context-watch; }

transcript="$tmp_root/session.jsonl"
python3 - "$transcript" <<'PY'
import json, sys
row = {"type": "assistant", "message": {"model": "m", "usage": {"input_tokens": 2, "cache_read_input_tokens": 230000, "cache_creation_input_tokens": 500}}}
open(sys.argv[1], "w").write(json.dumps(row) + "\n")
PY
cw_payload="{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"cw-$RANDOM\",\"transcript_path\":\"$transcript\",\"prompt\":\"hi\"}"
run_cw() {  # the host's way: sh -c, from /, bare PATH; a fresh session id each run
  local payload="${cw_payload/cw-/cw-$RANDOM-}"
  env -i HOME="$tmp_home" PATH="/usr/bin:/bin" XDG_STATE_HOME="$XDG_STATE_HOME" XDG_CONFIG_HOME="$XDG_CONFIG_HOME" \
    /bin/sh -c "cd / && $1" <<<"$payload"
}

# the default claude install registers it once, idempotently
rm -rf "$settings" "$XDG_DATA_HOME" "$tmp_home/.claude/plugins"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" </dev/null)"
echo "$out" | grep -q 'context-watch has Claude stop past 200k' || fail "context-watch install was not announced: $out"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ "$(cw_commands "$settings" | wc -l)" -eq 4 ] || fail "expected 4 context-watch entries after rerun: $(cw_commands "$settings")"
[ "$(cw_commands "$settings" | sort -u | wc -l)" -eq 1 ] || fail "context-watch events run different commands"
for event in UserPromptSubmit PostToolUse PostToolUseFailure PreToolUse; do
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert any('context-watch' in h['command'] for g in d['hooks'][sys.argv[2]] for h in g['hooks'])" "$settings" "$event" \
    || fail "context-watch is not a $event hook"
done
cmd="$(cw_commands "$settings" | head -1)"
echo "$cmd" | grep -q "$repo_root/skills/context-watch/scripts/context_watch.py" || fail "symlink-mode context-watch does not use the checkout: $cmd"
out="$(run_cw "$cmd")"
echo "$out" | grep -q 'past 200k\.' || fail "installed context-watch hook did not warn: $out"

# a checkout without the core never blocks a prompt
gone_cmd="${cmd//$repo_root\/skills\/context-watch/$tmp_root/no-such-checkout}"
[ "$gone_cmd" != "$cmd" ] || fail "could not retarget the context-watch command"
set +e
out="$(run_cw "$gone_cmd")"
status=$?
set -e
[ "$status" -eq 0 ] && [ -z "$out" ] || fail "missing core blocked a prompt (exit $status): $out"

# --remove-context-watch and --remove-hooks both take it
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-context-watch </dev/null >/dev/null
[ -z "$(cw_commands "$settings")" ] || fail "--remove-context-watch left the entry"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-context-watch </dev/null)"
echo "$out" | grep -q 'no context-watch hook to remove' || fail "second --remove-context-watch was not a no-op: $out"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-hooks --agent claude </dev/null >/dev/null
[ -z "$(cw_commands "$settings")" ] || fail "--remove-hooks left owned entries"

# --no-context-watch and --no-hooks both skip it
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --no-context-watch </dev/null)"
echo "$out" | grep -q 'context-watch skipped' || fail "--no-context-watch not reported: $out"
[ -z "$(cw_commands "$settings")" ] || fail "--no-context-watch registered the hook"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --no-hooks </dev/null >/dev/null
[ -z "$(cw_commands "$settings")" ] || fail "--no-hooks registered context-watch"

# an installed context-watch plugin already ships the hook
mkdir -p "$tmp_home/.claude/plugins"
echo '{"version":2,"plugins":{"context-watch@workflow-skills":[{"installPath":"/x"}]}}' >"$tmp_home/.claude/plugins/installed_plugins.json"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null)"
echo "$out" | grep -q 'context-watch plugin is installed' || fail "context-watch plugin not detected: $out"
[ -z "$(cw_commands "$settings")" ] || fail "context-watch duplicated next to its plugin"
rm -rf "$tmp_home/.claude/plugins"

# a plugin installed after a local registration takes over: the local entry goes
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ "$(cw_commands "$settings" | wc -l)" -eq 4 ] || fail "local context-watch not registered"
mkdir -p "$tmp_home/.claude/plugins"
echo '{"version":2,"plugins":{"context-watch@workflow-skills":[{"installPath":"/x"}]}}' >"$tmp_home/.claude/plugins/installed_plugins.json"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ -z "$(cw_commands "$settings")" ] || fail "local context-watch kept running next to its plugin"
rm -rf "$tmp_home/.claude/plugins"

# ownership is the trailing marker comment, never a substring: cleaning up the
# retired router must not take context-watch run from a checkout path naming it
odd="$tmp_root/# workflow-skills-routing/checkout"
mkdir -p "$odd"
cp -R "$repo_root/scripts" "$repo_root/skills" "$repo_root/plugins" "$odd/"
rm -rf "$settings" "$XDG_DATA_HOME"
HOME="$tmp_home" "$odd/scripts/install.sh" --agent claude </dev/null >/dev/null
python3 - "$settings" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
data["hooks"].setdefault("SessionStart", []).append({"hooks": [{"type": "command", "command": "true # workflow-skills-routing"}]})
json.dump(data, open(sys.argv[1], "w"))
PY
# --no-context-watch: this run must not be able to add back what it deleted
out="$(HOME="$tmp_home" "$odd/scripts/install.sh" --agent claude --no-context-watch </dev/null)"
echo "$out" | grep -q 'deleted 1 leftover' || fail "the cleanup did not take exactly the routing entry: $out"
[ "$(cw_commands "$settings" | wc -l)" -eq 4 ] || fail "context-watch entries lost under an odd path: $(cat "$settings")"
rm -rf "$tmp_root/# workflow-skills-routing"

# copy mode: an owned core that survives the checkout disappearing
checkout="$tmp_root/checkout cw"
mkdir -p "$checkout"
cp -R "$repo_root/scripts" "$repo_root/skills" "$repo_root/plugins" "$checkout/"
rm -rf "$settings" "$XDG_DATA_HOME"
HOME="$tmp_home" "$checkout/scripts/install.sh" --agent claude --copy </dev/null >/dev/null
cmd="$(cw_commands "$settings")"
echo "$cmd" | grep -q "$XDG_DATA_HOME/workflow-skills/context-watch/context_watch.py" || fail "copy-mode context-watch is not the owned copy: $cmd"
rm -rf "$checkout"
out="$(run_cw "$cmd")"
echo "$out" | grep -q 'past 200k\.' || fail "copy-mode context-watch broke after removing the checkout: $out"

# a later symlink install drops the stale core copy
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ ! -e "$XDG_DATA_HOME/workflow-skills/context-watch" ] || fail "symlink install kept the stale copy-mode core"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --copy </dev/null >/dev/null

# removal also deletes the owned shim and core copy
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-context-watch </dev/null >/dev/null
[ ! -e "$XDG_DATA_HOME/workflow-skills/context-watch-shim.sh" ] && [ ! -e "$XDG_DATA_HOME/workflow-skills/context-watch" ] \
  || fail "--remove-context-watch left owned files behind"

# opencode-mod: install.sh links the plugin where Claude Code loads it as
# opencode-mod@skills-dir, and re-runs, copy, removal and doctor all own it.
mod="$tmp_home/.claude/skills/opencode-mod"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ -L "$mod" ] && [ "$(readlink "$mod")" = "$repo_root/plugins/opencode-mod" ] || fail "opencode-mod is not linked to the checkout"
[ -f "$mod/.claude-plugin/plugin.json" ] && [ -f "$mod/hooks/hooks.json" ] || fail "the linked opencode-mod has no plugin manifest or hooks.json"
grep -q '"./register.js"' "$mod/hooks/hooks.json" || fail "opencode-mod's hooks.json does not load the module"
[ ! -e "$repo_root/hooks" ] || fail "the workflow-skills plugin ships hooks again: the mod and context-watch are their own plugins"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ -L "$mod" ] && [ "$(readlink "$mod")" = "$repo_root/plugins/opencode-mod" ] || fail "re-running install.sh broke the opencode-mod link"
[ "$(find "$tmp_home/.claude/skills" -maxdepth 1 -name 'opencode-mod*' | wc -l)" -eq 1 ] || fail "re-running install.sh left more than one opencode-mod entry"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --doctor)"
echo "$out" | grep -q "^mod .*ok .*opencode-mod@skills-dir" || fail "--doctor does not report the linked mod: $out"

# The engine the mod resolves from that link, in a real shell: the checkout's
# delegate.sh through the symlink, else opencode-delegate on PATH, else 127.
if command -v node >/dev/null 2>&1; then
  resolve="$(node -e "import(process.argv[1]).then(m => process.stdout.write(m.RESOLVE_SCRIPT))" "$repo_root/plugins/opencode-mod/hooks/register.js")"
  got="$(PATH=/usr/bin:/bin bash -c "$resolve" resolve "$mod")"
  [ "$got" = "$(cd "$repo_root/skills/opencode-subagent/scripts" && pwd -P)/delegate.sh" ] || fail "the mod did not resolve the checkout's delegate.sh: $got"
  lone="$tmp_root/lone mod"
  cp -R "$repo_root/plugins/opencode-mod" "$lone"
  got="$(PATH="$tmp_home/.local/bin:/usr/bin:/bin" bash -c "$resolve" resolve "$lone")"
  [ "$got" = "$tmp_home/.local/bin/opencode-delegate" ] || fail "a lone mod copy did not fall back to opencode-delegate on PATH: $got"
  set +e; PATH=/usr/bin:/bin bash -c "$resolve" resolve "$lone" >/dev/null; code=$?; set -e
  [ "$code" -eq 127 ] || fail "with no engine the resolver exited $code, not 127"
else
  echo "SKIP  node not on PATH: the mod's engine resolver was not exercised in a shell" >&2
fi

# --no-mod leaves no link; --copy owns a marked copy that a later run replaces
rm -rf "$mod"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --no-mod </dev/null >/dev/null
[ ! -e "$mod" ] || fail "--no-mod still installed opencode-mod"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --copy </dev/null >/dev/null
[ -d "$mod" ] && [ ! -L "$mod" ] && [ -f "$mod/.installed-by-workflow-skills" ] && [ -f "$mod/hooks/register.js" ] \
  || fail "--copy did not install an owned opencode-mod copy"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --doctor)"
echo "$out" | grep -q "^mod .*ok .*a copy" || fail "--doctor does not report a current opencode-mod copy: $out"
echo "// stale" >>"$mod/hooks/register.js"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --doctor)"
echo "$out" | grep -q "^mod .*WARN .*stale copy" || fail "--doctor does not flag a stale opencode-mod copy: $out"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ -L "$mod" ] || fail "a symlink install did not replace the owned opencode-mod copy"

# a directory of the same name that is not ours is never touched
rm -rf "$mod"; mkdir -p "$mod"; echo mine >"$mod/keep"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null 2>&1)"
[ -f "$mod/keep" ] && [ ! -L "$mod" ] || fail "install.sh replaced a foreign opencode-mod directory"
echo "$out" | grep -q 'opencode-mod NOT installed: .* is not managed by workflow-skills' || fail "a foreign opencode-mod was not reported: $out"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-mod </dev/null >/dev/null 2>&1
[ -f "$mod/keep" ] || fail "--remove-mod deleted a foreign opencode-mod directory"
rm -rf "$mod"

# --remove-mod deletes only our link; the context-watch hook stays
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
before="$(cat "$settings")"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-mod </dev/null >/dev/null
[ ! -e "$mod" ] && [ ! -L "$mod" ] || fail "--remove-mod left the opencode-mod link"
[ "$(cat "$settings")" = "$before" ] || fail "--remove-mod changed the Claude Code settings hooks"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --doctor)"
echo "$out" | grep -q "^mod .*none" || fail "--doctor does not report a missing mod: $out"

# a marketplace install of opencode-mod wins: install.sh drops its own link
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
mkdir -p "$tmp_home/.claude/plugins"
echo '{"version": 2, "plugins": {"opencode-mod@workflow-skills": [{"installPath": "/x"}]}}' >"$tmp_home/.claude/plugins/installed_plugins.json"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ ! -e "$mod" ] && [ ! -L "$mod" ] || fail "install.sh kept its link beside a marketplace opencode-mod (types would register twice)"
rm -f "$tmp_home/.claude/plugins/installed_plugins.json"

# the same holds under CLAUDE_CONFIG_DIR: link and marketplace check both follow it
cfg="$tmp_home/alt-claude"
mkdir -p "$cfg/plugins"
HOME="$tmp_home" CLAUDE_CONFIG_DIR="$cfg" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ -L "$cfg/skills/opencode-mod" ] || fail "install.sh did not link opencode-mod under CLAUDE_CONFIG_DIR"
echo '{"version": 2, "plugins": {"opencode-mod@workflow-skills": [{"installPath": "/x"}]}}' >"$cfg/plugins/installed_plugins.json"
HOME="$tmp_home" CLAUDE_CONFIG_DIR="$cfg" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ ! -e "$cfg/skills/opencode-mod" ] && [ ! -L "$cfg/skills/opencode-mod" ] \
  || fail "a marketplace opencode-mod under CLAUDE_CONFIG_DIR was not detected"
rm -rf "$cfg"

# a user's own link to some other plugins/opencode-mod (not a workflow-skills checkout) is never ours
mkdir -p "$tmp_home/fork/plugins/opencode-mod"
rm -rf "$mod"; ln -s "$tmp_home/fork/plugins/opencode-mod" "$mod"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-mod </dev/null >/dev/null 2>&1 || true
[ -L "$mod" ] && [ "$(readlink "$mod")" = "$tmp_home/fork/plugins/opencode-mod" ] \
  || fail "--remove-mod removed a link that is not to a workflow-skills checkout"
rm -f "$mod"; rm -rf "$tmp_home/fork"

# a dangling link to plugins/opencode-mod (the checkout moved or was deleted) is ours to replace
rm -rf "$mod"; ln -s "$tmp_home/gone/plugins/opencode-mod" "$mod"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ "$(readlink "$mod")" = "$repo_root/plugins/opencode-mod" ] || fail "install.sh did not replace a dangling opencode-mod link"

# --remove-hooks is the Claude Code uninstall: it takes the mod with it
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ -L "$mod" ] || fail "install.sh did not relink opencode-mod"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-hooks --agent claude </dev/null >/dev/null
[ ! -e "$mod" ] && [ ! -L "$mod" ] || fail "--remove-hooks left the opencode-mod link"

echo "Installer tests passed."
