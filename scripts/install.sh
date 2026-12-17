#!/usr/bin/env bash
# Install the skills in this repo into your agent's skills directory.
#
# Usage:
#   scripts/install.sh             # symlink into ~/.claude/skills (default)
#   scripts/install.sh --agent NAME # symlink into a known agent skills directory
#   scripts/install.sh --all        # symlink into every known agent skills directory
#   scripts/install.sh --agents     # alias for --agent agents
#   scripts/install.sh --copy      # copy instead of symlink
#   scripts/install.sh --dir PATH  # install into a custom skills directory
#   scripts/install.sh --list-agents
#   scripts/install.sh --subagent-permissions  # also pre-authorize subagent delegation (consent)
#   scripts/install.sh --doctor    # check for claude/codex/opencode/jq on PATH
#   scripts/install.sh --no-hooks  # skip every hook: delegation routing and context-watch
#   scripts/install.sh --no-context-watch  # skip only the context-watch hook (claude)
#   scripts/install.sh --remove-hooks --agent NAME  # remove only the hooks this installer added (claude: and the opencode-mod plugin)
#   scripts/install.sh --remove-context-watch  # remove only the context-watch hook
#   scripts/install.sh --no-mod    # skip the opencode-mod Claude Code plugin (claude)
#   scripts/install.sh --remove-mod  # remove only the opencode-mod plugin link
#
# Symlinks are the default so edits in this repo take effect immediately.
# Selecting claude or codex also registers the delegation routing hooks;
# selecting claude also registers the context-watch hook and links the
# opencode-mod plugin (opencode-worker and opencode-researcher subagent types).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
skills_src="$repo_root/skills"

mode="symlink"
subagent_permissions="ask"
targets=()
selected_targets=0
selected_hosts=()
hooks_mode="install"
context_watch_mode="install"
mod_mode="install"
data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
runtime_dir="$data_home/workflow-skills/opencode-subagent"
compare_dir="$data_home/workflow-skills/compare"
# Not ".../voice": that directory holds the user's voice profiles.
voice_dir="$data_home/workflow-skills/voice-tool"
runtime_marker=".installed-by-workflow-skills"

agent_names=(claude agents codex gemini antigravity opencode)

usage() {
  sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

list_agents() {
  printf '%s\n' "${agent_names[@]}"
}

add_target() {
  local target="$1"
  local existing

  for existing in "${targets[@]}"; do
    if [ "$existing" = "$target" ]; then
      return
    fi
  done

  targets+=("$target")
}

# OpenCode's global config directory: OPENCODE_CONFIG_DIR wins, then
# XDG_CONFIG_HOME, then ~/.config. Every OpenCode path this installer writes
# must sit on the root OpenCode reads from.
opencode_config_dir() {
  if [ -n "${OPENCODE_CONFIG_DIR:-}" ]; then
    printf '%s\n' "$OPENCODE_CONFIG_DIR"
  else
    printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
  fi
}

add_host() {
  local host="$1"
  local existing

  for existing in "${selected_hosts[@]}"; do
    if [ "$existing" = "$host" ]; then
      return
    fi
  done

  selected_hosts+=("$host")
}

add_agent() {
  case "$1" in
    claude)
      add_target "$HOME/.claude/skills"
      add_host "claude"
      ;;
    agents)
      add_target "$HOME/.agents/skills"
      ;;
    codex)
      add_target "$HOME/.agents/skills"
      add_target "$HOME/.codex/skills"
      add_host "codex"
      ;;
    gemini)
      add_target "$HOME/.gemini/skills"
      ;;
    antigravity)
      add_target "$HOME/.gemini/antigravity/skills"
      ;;
    opencode)
      add_target "$(opencode_config_dir)/skills"
      add_host "opencode"
      ;;
    *)
      echo "unknown agent: $1" >&2
      echo "known agents:" >&2
      list_agents >&2
      exit 1
      ;;
  esac
}

doctor() {
  local tool
  for tool in claude codex opencode jq; do
    if command -v "$tool" >/dev/null 2>&1; then
      printf '%-10s ok    %s\n' "$tool" "$("$tool" --version 2>/dev/null | head -1)"
    else
      printf '%-10s MISSING\n' "$tool"
    fi
  done
  # opencode-subagent drives OpenCode 2.x only; 1.x fails every launch.
  if command -v opencode >/dev/null 2>&1; then
    local oc_version
    oc_version="$(opencode --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
    case "$oc_version" in
      '') printf '%-10s WARN  could not read the OpenCode version; opencode-subagent needs 2.x\n' "opencode" ;;
      0.*|1.*) printf '%-10s WARN  OpenCode %s is not supported by opencode-subagent (needs 2.x): opencode upgrade\n' "opencode" "$oc_version" ;;
    esac
  fi
  if command -v opencode-delegate >/dev/null 2>&1; then
    printf '%-10s ok    %s\n' "delegate" "$(command -v opencode-delegate)"
  else
    printf '%-10s none  opencode-delegate not on PATH (run install.sh to add it)\n' "delegate"
  fi
  if command -v model-compare >/dev/null 2>&1; then
    printf '%-10s ok    %s\n' "model-compare" "$(command -v model-compare)"
  else
    printf '%-10s none  model-compare not on PATH (run install.sh to add it)\n' "model-compare"
  fi
  if command -v voice-tool >/dev/null 2>&1; then
    printf '%-10s ok    %s\n' "voice-tool" "$(command -v voice-tool)"
  else
    printf '%-10s none  voice-tool not on PATH (run install.sh to add it)\n' "voice-tool"
  fi
  local worker="$(opencode_config_dir)/agent/workflow-worker.md"
  if [ -e "$worker" ]; then
    printf '%-10s ok    %s\n' "worker" "$worker"
  else
    printf '%-10s none  %s (delegate.sh installs it on first launch)\n' "worker" "$worker"
  fi
  local conf="${XDG_CONFIG_HOME:-$HOME/.config}/workflow-skills/subagents.conf"
  local name oc_command
  for name in orchestrate compare frugal extract-voice my-voice; do
    oc_command="$(opencode_config_dir)/commands/$name.md"
    if [ -e "$oc_command" ]; then
      printf '%-10s ok    %s\n' "$name" "$oc_command"
    else
      printf '%-10s none  /%s is not installed for OpenCode (run install.sh --agent opencode)\n' "$name" "$name"
    fi
  done
  if [ -f "$conf" ]; then
    printf '%-10s ok    %s\n' "conf" "$conf"
    sed 's/^/           /' "$conf"
  else
    printf '%-10s none  %s (no saved subagent model defaults)\n' "conf" "$conf"
  fi
  if command -v opencode-delegate >/dev/null 2>&1 && opencode-delegate link-status >/dev/null 2>&1; then
    printf '%-10s %s\n' "link" "$(opencode-delegate link-status | head -1 | sed 's/^link: //')"
    opencode-delegate link-status | tail -n +2 | sed 's/^/           /'
  else
    printf '%-10s none  opencode-delegate on PATH cannot report link status (re-run install.sh)\n' "link"
  fi
  local mod
  mod="$(mod_dest)"
  if [ -L "$mod" ] && [ -f "$mod/.claude-plugin/plugin.json" ]; then
    printf '%-10s ok    %s -> %s (opencode-mod@skills-dir)\n' "mod" "$mod" "$(readlink "$mod")"
  elif [ -f "$mod/.claude-plugin/plugin.json" ] && [ -d "$repo_root/plugins/opencode-mod" ] \
    && ! diff -rq -x "$runtime_marker" "$repo_root/plugins/opencode-mod" "$mod" >/dev/null 2>&1; then
    printf '%-10s WARN  %s is a stale copy: it differs from this checkout (re-run install.sh --copy)\n' "mod" "$mod"
  elif [ -f "$mod/.claude-plugin/plugin.json" ]; then
    printf '%-10s ok    %s (a copy; re-run install.sh --copy after updating the checkout)\n' "mod" "$mod"
  elif [ -L "$mod" ]; then
    printf '%-10s WARN  %s is a broken link to %s (re-run install.sh)\n' "mod" "$mod" "$(readlink "$mod")"
  elif plugin_registered claude opencode-mod; then
    printf '%-10s ok    opencode-mod installed from a marketplace (a cached copy)\n' "mod"
  else
    printf '%-10s none  opencode-mod is not installed: no opencode-worker / opencode-researcher types (run install.sh)\n' "mod"
  fi
  if command -v opencode-delegate >/dev/null 2>&1 && opencode-delegate route identity >/dev/null 2>&1; then
    printf '%-10s\n' "routing"
    opencode-delegate route doctor 2>&1 | sed 's/^/           /' || true
  else
    printf '%-10s none  opencode-delegate on PATH has no routing (re-run install.sh)\n' "routing"
  fi
}

# Agents reach delegate.sh from whatever cwd they happen to be in, and guessing
# a relative path is the single most common way they fail to reach it at all.
# One name on PATH, pointing at this checkout, works from every host.
# The executable authority for PATH and local hooks. Symlink mode runs the
# checkout; copy mode runs one owned copy under XDG_DATA_HOME, so both survive
# the checkout being moved or deleted.
delegate_entry() {
  if [ "$mode" = "copy" ]; then
    echo "$runtime_dir/scripts/delegate.sh"
  else
    echo "$repo_root/skills/opencode-subagent/scripts/delegate.sh"
  fi
}

install_runtime() {
  local src="$skills_src/opencode-subagent"
  local tmp

  [ "$mode" = "copy" ] || return 0
  [ -d "$src" ] || return 0
  if [ -e "$runtime_dir" ] && [ ! -e "$runtime_dir/$runtime_marker" ]; then
    echo "runtime  $runtime_dir exists and was not installed by workflow-skills; leaving it alone" >&2
    runtime_conflict=1
    return 0
  fi
  mkdir -p "$(dirname "$runtime_dir")"
  tmp="$runtime_dir.tmp.$$"
  rm -rf "$tmp"
  cp -R "$src" "$tmp"
  rm -rf "$tmp/scripts/__pycache__"
  : >"$tmp/$runtime_marker"
  # Swap by rename: hooks firing mid-install see the old or the new runtime,
  # never a missing one.
  if [ -e "$runtime_dir" ]; then
    rm -rf "$runtime_dir.old.$$"
    mv "$runtime_dir" "$runtime_dir.old.$$"
  fi
  mv "$tmp" "$runtime_dir"
  rm -rf "$runtime_dir.old.$$"
  echo "runtime  opencode-subagent -> $runtime_dir"
}
runtime_conflict=0

# The compare skill ships one script too; copy mode keeps its own owned copy so
# `model-compare` survives the checkout being moved or deleted.
compare_entry() {
  if [ "$mode" = "copy" ]; then
    echo "$compare_dir/compare.sh"
  else
    echo "$repo_root/skills/compare/scripts/compare.sh"
  fi
}

install_compare_runtime() {
  local src="$skills_src/compare/scripts/compare.sh"
  local tmp

  [ "$mode" = "copy" ] || return 0
  [ -f "$src" ] || return 0
  if [ -e "$compare_dir" ] && [ ! -e "$compare_dir/$runtime_marker" ]; then
    echo "runtime  $compare_dir exists and was not installed by workflow-skills; leaving it alone" >&2
    compare_conflict=1
    return 0
  fi
  mkdir -p "$compare_dir"
  tmp="$compare_dir/compare.sh.tmp.$$"
  cp "$src" "$tmp"
  chmod 755 "$tmp"
  : >"$compare_dir/$runtime_marker"
  mv "$tmp" "$compare_dir/compare.sh"
  echo "runtime  compare -> $compare_dir"
}
compare_conflict=0

# extract-voice ships voice.py, used by both voice skills; same shape as compare.
voice_entry() {
  if [ "$mode" = "copy" ]; then
    echo "$voice_dir/voice.py"
  else
    echo "$repo_root/skills/extract-voice/scripts/voice.py"
  fi
}

install_voice_runtime() {
  local src="$skills_src/extract-voice/scripts/voice.py"
  local tmp

  [ "$mode" = "copy" ] || return 0
  [ -f "$src" ] || return 0
  if [ -e "$voice_dir" ] && [ ! -e "$voice_dir/$runtime_marker" ]; then
    echo "runtime  $voice_dir exists and was not installed by workflow-skills; leaving it alone" >&2
    voice_conflict=1
    return 0
  fi
  mkdir -p "$voice_dir"
  tmp="$voice_dir/voice.py.tmp.$$"
  cp "$src" "$tmp"
  chmod 755 "$tmp"
  : >"$voice_dir/$runtime_marker"
  mv "$tmp" "$voice_dir/voice.py"
  echo "runtime  voice-tool -> $voice_dir"
}
voice_conflict=0

# One PATH command: a stable name pointing at a script that works from any cwd.
# Returns non-zero when it installed nothing, so the caller can print the PATH
# note only when at least one command landed.
install_path_command() {
  local name="$1" src="$2" dest="$3"
  local bin_dir
  bin_dir="$(dirname "$dest")"
  local current=""

  [ -f "$src" ] || return 1

  if [ -L "$dest" ]; then
    current="$(readlink "$dest")"
  elif [ -e "$dest" ]; then
    echo "command  $name -> $dest exists and is not a symlink; leaving it alone" >&2
    return 2
  fi

  mkdir -p "$bin_dir"
  if [ -n "$current" ] && [ "$current" != "$src" ]; then
    echo "command  $name REPOINTED from $current"
  fi
  ln -sfn "$src" "$dest"
  echo "command  $name -> $dest"
}

install_delegate_command() {
  [ "$runtime_conflict" -eq 0 ] || return 1
  install_path_command opencode-delegate "$(delegate_entry)" "$HOME/.local/bin/opencode-delegate"
}

install_compare_command() {
  [ "$compare_conflict" -eq 0 ] || return 1
  install_path_command model-compare "$(compare_entry)" "$HOME/.local/bin/model-compare"
}

install_voice_command() {
  [ "$voice_conflict" -eq 0 ] || return 1
  install_path_command voice-tool "$(voice_entry)" "$HOME/.local/bin/voice-tool"
}

install_path_commands() {
  local bin_note=0
  if install_delegate_command; then bin_note=1; fi
  if install_compare_command; then bin_note=1; fi
  if install_voice_command; then bin_note=1; fi

  [ "$bin_note" -eq 1 ] || return 0
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) echo "command  NOTE: $HOME/.local/bin is not on your PATH; add it or call the script by path" >&2 ;;
  esac
}

setup_claude_permissions() {
  command -v python3 >/dev/null 2>&1 || { echo "skip: python3 required to edit ~/.claude/settings.json" >&2; return 0; }
  python3 - "$HOME/.claude/settings.json" "$HOME" <<'PY'
import json, os, sys
path, home = sys.argv[1], sys.argv[2]
os.makedirs(os.path.dirname(path), exist_ok=True)
data = {}
if os.path.exists(path):
    with open(path) as f:
        data = json.load(f)
allow = data.setdefault("permissions", {}).setdefault("allow", [])
rules = [
    f"Bash(bash {home}/.claude/skills/opencode-subagent/scripts/delegate.sh:*)",
    "Bash(opencode-delegate:*)",
    "Bash(model-compare:*)",
    "Bash(voice-tool:*)",
]
for rule in rules:
    if rule not in allow:
        allow.append(rule)
with open(path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY
  echo "claude: delegation allow rules written to ~/.claude/settings.json"
}

setup_codex_permissions() {
  local config="$HOME/.codex/config.toml"
  mkdir -p "$(dirname "$config")"
  touch "$config"
  if grep -q '^\[sandbox_workspace_write\]' "$config"; then
    if ! grep -q 'network_access *= *true' "$config"; then
      echo "codex: ~/.codex/config.toml already defines [sandbox_workspace_write]; add 'network_access = true' to it manually (nested subagent CLIs need network)." >&2
    fi
  else
    printf '\n# workflow-skills subagents: nested CLIs need network access\n[sandbox_workspace_write]\nnetwork_access = true\n' >>"$config"
    echo "codex: network access enabled for workspace-write sandbox in ~/.codex/config.toml"
  fi
}

setup_opencode_permissions() {
  command -v python3 >/dev/null 2>&1 || { echo "skip: python3 required to edit opencode.json" >&2; return 0; }
  python3 - "$(opencode_config_dir)/opencode.json" <<'PY'
import json, os, sys
path = sys.argv[1]
os.makedirs(os.path.dirname(path), exist_ok=True)
data = {}
if os.path.exists(path):
    with open(path) as f:
        data = json.load(f)
bash_rules = data.setdefault("permission", {}).setdefault("bash", {})
bash_rules["*delegate.sh*"] = "allow"
bash_rules["*opencode-delegate*"] = "allow"
bash_rules["*model-compare*"] = "allow"
bash_rules["*voice-tool*"] = "allow"
with open(path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY
  echo "opencode: delegate.sh bash permission written to $(opencode_config_dir)/opencode.json"
}

# Native delegation routing hooks. Each owned handler carries the marker
# comment, so reruns replace exactly our entries and removal never touches
# anyone else's hooks. Commands use absolute interpreter and entry paths: a
# host's hook environment need not have ~/.local/bin or python3 on PATH.
hooks_marker="workflow-skills-routing"
hook_shim="$data_home/workflow-skills/route-hook-shim.sh"

install_hook_shim() {
  mkdir -p "$(dirname "$hook_shim")"
  cp "$skills_src/opencode-subagent/scripts/route-hook-shim.sh" "$hook_shim.tmp.$$"
  chmod 755 "$hook_shim.tmp.$$"
  mv "$hook_shim.tmp.$$" "$hook_shim"
}

plugin_registered() {  # HOST [PLUGIN]
  local plugin="${2:-workflow-skills}"
  case "$1" in
    claude)
      local installed="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json"
      [ -f "$installed" ] && grep -q "\"$plugin@" "$installed" ;;
    codex)
      [ -f "$HOME/.codex/config.toml" ] \
        && grep -q '^\[plugins\."workflow-skills@' "$HOME/.codex/config.toml" ;;
  esac
}

hooks_file_for() {
  case "$1" in
    claude) echo "$HOME/.claude/settings.json" ;;
    codex)  echo "$HOME/.codex/hooks.json" ;;
  esac
}

# merge_hooks HOST ACTION PYTHON [ENTRY [MARKER TEMPLATE SHIM]]: the last three
# default to the routing hooks (each host's plugin hook file, so a local install
# registers the same events as the plugin); context-watch passes its own.
merge_hooks() {
  local host="$1" action="$2" python="$3" entry="${4:-}" routing_template="$repo_root/hooks/hooks.json"
  [ "$host" = codex ] && routing_template="$repo_root/hooks/codex-hooks.json"
  local marker="${5:-$hooks_marker}" template="${6:-$routing_template}" shim="${7:-$hook_shim}"
  local bash_path
  bash_path="$(command -v bash)"
  "$python" - "$(hooks_file_for "$host")" "$action" "$host" "$marker" "$python" "$bash_path" "$entry" "$template" "$shim" "$cw_marker" <<'PY'
import json, os, shlex, stat, sys
path, action, host, marker, python, bash, entry, template, shim, cw_marker = sys.argv[1:]
data = {}
if os.path.exists(path):
    with open(path) as f:
        data = json.load(f)
hooks = data.get("hooks", {})
removed = 0
for event in list(hooks):
    groups = []
    for group in hooks[event]:
        # Own an entry only by its trailing "# marker" comment: the other marker,
        # or this one, can appear anywhere in a checkout path inside a command.
        kept = [h for h in group.get("hooks", []) if not h.get("command", "").rstrip().endswith("# " + marker)]
        removed += len(group.get("hooks", [])) - len(kept)
        if kept:
            groups.append(dict(group, hooks=kept))
    if groups:
        hooks[event] = groups
    else:
        del hooks[event]
if action == "install":
    with open(template) as f:
        shipped = json.load(f)["hooks"]
    if marker == cw_marker:
        command = (f"CONTEXT_WATCH_PYTHON={shlex.quote(python)} {shlex.quote(bash)} {shlex.quote(shim)} "
                   f"{shlex.quote(entry)} # {marker}")
    else:
        command = (f"OPENCODE_DELEGATE_PYTHON={shlex.quote(python)} {shlex.quote(bash)} {shlex.quote(shim)} "
                   f"{shlex.quote(entry)} {host} # {marker}")
    for event, groups in shipped.items():
        for group in groups:
            handlers = [dict(h, command=command) for h in group["hooks"]]
            hooks.setdefault(event, []).append(dict(group, hooks=handlers))
if hooks:
    data["hooks"] = hooks
else:
    data.pop("hooks", None)
if action == "remove" and not removed:
    print("none")
    sys.exit(0)
# Write through a symlinked settings file (dotfiles) and keep its mode.
target = os.path.realpath(path)
os.makedirs(os.path.dirname(target), exist_ok=True)
mode = stat.S_IMODE(os.stat(target).st_mode) if os.path.exists(target) else 0o600
tmp = f"{target}.workflow-skills.{os.getpid()}.tmp"
with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.chmod(tmp, mode)
os.replace(tmp, target)
print(removed)
PY
}

install_hooks() {
  local host="$1" python entry result
  if [ "$hooks_mode" = "skip" ]; then
    echo "hooks    $host: skipped (--no-hooks); native delegation is not routed"
    return 0
  fi
  if plugin_registered "$host"; then
    echo "hooks    $host: the workflow-skills plugin is installed and ships these hooks; not adding a duplicate local registration"
    if [ "$host" = "codex" ]; then
      echo "hooks    codex: WARNING: plugin-bundled routing hooks are not verified on Codex; enforcement is unverified until opencode-delegate route doctor shows active-observed" >&2
    fi
    return 0
  fi
  python="$(command -v python3 || true)"
  if [ -z "$python" ]; then
    echo "hooks    $host: NOT installed: python3 is required for delegation routing" >&2
    return 0
  fi
  if [ "$runtime_conflict" -ne 0 ]; then
    echo "hooks    $host: NOT installed: resolve the runtime conflict above first" >&2
    return 0
  fi
  entry="$(delegate_entry)"
  install_hook_shim
  result="$(merge_hooks "$host" install "$python" "$entry")"
  echo "hooks    $host: routing hooks -> $(hooks_file_for "$host") (replaced $result earlier entries)"
  case "$host" in
    claude) echo "hooks    claude: start a new Claude Code session to load them; check with: opencode-delegate route doctor" ;;
    codex)  echo "hooks    codex: Codex skips new hooks until you trust them: run /hooks in Codex and trust the workflow-skills routing entries" ;;
  esac
}

remove_hooks() {
  local host="$1" python result
  python="$(command -v python3 || true)"
  [ -n "$python" ] || { echo "hooks    $host: python3 is required to edit $(hooks_file_for "$host")" >&2; return 1; }
  [ -f "$(hooks_file_for "$host")" ] || { echo "hooks    $host: nothing to remove"; return 0; }
  result="$(merge_hooks "$host" remove "$python")"
  if [ "$result" = "none" ]; then
    echo "hooks    $host: nothing to remove"
  else
    echo "hooks    $host: removed $result routing hook entries from $(hooks_file_for "$host"); start a new session"
  fi
}

# The context-watch hook (claude only). Same ownership scheme as the routing
# hooks, under its own marker, so either can be installed or removed alone.
# Symlink mode runs the checkout's core through an owned shim copy (the shim
# turns a vanished checkout into silence); copy mode runs an owned core copy.
cw_marker="workflow-skills-context-watch"
cw_shim="$data_home/workflow-skills/context-watch-shim.sh"
cw_runtime="$data_home/workflow-skills/context-watch"
cw_template="$repo_root/plugins/context-watch/hooks/hooks.json"

install_context_watch() {
  local python entry result src="$skills_src/context-watch/scripts"
  if [ "$hooks_mode" = "skip" ] || [ "$context_watch_mode" = "skip" ]; then
    echo "hooks    claude: context-watch skipped; no context-size warnings"
    return 0
  fi
  if plugin_registered claude context-watch; then
    echo "hooks    claude: the context-watch plugin is installed and ships this hook; not adding a duplicate local registration"
    remove_context_watch >/dev/null || true
    return 0
  fi
  python="$(command -v python3 || true)"
  if [ -z "$python" ]; then
    echo "hooks    claude: context-watch NOT installed: python3 is required" >&2
    return 0
  fi
  if [ ! -f "$src/context_watch.py" ] || [ ! -f "$cw_template" ]; then
    echo "hooks    claude: context-watch NOT installed: $src or $cw_template is missing" >&2
    return 0
  fi
  mkdir -p "$(dirname "$cw_shim")"
  cp "$src/context-watch-shim.sh" "$cw_shim.tmp.$$"
  chmod 755 "$cw_shim.tmp.$$"
  mv "$cw_shim.tmp.$$" "$cw_shim"
  if [ "$mode" = "copy" ]; then
    mkdir -p "$cw_runtime"
    cp "$src/context_watch.py" "$cw_runtime/context_watch.py.tmp.$$"
    mv "$cw_runtime/context_watch.py.tmp.$$" "$cw_runtime/context_watch.py"
    entry="$cw_runtime/context_watch.py"
  else
    rm -rf "$cw_runtime"                # a stale copy from an earlier --copy install
    entry="$src/context_watch.py"
  fi
  result="$(merge_hooks claude install "$python" "$entry" "$cw_marker" "$cw_template" "$cw_shim")"
  echo "hooks    claude: context-watch -> $(hooks_file_for claude) (replaced $result earlier entries)"
  echo "hooks    claude: context-watch has Claude stop past 200k tokens (at once past 400k) and hand you a prompt for a new session; tune or disable in ${XDG_CONFIG_HOME:-~/.config}/workflow-skills/context-watch.conf, or re-run with --no-context-watch"
}

# The opencode-mod Claude Code plugin (claude only): a link (or, with --copy,
# an owned copy) at ~/.claude/skills/opencode-mod, which Claude Code loads as
# opencode-mod@skills-dir in new sessions. A link runs the checkout itself, so
# edits apply without reinstalling, and the mod's engine resolves to this same
# checkout's delegate.sh. Never a plugin install: that would be a cached copy
# and would not change the routing hooks this installer already owns.
mod_src="$repo_root/plugins/opencode-mod"

mod_dest() {
  printf '%s/skills/opencode-mod\n' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
}

# Ours: a link to some workflow-skills checkout's plugins/opencode-mod (its
# repo carries skills/opencode-subagent, or it is gone), or a copy carrying the marker.
mod_owned() {
  local dest="$1" target
  if [ -L "$dest" ]; then
    target="$(readlink "$dest")"
    case "$target" in */plugins/opencode-mod|*/plugins/opencode-mod/) ;; *) return 1 ;; esac
    target="${target%/}"
    # A dangling link (the checkout moved or was deleted) is ours to replace.
    [ ! -e "$target" ] || [ -f "${target%/plugins/opencode-mod}/skills/opencode-subagent/scripts/delegate.sh" ]
    return
  fi
  [ -d "$dest" ] && [ -f "$dest/$runtime_marker" ]
}

install_claude_mod() {
  local dest
  dest="$(mod_dest)"
  if [ "$mod_mode" = "skip" ]; then
    echo "mod      claude: opencode-mod skipped; no opencode-worker / opencode-researcher subagent types"
    return 0
  fi
  if plugin_registered claude opencode-mod; then
    echo "mod      claude: the opencode-mod plugin is installed from a marketplace; not adding a second copy"
    if mod_owned "$dest"; then rm -rf "$dest"; fi
    return 0
  fi
  if [ ! -f "$mod_src/.claude-plugin/plugin.json" ]; then
    echo "mod      claude: opencode-mod NOT installed: $mod_src is missing" >&2
    return 0
  fi
  if { [ -e "$dest" ] || [ -L "$dest" ]; } && ! mod_owned "$dest"; then
    echo "mod      claude: opencode-mod NOT installed: $dest exists and is not managed by workflow-skills" >&2
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  rm -rf "$dest"
  if [ "$mode" = "copy" ]; then
    cp -R "$mod_src" "$dest"
    : > "$dest/$runtime_marker"
    echo "mod      claude: opencode-mod copied -> $dest"
  else
    ln -s "$mod_src" "$dest"
    echo "mod      claude: opencode-mod linked -> $dest"
  fi
  echo "mod      claude: new sessions load it as opencode-mod@skills-dir: subagent types opencode-worker and opencode-researcher; check with /opencode-setup"
}

remove_claude_mod() {
  local dest
  dest="$(mod_dest)"
  if mod_owned "$dest"; then
    rm -rf "$dest"
    echo "mod      claude: removed $dest"
  elif [ -e "$dest" ] || [ -L "$dest" ]; then
    echo "mod      claude: $dest is not managed by workflow-skills; left in place" >&2
  else
    echo "mod      claude: opencode-mod not installed; nothing to remove"
  fi
}

remove_context_watch() {
  local python result
  rm -rf "$cw_shim" "$cw_runtime"
  python="$(command -v python3 || true)"
  [ -n "$python" ] || { echo "hooks    claude: python3 is required to edit $(hooks_file_for claude)" >&2; return 1; }
  [ -f "$(hooks_file_for claude)" ] || { echo "hooks    claude: no context-watch hook to remove"; return 0; }
  result="$(merge_hooks claude remove "$python" "" "$cw_marker" "$cw_template" "$cw_shim")"
  if [ "$result" = "none" ]; then
    echo "hooks    claude: no context-watch hook to remove"
  else
    echo "hooks    claude: removed $result context-watch hook entries from $(hooks_file_for claude); start a new session"
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --agent)
      shift
      add_agent "${1:?--agent requires a name}"
      selected_targets=1
      ;;
    --agents)
      add_agent agents
      selected_targets=1
      ;;
    --all)
      for agent in "${agent_names[@]}"; do
        add_agent "$agent"
      done
      selected_targets=1
      ;;
    --copy)
      mode="copy"
      ;;
    --dir)
      shift
      add_target "${1:?--dir requires a path}"
      selected_targets=1
      ;;
    --list-agents)
      list_agents
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --subagent-permissions)
      subagent_permissions="yes"
      ;;
    --doctor)
      doctor
      exit 0
      ;;
    --no-hooks)
      hooks_mode="skip"
      ;;
    --remove-hooks)
      hooks_mode="remove"
      ;;
    --no-context-watch)
      context_watch_mode="skip"
      ;;
    --remove-context-watch)
      context_watch_mode="remove"
      ;;
    --no-mod)
      mod_mode="skip"
      ;;
    --remove-mod)
      mod_mode="remove"
      ;;
    *) echo "unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

if [ "$selected_targets" -eq 0 ]; then
  add_agent claude
fi

if [ "$hooks_mode" = "remove" ] || [ "$context_watch_mode" = "remove" ] || [ "$mod_mode" = "remove" ]; then
  status=0
  for host in ${selected_hosts[@]+"${selected_hosts[@]}"}; do
    if [ "$hooks_mode" = "remove" ]; then
      case "$host" in claude|codex) remove_hooks "$host" || status=1 ;; esac
    fi
    if [ "$host" = claude ] && { [ "$hooks_mode" = "remove" ] || [ "$context_watch_mode" = "remove" ]; }; then
      remove_context_watch || status=1
    fi
    if [ "$host" = claude ] && { [ "$hooks_mode" = "remove" ] || [ "$mod_mode" = "remove" ]; }; then
      remove_claude_mod || status=1
    fi
  done
  exit "$status"
fi

install_into() {
  local target="$1"
  local dir
  local name
  local dest

  mkdir -p "$target"

  for dir in "$skills_src"/*/; do
    [ -d "$dir" ] || continue
    name="$(basename "$dir")"
    dest="$target/$name"

    rm -rf "$dest"
    if [ "$mode" = "copy" ]; then
      cp -R "$dir" "$dest"
      echo "copied   $name -> $dest"
    else
      ln -s "${dir%/}" "$dest"
      echo "linked   $name -> $dest"
    fi
  done
}

# OpenCode commands are separate from skills, so a skill reaches `/orchestrate`,
# `/compare` or `/frugal` only through a command file. Generate each from its own skill
# body: one source of truth, and the file is rewritten on every install so it
# cannot drift silently. One skill failing does not stop the others.
install_opencode_commands() {
  local name status=0
  local opencode_commands=(orchestrate compare frugal extract-voice my-voice)

  for name in "${opencode_commands[@]}"; do
    install_opencode_command "$name" || status=1
  done
  return "$status"
}

install_opencode_command() {
  local name="$1"
  local dest_dir="$(opencode_config_dir)/commands"
  local src="$skills_src/$name/SKILL.md"
  local dest="$dest_dir/$name.md"
  local marker="Generated by workflow-skills install.sh from skills/$name/SKILL.md"
  local description tmp inner

  [ -f "$src" ] || return 0
  mkdir -p "$dest_dir"

  if [ -e "$dest" ] && ! grep -qF "$marker" "$dest" 2>/dev/null; then
    echo "command  $name NOT installed: $dest exists and is not managed by workflow-skills" >&2
    return 0
  fi

  description="$(awk 'NR==1{next} /^---[[:space:]]*$/{exit} /^description:[[:space:]]*/{sub(/^description:[[:space:]]*/, ""); print; exit}' "$src")"
  if [ -z "$description" ] || [ "${#description}" -lt 3 ]; then
    echo "command  $name NOT installed: $src has no usable description" >&2
    return 1
  fi
  # OpenCode reads this as YAML. Only a quoted single-line scalar is copied;
  # an unquoted value with a colon or a folded block would change meaning.
  case "$description" in
    \'*\')
      inner="${description:1:${#description}-2}"
      inner="$(printf '%s' "$inner" | sed "s/''//g")"
      case "$inner" in
        *"'"*)
          echo "command  $name NOT installed: the description in $src needs its inner single quotes doubled" >&2
          return 1
          ;;
      esac
      ;;
    \"*\")
      inner="${description:1:${#description}-2}"
      case "$inner" in
        *'"'*)
          echo "command  $name NOT installed: the description in $src has an inner double quote; use a single-quoted scalar" >&2
          return 1
          ;;
      esac
      ;;
    *)
      echo "command  $name NOT installed: the description in $src must be a single-line quoted YAML scalar" >&2
      return 1
      ;;
  esac

  tmp="$dest.tmp.$$"
  {
    printf -- '---\n'
    printf '# %s; re-run install.sh after editing the skill.\n' "$marker"
    printf 'description: %s\n' "$description"
    printf -- '---\n\n'
    awk 'NR==1 && $0=="---" { in_fm=1; next } in_fm && $0=="---" { in_fm=0; next } !in_fm' "$src"
  } >"$tmp"
  mv "$tmp" "$dest"
  echo "command  $name -> $dest"
}

# Skills that ship an OpenCode agent definition need it in OpenCode's agent
# directory, otherwise `opencode run --agent NAME` fails (OpenCode 2.x) or
# silently falls back to the unconstrained default agent (1.x).
install_opencode_agents() {
  local dest_dir="$(opencode_config_dir)/agent"
  local src name

  mkdir -p "$dest_dir"
  for src in "$skills_src"/*/agents/*.md; do
    [ -f "$src" ] || continue
    name="$(basename "$src")"
    rm -f "$dest_dir/$name"
    if [ "$mode" = "copy" ]; then
      cp "$src" "$dest_dir/$name"
    else
      ln -s "$src" "$dest_dir/$name"
    fi
    echo "agent    ${name%.md} -> $dest_dir/$name"
  done
}

for target in "${targets[@]}"; do
  install_into "$target"
done

install_runtime
install_compare_runtime
install_voice_runtime
install_path_commands

enforcing=0
for host in ${selected_hosts[@]+"${selected_hosts[@]}"}; do
  case "$host" in
    opencode)
      install_opencode_agents
      install_opencode_commands
      ;;
    claude|codex) install_hooks "$host"; enforcing=1 ;;
  esac
  if [ "$host" = claude ]; then
    install_context_watch
    install_claude_mod
  fi
done
if [ "$enforcing" -eq 0 ]; then
  echo "hooks    native delegation routing is enforced only for --agent claude or --agent codex; not available for these targets"
fi

maybe_setup_permissions() {
  local host="$1"
  local answer
  case "$subagent_permissions" in
    yes) "setup_${host}_permissions" ;;
    ask)
      if [ -t 0 ]; then
        read -r -p "Pre-authorize subagent delegation for $host (writes to its config)? [y/N] " answer
        case "$answer" in
          y|Y|yes) "setup_${host}_permissions" ;;
          *) echo "$host: skipped; re-run with --subagent-permissions to enable later" ;;
        esac
      fi
      ;;
  esac
}

if [ "${#selected_hosts[@]}" -gt 0 ]; then
  for host in "${selected_hosts[@]}"; do
    maybe_setup_permissions "$host"
  done
fi

printf 'Done. Installed into:\n'
printf '  %s\n' "${targets[@]}"
