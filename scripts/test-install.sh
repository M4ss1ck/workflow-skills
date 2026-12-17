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

# ---------------------------------------------------------------- routing hooks

agent_payload='{"hook_event_name":"PreToolUse","session_id":"t","cwd":"/","tool_name":"Agent","tool_input":{"prompt":"x"}}'
settings="$tmp_home/.claude/settings.json"

hook_commands() {  # the owned hook commands in a settings/hooks file, one per line
  python3 - "$1" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
for groups in data.get("hooks", {}).values():
    for group in groups:
        for h in group["hooks"]:
            if h["command"].rstrip().endswith("# workflow-skills-routing"):
                print(h["command"])
PY
}

# run a hook command the way a host does: sh -c, from /, with a PATH that has
# only the system directories: no ~/.local/bin, no conda/pyenv python
run_hook_command() {
  env -i HOME="$tmp_home" PATH="/usr/bin:/bin" XDG_STATE_HOME="$XDG_STATE_HOME" XDG_CONFIG_HOME="$XDG_CONFIG_HOME" \
    /bin/sh -c "cd / && $1" <<<"$agent_payload"
}

# claude: hooks are merged next to unrelated settings and hooks, idempotently
rm -rf "$settings" "$XDG_DATA_HOME"
mkdir -p "$(dirname "$settings")"
cat >"$settings" <<'JSON'
{"model": "keep-me", "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "echo unrelated"}]}]}}
JSON
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null)"
echo "$out" | grep -q 'new Claude Code session' || fail "claude hook install did not print reload steps: $out"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ "$(hook_commands "$settings" | wc -l)" -eq 4 ] || fail "expected 4 owned claude hook entries after rerun: $(hook_commands "$settings")"
grep -q 'echo unrelated' "$settings" || fail "unrelated claude hook was lost"
grep -q '"keep-me"' "$settings" || fail "unrelated claude setting was lost"
python3 -c "import json,re,sys; d=json.load(open(sys.argv[1])); m=[g['matcher'] for g in d['hooks']['PreToolUse'] if 'matcher' in g and 'workflow' in g['hooks'][0]['command']]; assert m and re.search(m[0],'Agent'), m" "$settings" \
  || fail "claude PreToolUse matcher missing"
python3 -c "import json,re,sys; d=json.load(open(sys.argv[1])); m=[g['matcher'] for g in d['hooks']['PostToolUse'] if 'workflow-skills-routing' in g['hooks'][0]['command']]; assert m and re.search(m[0],'Agent') and not re.search(m[0],'SendMessage'), m" "$settings" \
  || fail "claude PostToolUse matcher missing"

# the registered command runs without PATH help and denies an unrecorded Agent call
cmd="$(hook_commands "$settings" | head -1)"
echo "$cmd" | grep -q "$repo_root/skills/opencode-subagent/scripts/delegate.sh" || fail "symlink-mode hook does not use the checkout: $cmd"
out="$(run_hook_command "$cmd")"
echo "$out" | grep -q '"permissionDecision": "deny"' || fail "installed claude hook did not deny: $out"

# the checkout switching to a branch without routing must not block prompts:
# delegation calls are denied, every other event passes with exit 0 and no output
cp -R "$repo_root/skills/opencode-subagent" "$tmp_root/old-skill"
# stands in for a delegate.sh from before routing: it rejects the unknown option
# and exits 2, the code Claude Code reads as "block this prompt" (no git history
# needed; CI checkouts are shallow)
cat >"$tmp_root/old-skill/scripts/delegate.sh" <<'OLD'
#!/usr/bin/env bash
echo "ERROR: unknown option: --host" >&2
exit 2
OLD
rm -f "$tmp_root/old-skill/scripts/routing.py"
old_cmd="${cmd//$repo_root\/skills\/opencode-subagent/$tmp_root/old-skill}"
[ "$old_cmd" != "$cmd" ] || fail "could not retarget the hook command at an old checkout"
out="$(run_hook_command "$old_cmd")" || fail "hook command exited non-zero against an old checkout"
echo "$out" | grep -q '"permissionDecision":"deny"' || fail "old checkout did not deny a delegation call: $out"
set +e
out="$(env -i HOME="$tmp_home" PATH="/usr/bin:/bin" /bin/sh -c "cd / && $old_cmd" <<<'{"hook_event_name":"UserPromptSubmit","session_id":"t","prompt":"hi"}')"
status=$?
set -e
[ "$status" -eq 0 ] && [ -z "$out" ] || fail "old checkout blocked a user prompt (exit $status): $out"
rm -rf "$tmp_root/old-skill/scripts/delegate.sh"
out="$(run_hook_command "$old_cmd")" || fail "hook command exited non-zero with the entry missing"
echo "$out" | grep -q '"permissionDecision":"deny"' || fail "missing entry did not deny: $out"

# a symlinked settings.json (dotfiles) is edited through the link, keeping its mode
dotfiles="$tmp_root/dotfiles"
mkdir -p "$dotfiles"
echo '{"model": "linked"}' >"$dotfiles/settings.json"
chmod 640 "$dotfiles/settings.json"
mv "$settings" "$tmp_root/settings.backup.json"
ln -s "$dotfiles/settings.json" "$settings"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ -L "$settings" ] || fail "symlinked settings.json was replaced by a regular file"
[ "$(hook_commands "$dotfiles/settings.json" | wc -l)" -eq 4 ] || fail "hooks not written through the settings symlink"
[ "$(stat -c %a "$dotfiles/settings.json")" = 640 ] || fail "settings.json mode changed: $(stat -c %a "$dotfiles/settings.json")"
rm "$settings"
mv "$tmp_root/settings.backup.json" "$settings"

# removal takes only owned entries
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-hooks --agent claude </dev/null >/dev/null
[ -z "$(hook_commands "$settings")" ] || fail "--remove-hooks left owned entries"
grep -q 'echo unrelated' "$settings" || fail "--remove-hooks removed an unrelated hook"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-hooks --agent claude </dev/null)"
echo "$out" | grep -q 'nothing to remove' || fail "second --remove-hooks was not a no-op: $out"

# --no-hooks skips registration and says so
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --no-hooks </dev/null)"
echo "$out" | grep -q 'skipped (--no-hooks)' || fail "--no-hooks not reported: $out"
[ -z "$(hook_commands "$settings")" ] || fail "--no-hooks registered hooks"

# a generic target reports enforcement as unavailable
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --dir "$tmp_root/custom skills" </dev/null)"
echo "$out" | grep -q 'not available for these targets' || fail "--dir did not report enforcement unavailable: $out"

# an installed workflow-skills plugin already ships the hooks: no duplicate
mkdir -p "$tmp_home/.claude/plugins"
echo '{"version":2,"plugins":{"workflow-skills@workflow-skills":[{"installPath":"/x"}]}}' >"$tmp_home/.claude/plugins/installed_plugins.json"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null)"
echo "$out" | grep -q 'not adding a duplicate' || fail "plugin registration not detected: $out"
mkdir -p "$tmp_home/.codex"
printf '[plugins."workflow-skills@local"]\nenabled = true\n' >"$tmp_home/.codex/config.toml"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent codex </dev/null 2>&1)"
echo "$out" | grep -q 'not verified on Codex' || fail "codex plugin hooks not flagged as unverified: $out"
rm -f "$tmp_home/.codex/config.toml"
[ -z "$(hook_commands "$settings")" ] || fail "hooks duplicated next to the plugin"
rm -rf "$tmp_home/.claude/plugins"

# codex: hooks.json gets the entries and the trust step is printed
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent codex </dev/null)"
echo "$out" | grep -q 'trust' || fail "codex trust step not printed: $out"
[ "$(hook_commands "$tmp_home/.codex/hooks.json" | wc -l)" -eq 3 ] || fail "expected 3 codex hook entries"
python3 -c "import json,sys; assert 'PostToolUse' not in json.load(open(sys.argv[1]))['hooks']" "$tmp_home/.codex/hooks.json" \
  || fail "codex registered the claude-only PostToolUse hook"
hook_commands "$tmp_home/.codex/hooks.json" | head -1 | grep -q -- 'delegate.sh codex # workflow-skills-routing' || fail "codex hook does not pass host codex"

# no python3: hooks are reported as not installed instead of half-written
nopy="$tmp_root/nopython"
mkdir -p "$nopy"
for tool in bash sh dirname basename mkdir ln rm cp mv readlink grep sed cat head wc env; do
  src="$(command -v "$tool" || true)"
  [ -n "$src" ] && ln -sf "$src" "$nopy/$tool"
done
rm -rf "$tmp_home/.codex/hooks.json"
out="$(HOME="$tmp_home" PATH="$nopy" "$nopy/bash" "$repo_root/scripts/install.sh" --agent codex </dev/null 2>&1)"
echo "$out" | grep -q 'NOT installed: python3 is required' || fail "missing python3 not reported: $out"
[ ! -e "$tmp_home/.codex/hooks.json" ] || fail "hooks written without python3"

# copy mode: one owned runtime that survives the checkout disappearing
checkout="$tmp_root/checkout copy"
mkdir -p "$checkout"
cp -R "$repo_root/scripts" "$repo_root/skills" "$repo_root/hooks" "$repo_root/plugins" "$checkout/"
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
out="$(cd / && HOME="$tmp_home" PATH="$tmp_home/.local/bin:$PATH" opencode-delegate route identity)" \
  || fail "copy-mode PATH command broke after removing the checkout: $out"
echo "$out" | grep -q "$runtime/scripts/routing.py" || fail "copy-mode identity is not the runtime: $out"
out="$(run_hook_command "$(hook_commands "$settings" | head -1)")"
echo "$out" | grep -q '"permissionDecision": "deny"' || fail "copy-mode hook broke after removing the checkout: $out"

# rerunning copy mode replaces the owned runtime; an unowned directory is never overwritten
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --copy </dev/null >/dev/null
rm -rf "$runtime" "$settings" "$tmp_home/.local/bin/opencode-delegate"
mkdir -p "$runtime" && echo mine >"$runtime/keep.txt"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --copy </dev/null 2>&1)"
echo "$out" | grep -q 'was not installed by workflow-skills' || fail "unowned runtime conflict not reported: $out"
[ -f "$runtime/keep.txt" ] || fail "unowned runtime directory was overwritten"
[ ! -e "$tmp_home/.local/bin/opencode-delegate" ] || fail "PATH command installed despite runtime conflict"
[ -z "$(hook_commands "$settings" 2>/dev/null)" ] || fail "hooks installed despite runtime conflict"
rm -rf "$runtime"

# ---------------------------------------------------------------- context-watch hook

cw_commands() {  # owned context-watch hook commands, one per line
  [ -f "$1" ] || return 0
  python3 - "$1" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
for groups in data.get("hooks", {}).values():
    for group in groups:
        for h in group["hooks"]:
            if h["command"].rstrip().endswith("# workflow-skills-context-watch"):
                print(h["command"])
PY
}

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

# the default claude install registers it once, next to routing, idempotently
rm -rf "$settings" "$XDG_DATA_HOME" "$tmp_home/.claude/plugins"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" </dev/null)"
echo "$out" | grep -q 'context-watch has Claude stop past 200k' || fail "context-watch install was not announced: $out"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ "$(cw_commands "$settings" | wc -l)" -eq 4 ] || fail "expected 4 context-watch entries after rerun: $(cw_commands "$settings")"
[ "$(cw_commands "$settings" | sort -u | wc -l)" -eq 1 ] || fail "context-watch events run different commands"
[ "$(hook_commands "$settings" | wc -l)" -eq 4 ] || fail "context-watch disturbed the routing entries"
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

# --remove-context-watch takes only context-watch; --remove-hooks takes both
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-context-watch </dev/null >/dev/null
[ -z "$(cw_commands "$settings")" ] || fail "--remove-context-watch left the entry"
[ "$(hook_commands "$settings" | wc -l)" -eq 4 ] || fail "--remove-context-watch removed routing entries"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-context-watch </dev/null)"
echo "$out" | grep -q 'no context-watch hook to remove' || fail "second --remove-context-watch was not a no-op: $out"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-hooks --agent claude </dev/null >/dev/null
[ -z "$(cw_commands "$settings")$(hook_commands "$settings")" ] || fail "--remove-hooks left owned entries"

# --no-context-watch skips only it; --no-hooks skips everything
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --no-context-watch </dev/null)"
echo "$out" | grep -q 'context-watch skipped' || fail "--no-context-watch not reported: $out"
[ -z "$(cw_commands "$settings")" ] || fail "--no-context-watch registered the hook"
[ "$(hook_commands "$settings" | wc -l)" -eq 4 ] || fail "--no-context-watch skipped routing"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --remove-hooks --agent claude </dev/null >/dev/null
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude --no-hooks </dev/null >/dev/null
[ -z "$(cw_commands "$settings")" ] || fail "--no-hooks registered context-watch"

# an installed context-watch plugin already ships the hook; routing is still added
mkdir -p "$tmp_home/.claude/plugins"
echo '{"version":2,"plugins":{"context-watch@workflow-skills":[{"installPath":"/x"}]}}' >"$tmp_home/.claude/plugins/installed_plugins.json"
out="$(HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null)"
echo "$out" | grep -q 'context-watch plugin is installed' || fail "context-watch plugin not detected: $out"
[ -z "$(cw_commands "$settings")" ] || fail "context-watch duplicated next to its plugin"
[ "$(hook_commands "$settings" | wc -l)" -eq 4 ] || fail "the context-watch plugin suppressed routing"
rm -rf "$tmp_home/.claude/plugins"

# codex gets routing only
rm -f "$tmp_home/.codex/hooks.json"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent codex </dev/null >/dev/null
[ -z "$(cw_commands "$tmp_home/.codex/hooks.json")" ] || fail "context-watch registered for codex"

# a plugin installed after a local registration takes over: the local entry goes
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ "$(cw_commands "$settings" | wc -l)" -eq 4 ] || fail "local context-watch not registered"
mkdir -p "$tmp_home/.claude/plugins"
echo '{"version":2,"plugins":{"context-watch@workflow-skills":[{"installPath":"/x"}]}}' >"$tmp_home/.claude/plugins/installed_plugins.json"
HOME="$tmp_home" "$repo_root/scripts/install.sh" --agent claude </dev/null >/dev/null
[ -z "$(cw_commands "$settings")" ] || fail "local context-watch kept running next to its plugin"
rm -rf "$tmp_home/.claude/plugins"

# ownership is the trailing marker comment, never a substring: a checkout path
# that contains the other marker must not make one install wipe the other
for name in workflow-skills-context-watch workflow-skills-routing; do
  odd="$tmp_root/$name/checkout"
  mkdir -p "$odd"
  cp -R "$repo_root/scripts" "$repo_root/skills" "$repo_root/hooks" "$repo_root/plugins" "$odd/"
  rm -rf "$settings" "$XDG_DATA_HOME"
  HOME="$tmp_home" "$odd/scripts/install.sh" --agent claude </dev/null >/dev/null
  HOME="$tmp_home" "$odd/scripts/install.sh" --agent claude </dev/null >/dev/null
  [ "$(hook_commands "$settings" | wc -l)" -eq 4 ] || fail "routing entries lost under a $name path: $(cat "$settings")"
  [ "$(cw_commands "$settings" | wc -l)" -eq 4 ] || fail "context-watch entry lost under a $name path: $(cat "$settings")"
  HOME="$tmp_home" "$odd/scripts/install.sh" --remove-context-watch </dev/null >/dev/null
  [ "$(hook_commands "$settings" | wc -l)" -eq 4 ] || fail "--remove-context-watch took routing under a $name path"
  rm -rf "$tmp_root/$name"
done

# copy mode: an owned core that survives the checkout disappearing
checkout="$tmp_root/checkout cw"
mkdir -p "$checkout"
cp -R "$repo_root/scripts" "$repo_root/skills" "$repo_root/hooks" "$repo_root/plugins" "$checkout/"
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
! grep -q '"modules"' "$repo_root/hooks/hooks.json" || fail "the workflow-skills plugin still loads the mod: a second registration of both types"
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

# --remove-mod deletes only our link; the routing and context-watch hooks stay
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
