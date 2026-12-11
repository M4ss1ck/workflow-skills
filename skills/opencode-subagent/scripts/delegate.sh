#!/usr/bin/env bash
# Supervise bounded OpenCode delegations: one Task, one or more Attempts, an
# append-only event history, independent verification, and durable decisions.
#
# Delegating:
#   delegate.sh start  [opts] "<task>"          launch Attempt 1 detached
#   delegate.sh run    [opts] "<task>"          launch and block until it ends
#   delegate.sh retry  TASK --reason R "<fix>"  new Attempt, same session by default
#   delegate.sh resume SESSION_ID "<fix>"       new Attempt on whatever Task owns SESSION_ID
#   delegate.sh cancel TASK [--keep-task] [--keep-session]
#                                              stop the running Attempt; plain cancel also archives its Session
#
# Supervising:
#   delegate.sh status TASK                     current state, no blocking
#   delegate.sh wait   TASK [--poll-timeout S]
#   delegate.sh wait   --any TASK [TASK...]      table; 0 if any is terminal, 3 if none
#   delegate.sh verify TASK [--label L] -- CMD  run + record independent verification
#   delegate.sh decide TASK DECISION --reason R [--keep-session]
#                            accept|retry|reject|cancel|take_over|continue_waiting
#                            terminal decisions archive the Session unless --keep-session
#
# Inspecting:
#   delegate.sh list [--active] [--limit N]     recent Tasks
#   delegate.sh show TASK                       Task + attempts + verifications + events
#   delegate.sh attempts TASK
#   delegate.sh events TASK
#   delegate.sh logs TASK [ATTEMPT] [--stream report|request|raw|stderr|progress|result|meta|changed]
#   delegate.sh recover [--reports-only]        reconcile crashes and restore saved final reports
#   delegate.sh archive [--dry-run]             archive Sessions of finished Tasks and superseded Sessions
#   delegate.sh policy [off|explicit|auto] [--repo]
#   delegate.sh config [--json]                 effective config for this cwd + where it came from
#   delegate.sh config --repo unset KEY         drop a key from the repo config
#   delegate.sh help                            this text
#
# Routing native delegation (see scripts/routing.py):
#   delegate.sh route hook|record|show|doctor|identity
#
# Options:
#   --role worker|researcher worker edits code (default); researcher is read-only
#                            with web access, for research and review
#   --model provider/model   worker model (overrides the configured one; on
#                            retry, a bare retry keeps the Task's model and an
#                            explicit --model replaces it for later retries)
#   --cwd DIR                working tree for the worker
#   --resume SESSION_ID      continue a session (start/run)
#   --link / --no-link       force or skip a linked Session for this launch
#                            (start/run, retry --new-session); overrides
#                            OPENCODE_SUBAGENT_LINK. --link fails (exit 2)
#                            when nothing is linkable
#   --new-session            retry without reusing the Task's OpenCode session (the old one is archived)
#   --keep-session           decide/cancel: keep the Session visible instead of archiving it at finish
#   --reason TEXT            why the supervisor is doing this (required: retry/reject/take_over)
#   --label TEXT             name a verification run
#   --timeout SECS           hard kill after SECS (default 1800)
#   --poll-timeout SECS      how long `wait` blocks before reporting RUNNING
#   --stall-seconds SECS     provider silence that ends a wait early (default 300)
#   --no-stall-return        block for the full poll timeout even if it looks stalled
#   --save-default           persist --model as the configured worker model
#   --repo                   write the repo config (<repo>/.workflow-skills/subagents.conf)
#                            instead of the global one
#   --full                   print the worker report in full, untruncated
#   --reports-only           recover saved final reports without crash reconciliation
#   --dry-run                archive: list Sessions that would be archived, patch none
#   --json                   machine-readable output
#   link-status              would a launch here link? (key, parent env,
#                            service, OpenCode version; --json)
#   --launched-by NAME       start/run: record who launched the Task (default: shell)
#   --agent-id ID            start/run: the launcher's agent id (Claude Code mod)
#
# Exit codes: 0 finished  1 verification failed  2 usage/config  3 still running
#             4 incomplete turn (resume it)  5 still running but stalled
#             124 timeout  127 missing or unsupported CLI  130 cancelled
#
# Requires OpenCode 2.x (checked on every launch); 1.x is not supported.
#
# Legacy forms still accepted: `delegate.sh [opts] "<task>"` and `delegate.sh --wait TASK`.
set -euo pipefail

provider="opencode"
role=""
agent_name="workflow-worker"
model_key="OPENCODE_SUBAGENT_MODEL"
research_model_key="OPENCODE_SUBAGENT_RESEARCH_MODEL"
policy_key="OPENCODE_SUBAGENT_DELEGATION_POLICY"
retention_key="OPENCODE_SUBAGENT_RETENTION_DAYS"
raw_retention_key="OPENCODE_SUBAGENT_RAW_RETENTION_DAYS"
default_policy="explicit"
default_retention_days=90
default_raw_retention_days=7
state_root="${XDG_STATE_HOME:-$HOME/.local/state}/workflow-skills/subagents"
conf_file="${XDG_CONFIG_HOME:-$HOME/.config}/workflow-skills/subagents.conf"
# Per-repo config: the nearest <dir>/.workflow-skills/subagents.conf between the
# Task's tree and its worktree root (see config_cwd / repo_conf_lookup).
repo_conf_rel=".workflow-skills/subagents.conf"
readonly_key="OPENCODE_SUBAGENT_READONLY_AGENTS"
default_readonly_agents="*-reviewer *-explorer"
# Resolve our own path through symlinks: the script is reachable as
# ~/.local/bin/opencode-delegate and as a symlinked skills directory, and
# dirname of the *invocation* path would look for orchestration.sh next to the
# link instead of next to the script.
self_path="${BASH_SOURCE[0]}"
while [ -L "$self_path" ]; do
  self_link="$(readlink "$self_path")"
  case "$self_link" in
    /*) self_path="$self_link" ;;
    *)  self_path="$(dirname "$self_path")/$self_link" ;;
  esac
done
self_path="$(cd "$(dirname "$self_path")" && pwd)/$(basename "$self_path")"
skill_dir="$(cd "$(dirname "$self_path")/.." && pwd)"
if [ -n "${OPENCODE_CONFIG_DIR:-}" ]; then
  agent_dir="$OPENCODE_CONFIG_DIR/agent"
else
  agent_dir="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/agent"
fi
watch_filter='.part.text? // empty'

model=""
cwd=""
resume=""
spec=""
hard_timeout=1800
save_default=0
wait_job=""
poll_timeout=300
poll_interval="${DELEGATE_POLL_INTERVAL:-5}"
stall_threshold="${DELEGATE_STALL_THRESHOLD:-}"
stall_key="OPENCODE_SUBAGENT_STALL_SECONDS"
# Linked Sessions: auto (link to the calling OpenCode session when it exists on
# the background service) or off (always standalone).
link_key="OPENCODE_SUBAGENT_LINK"
default_link="auto"
# --link (on) / --no-link (off) for one launch; empty follows the key.
link_flag=""
default_stall_seconds=300
# What --stall-seconds/the env asked for, kept before the conf fills it in, so
# `config` can report a flag's value as such.
stall_cli=""
no_stall_return=0
wait_any=0
report_full=0
wait_returned="poll_timeout"
runner_attemptdir=""
json_out=0
reason=""
label=""
launched_by="shell"
launch_agent_id=""
stream="report"
new_session=0
only_active=0
limit=20
keep_task=0
keep_session=0
dry_run=0
reports_only=0
skip_decision=0
task_id=""
task_dir=""
positionals=()
# Repo config: --repo writes the repo file instead of the global one.
repo_write=0
repo_conf_file=""
repo_conf_resolved=0
repo_conf_dir=""
_config_cwd=""

# Native delegation routing (hooks and supervisors) never touches Tasks, the
# worker model or OpenCode: dispatch before any of that is parsed or prepared.
if [ "${1:-}" = "route" ]; then
  shift
  python="${OPENCODE_DELEGATE_PYTHON:-python3}"
  if ! command -v "$python" >/dev/null 2>&1; then
    if [ "${1:-}" = "hook" ]; then
      # No interpreter means no router: fail closed for delegation calls only.
      payload="$(cat)"
      # The event key, never the bare word, with whitespace stripped so any formatting matches.
      case "$(printf '%s' "$payload" | tr -d '[:space:]')" in
        *'"hook_event_name":"PreToolUse"'*)
          printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"opencode-subagent routing cannot run: its Python interpreter was not found. Native delegation stays blocked; run opencode-delegate route doctor. If this was a review, do not review your own work instead: tell the user no independent review ran."}}' ;;
      esac
      exit 0
    fi
    die_route="ERROR: routing needs Python 3 ($python not found; set OPENCODE_DELEGATE_PYTHON)"
    echo "$die_route" >&2
    exit 2
  fi
  exec "$python" "$skill_dir/scripts/routing.py" "$@"
fi

# shellcheck source=skills/opencode-subagent/scripts/orchestration.sh
. "$skill_dir/scripts/orchestration.sh"

# The header block, however long it grows: everything up to the first line of code.
usage() { sed -n '2,/^set -euo/p' "$self_path" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "ERROR: $1" >&2; exit "${2:-2}"; }

op=""
case "${1:-}" in
  start|run|retry|resume|status|wait|cancel|verify|decide|list|show|attempts|events|logs|recover|archive|policy|config|link-status)
    op="$1"; shift ;;
  help) usage; exit 0 ;;
esac

while [ "$#" -gt 0 ]; do
  case "$1" in
    --model)        shift; model="${1:?--model requires a value}" ;;
    --role)         shift; role="${1:?--role requires worker or researcher}" ;;
    --cwd)          shift; cwd="${1:?--cwd requires a path}" ;;
    --resume)       shift; resume="${1:?--resume requires a session id}" ;;
    --new-session)  new_session=1 ;;
    --link)         link_flag=on ;;
    --no-link)      link_flag=off ;;
    --reason)       shift; reason="${1:?--reason requires text}" ;;
    --label)        shift; label="${1:?--label requires text}" ;;
    --launched-by)  shift; launched_by="${1:?--launched-by requires a name}" ;;
    --agent-id)     shift; launch_agent_id="${1:?--agent-id requires an id}" ;;
    --stream)       shift; stream="${1:?--stream requires a name}" ;;
    --timeout)      shift; hard_timeout="${1:?--timeout requires seconds}" ;;
    --save-default) save_default=1 ;;
    --repo)         repo_write=1 ;;
    --wait)         shift; wait_job="${1:?--wait requires a task id}" ;;
    --poll-timeout) shift; poll_timeout="${1:?--poll-timeout requires seconds}" ;;
    --stall-seconds) shift; stall_threshold="${1:?--stall-seconds requires seconds}" ;;
    --no-stall-return) no_stall_return=1 ;;
    --any)          wait_any=1 ;;
    --full)         report_full=1 ;;
    --limit)        shift; limit="${1:?--limit requires a number}" ;;
    --active)       only_active=1 ;;
    --all)          only_active=0 ;;
    --keep-task)    keep_task=1 ;;
    --keep-session) keep_session=1 ;;
    --dry-run)      dry_run=1 ;;
    --reports-only) reports_only=1 ;;
    --json)         json_out=1 ;;
    --__run)        shift; runner_attemptdir="${1:?internal flag requires an attempt dir}" ;;
    -h|--help)      usage; exit 0 ;;
    --)             shift; while [ "$#" -gt 0 ]; do positionals+=("$1"); shift; done; break ;;
    --*)            die "unknown option: $1" ;;
    *)              positionals+=("$1") ;;
  esac
  shift
done

# ---------------------------------------------------------------- configuration

# The directory whose repo config applies: the Task's tree when it is known
# (--cwd, or the Task's own cwd for retry/resume), else the caller's.
config_cwd() {
  local d
  if [ -n "$_config_cwd" ]; then printf '%s\n' "$_config_cwd"; return 0; fi
  d="$cwd"
  if [ -z "$d" ] && [ -n "$task_dir" ] && [ -f "$task_dir/task.json" ]; then
    d="$(json_read "$task_dir/task.json" '.cwd // ""')"
    [ "$d" != "null" ] || d=""
  fi
  if [ -z "$d" ]; then
    # The caller's directory is only a placeholder until a Task is resolved
    # (retry runs from anywhere but must read the Task's repo config).
    ( cd "$PWD" && pwd -P ) 2>/dev/null || printf '%s\n' "$PWD"
    return 0
  fi
  _config_cwd="$(cd "$d" 2>/dev/null && pwd -P)" || _config_cwd="$d"
  printf '%s\n' "$_config_cwd"
}

# Walk up from DIR to TOP inclusive: the nearest config file wins.
walk_up_conf() {
  local d="$1" top="$2"
  while :; do
    if [ -f "$d/$repo_conf_rel" ]; then printf '%s\n' "$d/$repo_conf_rel"; return 0; fi
    [ "$d" != "$top" ] || return 1
    d="$(dirname "$d")"
    case "$d" in "$top"|"$top"/*) ;; *) return 1 ;; esac
  done
}

# The repo config that applies to DIR, or nothing when DIR is not inside a work
# tree. A linked worktree with no file of its own falls back to the main
# worktree's, at the same path relative to the root.
repo_conf_lookup() {
  local dir top git_dir common main_top rel start found
  dir="$(cd "$1" 2>/dev/null && pwd -P)" || return 0
  top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || return 0
  if found="$(walk_up_conf "$dir" "$top")"; then printf '%s\n' "$found"; return 0; fi

  git_dir="$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null || true)"
  common="$(git -C "$dir" rev-parse --git-common-dir 2>/dev/null || true)"
  [ -n "$git_dir" ] && [ -n "$common" ] || return 0
  case "$common" in
    /*) ;;
    *) common="$dir/$common" ;;
  esac
  common="$(cd "$common" 2>/dev/null && pwd -P)" || return 0
  [ "$common" != "$git_dir" ] || return 0
  main_top="$(dirname "$common")"
  rel="${dir#"$top"}"
  start="$main_top$rel"
  [ -d "$start" ] || start="$main_top"
  walk_up_conf "$start" "$main_top" || true
}

# Cached per lookup directory: ops resolve the stall threshold before retry and
# resume load the Task's cwd, and that earlier lookup must not stick.
repo_conf() {
  local dir
  dir="$(config_cwd)"
  if [ "$repo_conf_resolved" -eq 0 ] || [ "$dir" != "$repo_conf_dir" ]; then
    repo_conf_file="$(repo_conf_lookup "$dir")"
    repo_conf_dir="$dir"
    repo_conf_resolved=1
  fi
  [ -z "$repo_conf_file" ] || printf '%s\n' "$repo_conf_file"
  return 0
}

# The keys a repo file may override. Retention is global only: the state store is.
conf_overridable() {
  case "$1" in
    "$policy_key"|"$model_key"|"$research_model_key"|"$readonly_key"|"$stall_key"|"$link_key") return 0 ;;
  esac
  return 1
}

# The file that supplies KEY: the repo config for overridable keys, then the
# global config, else nothing. Presence is what counts, so a key set to an empty
# value in a repo file still overrides the global one.
conf_get_from() {
  local file
  if conf_overridable "$1"; then
    file="$(repo_conf)"
    if [ -n "$file" ] && grep -q "^$1=" "$file"; then printf '%s\n' "$file"; return 0; fi
  fi
  if [ -f "$conf_file" ] && grep -q "^$1=" "$conf_file"; then printf '%s\n' "$conf_file"; fi
  return 0
}

conf_get() {
  local file
  file="$(conf_get_from "$1")"
  [ -n "$file" ] || return 0
  sed -n "s/^$1=//p" "$file" | tail -1
}

conf_set_in() {
  local file="$1" key="$2"
  mkdir -p "$(dirname "$file")"
  {
    if [ -f "$file" ]; then grep -v "^$key=" "$file" || true; fi
    echo "$key=$3"
  } >"$file.tmp"
  mv "$file.tmp" "$file"
}

conf_set() { conf_set_in "$conf_file" "$1" "$2"; }

# Writes go to the nearest repo file between this config's cwd and the current
# worktree root, else that root. Reads keep the linked-worktree fallback, so a
# write never lands in another worktree's file.
repo_conf_target() {
  local dir top
  dir="$(config_cwd)"
  top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || return 1
  if walk_up_conf "$dir" "$top"; then return 0; fi
  printf '%s\n' "$top/$repo_conf_rel"
}

repo_conf_set() {
  local target dir
  target="$(repo_conf_target)" \
    || die "--repo needs a git work tree: $(config_cwd) is not inside one"
  dir="$(dirname "$target")"
  mkdir -p "$dir"
  [ -f "$dir/.gitignore" ] || printf '*\n' >"$dir/.gitignore"
  conf_set_in "$target" "$1" "$2"
  repo_conf_resolved=0
}

repo_conf_unset() {
  local target
  target="$(repo_conf_target)" || return 0
  [ -f "$target" ] || return 0
  { grep -v "^$1=" "$target" || true; } >"$target.tmp"
  mv "$target.tmp" "$target"
  repo_conf_resolved=0
}

conf_number() {
  local value
  value="$(conf_get "$1")"
  case "$value" in
    ''|*[!0-9]*) echo "$2" ;;
    *) echo "$value" ;;
  esac
}

# --stall-seconds wins, then the legacy env var, then the conf, then the default.
# One variable, so `wait` and the liveness JSON can never disagree.
resolve_stall_threshold() {
  case "$stall_threshold" in
    ''|*[!0-9]*) stall_threshold="$(conf_number "$stall_key" "$default_stall_seconds")" ;;
  esac
}

resolve_policy() {
  local value source
  value="$(conf_get "$policy_key")"
  value="${value:-$default_policy}"
  case "$value" in
    off|explicit|auto) echo "$value" ;;
    *)
      source="$(conf_get_from "$policy_key")"
      die "invalid $policy_key in ${source:-$conf_file}: $value (want off|explicit|auto)"
      ;;
  esac
}

# A role is one OpenCode agent definition. A Task keeps its role for life:
# retry and resume read it back from task.json, so a correction cannot quietly
# hand a read-only research Task to the editing worker or the reverse.
role_agent() {
  case "$1" in
    worker)     echo "workflow-worker" ;;
    researcher) echo "workflow-researcher" ;;
    *)          return 1 ;;
  esac
}

agent_role() {
  case "$1" in
    workflow-worker)     echo "worker" ;;
    workflow-researcher) echo "researcher" ;;
    *)                   return 1 ;;
  esac
}

set_role() {
  role="${1:-worker}"
  agent_name="$(role_agent "$role")" || die "invalid --role: $role (want worker|researcher)"
}

# The role a Task was created with. Tasks from before roles existed are workers.
task_role() {
  local agent
  agent="$(json_read "$1/task.json" '.agent // "workflow-worker"')"
  agent_role "$agent" || die "task $(basename "$1") uses an unknown agent: $agent"
}

# The role of the newest Task, finished or not, that owns an OpenCode session.
# A resumed session keeps its role even when its Task is long closed.
session_role() {
  local d agent="" newest=""
  for d in "$state_root"/task_*/; do
    [ -f "${d}task.json" ] || continue
    [ "$(json_read "${d}task.json" '.session_id')" = "$1" ] || continue
    if [ -z "$newest" ] || [ "${d}task.json" -nt "$newest" ]; then
      newest="${d}task.json"
      agent="$(json_read "$newest" '.agent // "workflow-worker"')"
    fi
  done
  [ -n "$agent" ] || return 0
  agent_role "$agent" || die "session $1 belongs to a Task with an unknown agent: $agent"
}

# A launch that resumes a session inherits the role that session ran with.
inherit_session_role() {
  local owner
  [ -n "$resume" ] || return 0
  owner="$(session_role "$resume")"
  [ -n "$owner" ] || return 0
  [ -z "$role_flag" ] || [ "$role_flag" = "$owner" ] \
    || die "session $resume ran the $owner role; start a new session for --role $role_flag"
  set_role "$owner"
}

# --model wins, then the configured model for the role (the researcher falls
# back to the worker model). Never inherit OpenCode's own default: this skill
# exists to run a specific cheap model, not whatever is global.
resolve_model() {
  if [ -z "$model" ] && [ "$role" = "researcher" ]; then model="$(conf_get "$research_model_key")"; fi
  if [ -z "$model" ]; then model="$(conf_get "$model_key")"; fi
  [ -n "$model" ] || die "no worker model: pass --model provider/model, or save one with --model provider/model --save-default (conf: $conf_file)"
}

# OpenCode 2.x refuses an unknown --agent outright (1.x silently fell back to
# its unconstrained default agent), so the definition has to be on disk before
# we launch. OpenCode reads agents from its global config dir: OPENCODE_CONFIG_DIR
# when set, else XDG_CONFIG_HOME/opencode, else ~/.config/opencode.
ensure_agent() {
  local agent_src="$skill_dir/agents/$agent_name.md" agent_dest="$agent_dir/$agent_name.md"
  [ -f "$agent_src" ] || die "worker agent definition missing: $agent_src"
  if [ ! -f "$agent_dest" ] || ! cmp -s "$agent_src" "$agent_dest"; then
    mkdir -p "$agent_dir"
    cp "$agent_src" "$agent_dest.tmp"
    mv "$agent_dest.tmp" "$agent_dest"
  fi
}

# Retention favours the audit trail over the transient bulk. Orchestration
# history (task.json, events, requests, reports, verifications, decisions) is
# kept for RETENTION_DAYS; the large provider streams are dropped much sooner.
prune_state() {
  local keep_days raw_days d state
  keep_days="$(conf_number "$retention_key" "$default_retention_days")"
  raw_days="$(conf_number "$raw_retention_key" "$default_raw_retention_days")"
  for d in "$state_root"/task_*/; do
    [ -f "${d}task.json" ] || continue
    state="$(json_read "${d}task.json" '.state')"
    case "$state" in accepted|rejected|cancelled|taken_over) ;; *) continue ;; esac
    find "${d}attempts" -mindepth 2 -maxdepth 2 -type f \
      \( -name 'raw.jsonl' -o -name 'provider-progress.json' -o -name 'provider-baseline.json' -o -name 'git-before.txt' -o -name 'git-after.txt' \) \
      -mtime "+$raw_days" -delete 2>/dev/null || true
    if find "${d}task.json" -mtime "+$keep_days" -print -quit 2>/dev/null | grep -q .; then
      rm -rf "${d%/}"
    fi
  done
}

# ------------------------------------------------------------------- job output

print_watch() {
  local dir="$1"
  echo "WATCH: tail -f $dir/raw.jsonl | jq -r '$watch_filter'"
  echo "STATUS: bash $skill_dir/scripts/delegate.sh status $(basename "$(dirname "$(dirname "$dir")")")"
  echo "PROGRESS: cat $dir/provider-progress.json"
  echo "REPORT: cat $dir/worker-report.txt"
  echo "PROVIDER_REPORT: cat $dir/worker-report.txt"
  echo "RESULT: cat $dir/result.json"
}

# ------------------------------------------------------- provider (OpenCode) IO
# OpenCode 2.x only. 1.x is not supported: its `opencode db` and `run --dir`
# are gone in 2.x, and the 2.x event stream has no closing step_finish.
#
# An unlinked Task runs as `opencode run --standalone`: a private server inside
# the runner's process group, so the wrapper never starts or depends on the
# background service, and a timeout or cancel that kills the process group
# ends the turn with it.
#
# A linked Task (see "linked Sessions" below) never uses --standalone: its
# Session is a child of the calling session, and OpenCode wakes the parent in
# the server process that ran the child. Run through a private server, that
# wake starts inside the worker's server and is aborted when it exits (the
# parent's turn ends with finish: error, verified on 2.4.6). So run, export and
# every API call for a linked Session go to the server that hosts the parent
# (--server, see resolve_host_server), which need not be the background
# service: OpenChamber hosts its chats in its own server. On 2.4.6, killing the
# `opencode run` client also aborted the turn on the server, so the
# process-group kill still stops a linked worker.
#
# oc_flags carries the choice: (--standalone) for unlinked Tasks, svc_flags
# (--server <host>) for linked ones; use_task_server sets both from the Task.
#
# Session state is read back with `opencode session export` on the same
# server. The export is the provider's own record: every query is best-effort
# and the caller falls back to the CLI event stream when an export fails or its
# shape drifts.

oc_flags=(--standalone)

opencode_min_major=2
opencode_cli_version=""

opencode_version() {
  opencode --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true
}

# An unsupported CLI is infrastructure, not a worker outcome: refuse before a
# Task exists rather than let it surface later as a silent no_report.
require_supported_opencode() {
  local version major
  version="$(opencode_version)"
  [ -n "$version" ] \
    || die "could not read the OpenCode version from 'opencode --version'; this skill needs OpenCode $opencode_min_major.x — run scripts/install.sh --doctor" 127
  major="${version%%.*}"
  [ "$major" -ge "$opencode_min_major" ] \
    || die "OpenCode $version is not supported: this skill needs OpenCode $opencode_min_major.x or newer (upgrade with: opencode upgrade)" 127
  opencode_cli_version="$version"
}

# 2.x writes its first stream event only once the model starts answering, so a
# slow first response would leave a cancelled attempt without a session id.
# The session exists from launch, under the title build_cmd gave it.
provider_session_by_title() {
  opencode session list --standalone --format json -n 20 2>/dev/null \
    | jq -r --arg t "$1" '[.[]? | select(.title? == $t) | .id? // empty] | first // empty' 2>/dev/null || true
}

provider_export() {
  opencode session export ${oc_flags[@]+"${oc_flags[@]}"} "$1" 2>/dev/null
}

# ------------------------------------------------------- linked Sessions
# Inside a chat hosted by OpenCode (OpenChamber, TUI, web) OPENCODE_SESSION_ID
# names the calling session. Under OPENCODE_SUBAGENT_LINK=auto the Task's
# Session is created as its child on the background service: it nests under
# the chat, streams live, and each finished Attempt wakes the parent with the
# worker's last reply as a background-result message. Otherwise, or when the
# parent is unknown to the service, the Task runs standalone and records why.
#
# Invariant: a Session created with a parentID is never run, exported or
# archived through --standalone (the parent's wake would die with the private
# server). Linked Sessions are not archived when the Task settles: like
# OpenChamber's own subagents they stay visible under the chat that ran them.

link_mode="standalone"
link_reason=""
link_parent=""
# The server that hosts the parent session (link_server) and the flags that
# reach it (svc_flags). Empty flags mean the background service: Tasks linked
# before host discovery recorded no server_url.
link_server=""
svc_flags=()

set_link_server() {
  link_server="$1"
  if [ -n "$1" ]; then svc_flags=(--server "$1"); else svc_flags=(); fi
}

use_task_server() {
  if [ "$(json_read "$1/task.json" '.server // "standalone"' 2>/dev/null)" = "service" ]; then
    set_link_server "$(json_read "$1/task.json" '.server_url // ""' 2>/dev/null)"
    oc_flags=(${svc_flags[@]+"${svc_flags[@]}"})
  else
    oc_flags=(--standalone)
  fi
}

task_linked() {
  [ "$(json_read "$1/task.json" '.link // "standalone"' 2>/dev/null)" = "linked" ]
}

valid_session_id() {
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
}

# The Session object for ID on the background service, or failure.
provider_service_session() {
  local out
  valid_session_id "$1" || return 1
  out="$(opencode api ${svc_flags[@]+"${svc_flags[@]}"} session.get --param "sessionID=$1" 2>/dev/null)" || return 1
  printf '%s' "$out" | jq -ce '.data // . | select(type == "object" and .id != null)' 2>/dev/null
}

# provider_create_linked PARENT TITLE TASK_ID -> the new child's id.
# permissions is always the empty list: a child otherwise inherits the parent
# session's rules, and an "always allow" granted to the chat would loosen the
# worker's or the researcher's own rules.
provider_create_linked() {
  local payload out model_ref=null
  if [ "${model#*/}" != "$model" ]; then
    model_ref="$(jq -cn --arg p "${model%%/*}" --arg m "${model#*/}" '{providerID: $p, id: $m}')"
  fi
  payload="$(jq -cn --arg parent "$1" --arg title "$2" --arg agent "$agent_name" \
    --argjson model "$model_ref" --arg task "$3" \
    '{parentID: $parent, title: $title, agent: $agent, model: $model, permissions: [],
      metadata: {workflow_skills: {skill: "opencode-subagent", task_id: $task}}}')"
  out="$(opencode api ${svc_flags[@]+"${svc_flags[@]}"} session.create --data "$payload" 2>/dev/null)" || return 1
  printf '%s' "$out" | jq -re '(.data // .) | .id // empty' 2>/dev/null
}

# A child is created at its parent's location (location is ignored with a
# parentID), so move it into the Task's tree and read it back. Returns
# non-zero unless the Session now reports exactly that directory.
link_session_to_tree() {
  local dir="$1" sid="$2" tree="$3" got ok=false
  opencode api ${svc_flags[@]+"${svc_flags[@]}"} session.move --param "sessionID=$sid" \
    --data "$(jq -cn --arg d "$tree" '{directory: $d}')" >/dev/null 2>&1 || true
  got="$(provider_service_session "$sid" | jq -r '.location.directory // .directory // ""' 2>/dev/null || true)"
  if [ -n "$got" ] && { [ "$got" = "$tree" ] \
    || [ "$(cd "$got" 2>/dev/null && pwd -P)" = "$(cd "$tree" 2>/dev/null && pwd -P)" ]; }; then
    ok=true
  fi
  event_append "$dir" session_moved \
    "$(jq -c -n --arg s "$sid" --arg d "$tree" --arg g "$got" --argjson ok "$ok" \
      '{session_id: $s, directory: $d, observed: (if $g == "" then null else $g end), ok: $ok}')"
  [ "$ok" = true ]
}

# Linked Sessions need OpenCode 2.4 on the CLI and the host server:
# session.create with a parentID and session.move, through `opencode api`.
link_min_version="2.4"

opencode_supports_link() {
  local v="$1" maj min
  maj="${v%%.*}"; min="${v#*.}"; min="${min%%.*}"
  case "$maj$min" in ''|*[!0-9]*) return 1 ;; esac
  [ "$maj" -gt 2 ] || { [ "$maj" -eq 2 ] && [ "$min" -ge 4 ]; }
}

# probe_service ID -> found | not_found | unreachable. Any HTTP reply (404 for
# an unknown id, 400 for a malformed one, verified on 2.4.6) proves the service
# answered; no reply at all (refused, timed out) means it is out of reach.
probe_service() {
  local out err rc=0
  err="$(mktemp)"
  # Bounded: a CLI that cannot reach its service may try to start one and hang.
  if command -v timeout >/dev/null 2>&1; then
    out="$(timeout "${OPENCODE_SUBAGENT_PROBE_TIMEOUT:-15}" opencode api ${svc_flags[@]+"${svc_flags[@]}"} session.get --param "sessionID=$1" 2>"$err")" || rc=$?
  else
    out="$(opencode api ${svc_flags[@]+"${svc_flags[@]}"} session.get --param "sessionID=$1" 2>"$err")" || rc=$?
  fi
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '.data // . | select(type == "object" and .id != null)' >/dev/null 2>&1; then
    rm -f "$err"; echo found; return 0
  fi
  out="$out $(cat "$err")"; rm -f "$err"
  case "$out" in *NotFound*|*"HTTP "[1-5][0-9][0-9]*) echo not_found ;; *) echo unreachable ;; esac
}

# The server hosting the calling chat. Every OpenCode server on a machine
# shares one session database, so any of them answers session.get for the
# parent; only the server that hosts it wakes it and shows the child live
# (OpenChamber runs its own server beside the background service). The host
# is the nearest ancestor of this shell that listens on a TCP port and knows
# the parent: OpenCode runs the bash tool inside the server process.
# OPENCODE_SUBAGENT_SERVER names it explicitly instead.
listen_ports() {
  if command -v ss >/dev/null 2>&1; then
    ss -ltnpH 2>/dev/null | awk -v p="pid=$1," 'index($0, p) { n = split($4, a, ":"); print a[n] }'
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -a -p "$1" -iTCP -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n.*:\([0-9][0-9]*\)$/\1/p'
  fi
}

discover_host_server() {
  local pid="$PPID" hops=0 port
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null && [ "$hops" -lt 32 ]; do
    for port in $(listen_ports "$pid" | sort -un); do
      set_link_server "http://127.0.0.1:$port"
      if [ "$(probe_service "$OPENCODE_SESSION_ID")" = found ]; then echo "$link_server"; return 0; fi
    done
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"; hops=$((hops + 1))
  done
  return 1
}

# Sets link_server/svc_flags in this shell; call it directly, never in $(...).
resolve_host_server() {
  local url=""
  if [ -n "${OPENCODE_SUBAGENT_SERVER:-}" ]; then url="$OPENCODE_SUBAGENT_SERVER"
  elif valid_session_id "${OPENCODE_SESSION_ID:-}"; then url="$(discover_host_server || true)"
  fi
  set_link_server "$url"
}

# The host server's version, from the CLI's mismatch warning; none means the
# server matches the CLI.
host_server_version() {
  local v
  v="$(opencode api ${svc_flags[@]+"${svc_flags[@]}"} session.get --param "sessionID=$1" 2>&1 >/dev/null \
    | sed -n 's/.*has version \([0-9][0-9.]*\).*/\1/p' | head -1)"
  echo "${v:-${opencode_cli_version:-$(opencode_version)}}"
}

# Why a new Session here cannot be linked, or nothing when it can. Run
# resolve_host_server first.
link_unavailable_reason() {
  local v="${opencode_cli_version:-$(opencode_version)}"
  opencode_supports_link "$v" || { echo unsupported_opencode; return 0; }
  [ -n "${OPENCODE_SESSION_ID:-}" ] || { echo no_parent_env; return 0; }
  valid_session_id "$OPENCODE_SESSION_ID" || { echo parent_not_found; return 0; }
  [ -n "$link_server" ] || { echo host_not_found; return 0; }
  case "$(probe_service "$OPENCODE_SESSION_ID")" in
    found) ;;
    not_found) echo parent_not_found; return 0 ;;
    *) echo service_unreachable; return 0 ;;
  esac
  opencode_supports_link "$(host_server_version "$OPENCODE_SESSION_ID")" || echo unsupported_opencode
}

# The effective setting: the --link/--no-link flag, else the key, validated.
link_setting() {
  local setting source
  case "$link_flag" in on) echo auto; return 0 ;; off) echo off; return 0 ;; esac
  setting="$(conf_get "$link_key")"
  setting="${setting:-$default_link}"
  case "$setting" in
    auto|off) echo "$setting" ;;
    *)
      source="$(conf_get_from "$link_key")"
      die "invalid $link_key in ${source:-$conf_file}: $setting (want auto|off)"
      ;;
  esac
}

# Decide link_mode/link_reason/link_parent for a new Session. Under off (key or
# --no-link) nothing is attempted or recorded; under --link a fallback is a
# usage error naming the reason, never a silent standalone run.
resolve_link() {
  local setting
  link_mode="standalone"; link_reason=""; link_parent=""
  setting="$(link_setting)" || exit 2
  [ "$setting" = auto ] || return 0
  resolve_host_server
  link_reason="$(link_unavailable_reason)"
  if [ -n "$link_reason" ]; then
    [ "$link_flag" != on ] \
      || die "--link: this launch cannot be linked: $link_reason (see: delegate.sh link-status)"
    return 0
  fi
  link_mode="linked"
  link_parent="$OPENCODE_SESSION_ID"
}

do_link_status() {
  local value src setting version supported=false parent_env=false service="not_checked" reason="" would=false server_version=""
  IFS=$'\x1f' read -r value src <<<"$(config_entry "$link_key" "$default_link")"
  setting="$(link_setting)" || exit 2
  if command -v opencode >/dev/null 2>&1; then version="$(opencode_version)"; else version=""; fi
  ! opencode_supports_link "$version" || supported=true
  [ -z "${OPENCODE_SESSION_ID:-}" ] || parent_env=true
  if [ "$setting" = off ]; then
    reason="off"
  else
    resolve_host_server
    reason="$(link_unavailable_reason)"
    case "$reason" in
      '') would=true; service=reachable ;;
      service_unreachable) service=unreachable ;;
      parent_not_found) service=reachable_parent_not_found ;;
      host_not_found) service=host_not_found ;;
      unsupported_opencode) [ -z "$link_server" ] || { service=reachable; supported=false; } ;;
    esac
    [ -z "$link_server" ] || server_version="$(host_server_version "$OPENCODE_SESSION_ID")"
  fi
  if [ "$json_out" -eq 1 ]; then
    jq -n --arg k "$link_key" --arg v "$value" --arg s "${src:-default}" --arg f "$link_flag" \
      --argjson pe "$parent_env" --arg svc "$service" --arg ver "$version" --argjson sup "$supported" \
      --arg min "$link_min_version" --argjson w "$would" --arg r "$reason" --arg url "$link_server" --arg sv "$server_version" \
      '{key: $k, value: $v, source: $s, flag: (if $f == "" then null else $f end),
        parent_env: $pe, service: $svc, server: (if $url == "" then null else $url end),
        server_version: (if $sv == "" then null else $sv end),
        opencode_version: (if $ver == "" then null else $ver end), min_version: $min, version_ok: $sup,
        would_link: $w, reason: (if $r == "" then null else $r end)}'
  else
    if [ "$would" = true ]; then echo "link: linked (new Sessions nest under $OPENCODE_SESSION_ID)"
    else echo "link: standalone ($reason)"; fi
    echo "$link_key: $value (${src:-default})$(case "$link_flag" in on) echo ", overridden by --link" ;; off) echo ", overridden by --no-link" ;; esac)"
    echo "OPENCODE_SESSION_ID: $([ "$parent_env" = true ] && echo set || echo unset)"
    echo "service: $service${link_server:+ ($link_server${server_version:+, $server_version})}"
    echo "opencode: ${version:-not found} (linked needs >= $link_min_version)"
  fi
}

# Record the link decision on a fresh Task (caller holds the lock).
record_link() {
  local dir="$1" server=standalone
  [ "$link_mode" != linked ] || server=service
  task_update "$dir" '.link = $l | .server = $s
      | .server_url = (if $s == "service" and $u != "" then $u else null end)
      | .parent_session_id = (if $p == "" then null else $p end)
      | .link_fallback_reason = (if $r == "" then null else $r end)' \
    --arg l "$link_mode" --arg s "$server" --arg u "$link_server" --arg p "$link_parent" --arg r "$link_reason"
  if [ -n "$link_reason" ]; then
    event_append "$dir" link_fallback "$(jq -c -n --arg r "$link_reason" '{reason: $r}')"
  fi
}

# Create a linked child for the Task in DIR under PARENT, titled TITLE, and
# record it. Prints the id; fails when the service refuses the create.
create_linked_session() {
  local dir="$1" parent="$2" title="$3" sid
  sid="$(provider_create_linked "$parent" "$title" "$(basename "$dir")")" && valid_session_id "$sid" || return 1
  # linked_sessions outlives a later retry --no-link: those ids are never
  # archived and never touched through --standalone.
  task_update "$dir" '.session_id = $s | .linked_sessions = ((.linked_sessions // []) + [$s] | unique)' --arg s "$sid"
  event_append "$dir" session_linked \
    "$(jq -c -n --arg s "$sid" --arg p "$parent" '{session_id: $s, parent_session_id: $p, server: "service"}')"
  printf '%s\n' "$sid"
}

# The Session never reached the Task's tree: no worker may run in it. Fail the
# Attempt as infrastructure and archive the stray child on the service.
fail_linked_move() {
  local dir="$1" adir="$2" sid="$3" tree="$4"
  attempt_write_result "$adir" "$sid" "" \
    "ERROR: linked session $sid could not be moved into $tree; no worker was launched" \
    1 failed session_move_failed repair_infrastructure
  attempt_finalize "$dir" "$(basename "$adir")" >/dev/null
  if provider_set_archived "$sid" true; then
    event_append "$dir" session_archived \
      "$(jq -c -n --arg s "$sid" '{session_id: $s, root_session_id: $s, reason: "move_failed"}')"
  else
    event_append "$dir" session_archive_failed \
      "$(jq -c -n --arg s "$sid" '{session_id: $s, root_session_id: $s, archived: true, reason: "move_failed"}')"
  fi
}

# ---------------------------------------------------- stopping linked workers
# Killing the client does not always end a linked worker's turn: the turn runs
# in the shared service. So every stop of a linked Task (cancel, hard timeout,
# a runner found dead) also asks the service to interrupt the Session.
# Best-effort: `false` is a normal answer (nothing was running), and a failure
# warns on stderr and records an event but never changes the stop's outcome.
# Standalone Tasks never call it.

# provider_interrupt_session SID -> prints true|false, or fails.
provider_interrupt_session() {
  local out got
  valid_session_id "$1" || return 1
  out="$(opencode api ${svc_flags[@]+"${svc_flags[@]}"} session.interrupt --param "sessionID=$1" 2>/dev/null)" || return 1
  got="$(printf '%s' "$out" | jq -r 'if type == "object" and has("data") then .data else . end | if type == "object" then .interrupted else . end
    | if type == "boolean" then tostring else empty end' 2>/dev/null)"
  case "$got" in true|false) echo "$got" ;; *) return 1 ;; esac
}

# interrupt_linked_session TASKDIR SID REASON. Safe with or without the lock.
interrupt_linked_session() {
  local dir="$1" sid="$2" reason="$3" got
  task_linked "$dir" && [ -n "$sid" ] && [ "$sid" != "null" ] || return 0
  use_task_server "$dir"
  if got="$(provider_interrupt_session "$sid")"; then
    event_append "$dir" session_interrupted \
      "$(jq -c -n --arg s "$sid" --argjson i "$got" --arg r "$reason" '{session_id: $s, interrupted: $i, reason: $r}')" || true
  else
    echo "WARNING: could not interrupt linked session $sid on the OpenCode service ($reason); it may still be running" >&2
    event_append "$dir" session_interrupt_failed \
      "$(jq -c -n --arg s "$sid" --arg r "$reason" '{session_id: $s, reason: $r}')" || true
  fi
  return 0
}

# A connection failure in a linked client's stderr: the service went away.
service_lost_in() {
  grep -qiE 'unable to connect|ECONNREFUSED|ECONNRESET|socket hang up|connection (refused|reset)|fetch failed' "$1" 2>/dev/null
}

# Called by reconcile_task (under the Task lock) for an Attempt whose runner is
# gone without a result. Prints CLASS|ACTION.
linked_attempt_lost() {
  local dir="$1" sid
  if ! task_linked "$dir"; then echo "interrupted|inspect_diff"; return 0; fi
  use_task_server "$dir"
  sid="$(json_read "$dir/task.json" '.session_id // ""')"
  if [ -z "$sid" ] || [ "$(probe_service "$sid")" != "found" ]; then
    echo "service_unavailable|retry_new_session"; return 0
  fi
  # The service outlived the runner: its turn may still be editing.
  interrupt_linked_session "$dir" "$sid" recover
  echo "interrupted|inspect_diff"
}

# ------------------------------------------------------- session archiving
# A finished Task's Session leaves the default lists in the TUI and in
# OpenChamber but stays resumable and exportable by id: archive is a reversible
# flag patched through the API, never a delete. There is no `session archive`
# CLI subcommand on 2.x yet, so the patch goes through `opencode api`. Patch
# and unpatch use the method+path form (verified on 2.4.6). Child listing must
# use the operation-id form: the method+path form ignores --param parentID and
# returns every session. Core archive does not cascade to child sessions, so
# descendants are patched one by one.
#
# Every archive call is best-effort: settling a Task must never fail because
# of list hygiene. Failures warn on stderr and record an event; the explicit
# `archive` operation retries them later.

provider_set_archived() {
  local id="$1" value="$2"
  case "$id" in
    ''|*[!A-Za-z0-9_-]*) return 1 ;;
  esac
  opencode api ${oc_flags[@]+"${oc_flags[@]}"} patch "/api/session/$id" --data "{\"archived\":$value}" >/dev/null 2>/dev/null
}

provider_child_sessions() {
  local out
  out="$(opencode api ${oc_flags[@]+"${oc_flags[@]}"} session.list --param "parentID=$1" 2>/dev/null)" || return 1
  printf '%s' "$out" | jq -r '.data[]? | .id? // empty' 2>/dev/null || true
}

session_listing_failures=""
session_tree_result=()
session_archive_ok=0
session_archive_fail=0

# Fill session_tree_result with ROOT plus every descendant, breadth-first,
# each id once. Ids whose child listing failed land in
# session_listing_failures (one per line) so the caller can surface them
# instead of mistaking failure for "no children". Populating a global array
# rather than stdout keeps both results in the caller's shell: a command
# substitution would run this in a subshell and discard the failures list.
session_tree_ids() {
  local root="$1" id child seen=" " children=""
  local queue=("$root")
  session_tree_result=()
  session_listing_failures=""
  while [ "${#queue[@]}" -gt 0 ]; do
    id="${queue[0]}"
    queue=("${queue[@]:1}")
    case "$seen" in *" $id "*) continue ;; esac
    seen="$seen$id "
    session_tree_result+=("$id")
    children="$(provider_child_sessions "$id")" \
      || session_listing_failures="$session_listing_failures"$'\n'"$id"
    while IFS= read -r child; do
      [ -n "$child" ] || continue
      case "$seen" in *" $child "*) ;; *) queue+=("$child") ;; esac
    done <<<"$children"
  done
}

# Patch one Session (and, unless TREE=0, its descendants) to the archived
# state VALUE, recording an event per Session and counting outcomes in
# session_archive_ok/session_archive_fail. Returns non-zero if anything failed,
# including a child listing that could not be read.
set_session_archived() {
  local dir="$1" root="$2" value="$3" tree="${4:-1}"
  local id failed_id rc=0 event_type verb
  session_listing_failures=""
  if [ "$value" = true ]; then event_type=session_archived; verb=archive
  else event_type=session_unarchived; verb=unarchive; fi
  # A linked Session stays visible under the chat that launched it.
  if task_linked "$dir" || jq -e --arg s "$root" '(.linked_sessions // []) | index($s)' "$dir/task.json" >/dev/null 2>&1; then
    event_append "$dir" session_archive_skipped \
      "$(jq -c -n --arg session_id "$root" --argjson archived "$value" \
        '{session_id: $session_id, archived: $archived, reason: "linked"}')"
    return 0
  fi
  if [ "$tree" = 1 ]; then session_tree_ids "$root"; else session_tree_result=("$root"); fi
  for id in "${session_tree_result[@]+"${session_tree_result[@]}"}"; do
    if provider_set_archived "$id" "$value"; then
      session_archive_ok=$((session_archive_ok + 1))
      event_append "$dir" "$event_type" \
        "$(jq -c -n --arg session_id "$id" --arg root_session_id "$root" \
          '{session_id: $session_id, root_session_id: $root_session_id}')"
    else
      rc=1
      session_archive_fail=$((session_archive_fail + 1))
      echo "WARN: could not $verb session $id" >&2
      event_append "$dir" session_archive_failed \
        "$(jq -c -n --arg session_id "$id" --arg root_session_id "$root" --argjson archived "$value" \
          '{session_id: $session_id, root_session_id: $root_session_id, archived: $archived}')"
    fi
  done
  while IFS= read -r failed_id; do
    [ -n "$failed_id" ] || continue
    rc=1
    session_archive_fail=$((session_archive_fail + 1))
    echo "WARN: could not list child sessions of $failed_id; descendants may stay visible" >&2
    event_append "$dir" session_archive_failed \
      "$(jq -c -n --arg session_id "$failed_id" --arg root_session_id "$root" --argjson archived "$value" \
        '{session_id: $session_id, root_session_id: $root_session_id, archived: $archived, reason: "child_listing_failed"}')"
  done <<<"$session_listing_failures"
  return $rc
}

# Every Session id a Task has used: the current one plus each Attempt result's.
task_session_ids() {
  local dir="$1" f
  {
    json_read "$dir/task.json" '.session_id // ""' 2>/dev/null || true
    for f in "$dir"/attempts/*/result.json; do
      [ -f "$f" ] || continue
      jq -r '.session_id // ""' "$f" 2>/dev/null || true
    done
  } | awk 'NF && !seen[$0]++'
}

# Archive every Session of a finished Task, unless the supervisor kept them
# visible with --keep-session. Callers do not hold the Task lock here.
archive_finished_task_sessions() {
  local dir="$1" id rc=0 ids
  [ "$(json_read "$dir/task.json" '.keep_session // false')" = "true" ] && return 0
  ids="$(task_session_ids "$dir")"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    set_session_archived "$dir" "$id" true || rc=1
  done <<<"$ids"
  return $rc
}

# The assistant message ids a session already holds, so a resumed attempt can
# tell its own turn from the ones before it.
provider_baseline() {
  local session="$1" out="$2" exported
  exported="$(provider_export "$session")" || return 1
  printf '%s' "$exported" | jq -c '[.messages[]? | .id? // empty]' >"$out.tmp" 2>/dev/null \
    || { rm -f "$out.tmp"; return 1; }
  mv "$out.tmp" "$out"
}

# provider_turn EXPORT_FILE BASELINE_FILE -> one JSON object describing the
# messages this attempt added:
#   verdict  final (last assistant finished with "stop") | incomplete (it never
#            finished, or stopped between tool steps / on an error) | unknown
#            (a finish value this wrapper does not know: drift, not proof) |
#            none (no assistant message yet)
#   idle     OpenCode recorded the session idle after that message
#   report   the text of that message; cost  the sum over the new messages
provider_turn() {
  jq -c --slurpfile base "$2" '
    ($base[0] // []) as $b
    | [.messages[]? | select((.id? // "") as $id | any($b[]; . == $id) | not)] as $new
    | ([$new | to_entries[] | select(.value.type? == "assistant")] | last) as $last
    | ($last.value.finish? // "") as $finish
    | {
        verdict: (if $last == null then "none"
                  elif $finish == "stop" then "final"
                  elif ($finish == "" or $finish == "tool-calls" or $finish == "error") then "incomplete"
                  else "unknown" end),
        finish: (if $finish == "" then null else $finish end),
        idle: ($last != null and any($new | to_entries[]; .key > $last.key and .value.type? == "idle")),
        report: (if $last == null then ""
                 else [$last.value.content[]? | select(.type? == "text") | .text? // empty] | join("\n\n") end),
        cost: ([$new[] | select(.type? == "assistant") | .cost? // empty | numbers] | if length == 0 then null else add end)
      }' "$1" 2>/dev/null
}

# provider-progress.json: the newest 100 things the session recorded, newest
# first, one row per message content item. time_created is the provider's own
# timestamp (ms), which is what liveness reads; the file is replaced only on
# change, so its mtime means "the worker did something", not "the poller ran".
snapshot_provider_progress() {
  local dir="$1" export_file="$2"
  local tmp="$dir/provider-progress.json.tmp"
  if jq -c '
      [.messages[]? as $m
       | (if (($m.content? // []) | length) == 0 then [{}] else $m.content end)[]
       | {time_created: (.time.completed? // .time.ran? // .time.created? // $m.time.completed? // $m.time.created? // null),
          message_id: $m.id,
          type: (.type? // $m.type),
          tool: (.name? // null),
          status: (.state.status? // null),
          text: ((.text? // (if $m.type == "user" then $m.text? else null end)) | if type == "string" then .[0:2000] else null end)}]
      | sort_by(.time_created // 0) | reverse | .[0:100]' "$export_file" >"$tmp" 2>/dev/null; then
    # Some live 2.x exports contain no messages until the CLI exits. Keep the
    # stream-derived snapshot in that case instead of replacing it with [].
    if [ "$(jq 'length' "$tmp")" -eq 0 ] && [ -s "$dir/provider-progress.json" ] \
      && [ "$(jq 'length' "$dir/provider-progress.json")" -gt 0 ]; then
      rm -f "$tmp"
      return 0
    fi
    if cmp -s "$tmp" "$dir/provider-progress.json"; then
      rm -f "$tmp"
    else
      mv "$tmp" "$dir/provider-progress.json"
    fi
  else
    rm -f "$tmp"
  fi
}

# The JSONL stream is available even when the session export is empty during a
# long turn. Keep its latest events in the same shape as export progress.
snapshot_stream_progress() {
  local dir="$1" raw="$2" tmp="$1/provider-progress.json.tmp"
  [ -s "$raw" ] || return 0
  if tail -n 200 "$raw" | jq -cR 'fromjson? // empty' | jq -cs '
      [.[] | {time_created: (.timestamp // null),
             message_id: (.part.messageID? // null),
             type: (.part.type? // .type),
             tool: (.part.tool? // null),
             status: (.part.state.status? // null),
             text: (if (.part.text? | type) == "string" then .part.text[0:2000] else null end)}]
      | sort_by(.time_created // 0) | reverse | .[0:100]' >"$tmp" 2>/dev/null; then
    if [ "$(jq 'length' "$tmp")" -gt 0 ]; then
      if cmp -s "$tmp" "$dir/provider-progress.json"; then rm -f "$tmp"; else mv "$tmp" "$dir/provider-progress.json"; fi
    else
      rm -f "$tmp"
    fi
  else
    rm -f "$tmp"
  fi
}

# The last line of a live stream is routinely half-written: parse line by line
# and skip what does not parse.
stream_events() {
  jq -cR 'fromjson? // empty' "$1" 2>/dev/null || true
}

stream_session() {
  stream_events "$1" | jq -rs '[.[] | .sessionID? // empty | select(. != "")] | first // empty' 2>/dev/null || true
}

# The 2.x stream emits step_start / text / tool_use per step and a step_finish
# only between tool steps, never after the closing text. So the CLI-stream
# report is the text of the last step, trusted only when that step ran no tool
# and hit no error. This is the fallback when the export is unavailable.
stream_final_report() {
  stream_events "$1" | jq -rs '
    ([to_entries[] | select(.value.type? == "step_start") | .key] | last // -1) as $s
    | .[($s + 1):] as $step
    | if any($step[]; .type? == "tool_use" or .type? == "error") then empty
      else ([$step[] | select(.type? == "text") | .part.text? // empty] | if length == 0 then empty else add end)
      end' 2>/dev/null || true
}

# .part.cost is per step, not cumulative. 2.x reports it only for tool steps,
# so this under-counts a finished turn: the export's per-message costs win.
stream_cost() {
  stream_events "$1" | jq -rs '[.[] | select(.type? == "step_finish") | .part.cost? // empty | numbers]
                              | if length == 0 then empty else add end' 2>/dev/null || true
}

# Provider errors arrive in the stream in 2.x, not on stderr.
stream_errors() {
  stream_events "$1" | jq -r 'select(.type? == "error") | .error.message? // .error.data.message? // (.error | tostring)' 2>/dev/null || true
}

# ------------------------------------------------------------------ changed files
# Best-effort: the worktree diff between launch and finish. A file that was
# already dirty in the same way before the run is invisible here, so this is a
# hint for the supervisor's review, not an audit log.

git_porcelain() {
  git -C "$1" status --porcelain --untracked-files=all 2>/dev/null || true
}

record_changed_files() {
  local dir="$1" work="$2"
  : >"$dir/changed-files.txt"
  [ -f "$dir/git-before.txt" ] || return 0
  git_porcelain "$work" >"$dir/git-after.txt"
  comm -13 <(sort "$dir/git-before.txt") <(sort "$dir/git-after.txt") 2>/dev/null \
    | cut -c4- | sed 's/.* -> //' | sort -u >"$dir/changed-files.txt" || : >"$dir/changed-files.txt"
}

# --------------------------------------------------------------------- runner

# 2.x has no --dir: a new session takes the client's working directory (the
# runner cds into the Task's tree first), and a resumed session keeps the
# directory it was created in.
# A new session is titled after its Task and Attempt, which also makes it
# findable before the stream's first event (see provider_session_by_title).
build_cmd() {
  cmd=(opencode run ${oc_flags[@]+"${oc_flags[@]}"} --format json --agent "$agent_name" --model "$model")
  if [ -n "$resume" ]; then
    cmd+=(--session "$resume")
  else
    cmd+=(--title "$session_title")
  fi
}

run_with_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$hard_timeout" "$@"
  else
    "$@"
  fi
}

do_run() {
  local dir="$runner_attemptdir"
  local tdir attempt work
  tdir="$(cd "$dir/../.." && pwd)"
  attempt="$(basename "$dir")"
  work="${cwd:-$PWD}"
  local session="" cost report turn verdict turn_report turn_cost
  local baseline="$dir/provider-baseline.json" export_file="$dir/provider-export.json.tmp"
  local baseline_ready=0 runner_pid="" provider_complete=0 exit_code announced_session=0
  local work_ok=1 raw_size last_size=-1 tick=0
  local transport worker class action session_title linked=0 service_lost=0 misses=0
  session_title="$agent_name $(basename "$tdir")/$attempt"
  printf '%s\n' "${BASHPID:-$$}" >"$dir/pid"
  persist_process_identity "$dir/process.json" "${BASHPID:-$$}"
  use_task_server "$tdir"
  if task_linked "$tdir"; then linked=1; fi

  stop_provider() {
    local i
    if [ -n "$runner_pid" ]; then
      kill -TERM -- "-$runner_pid" 2>/dev/null || kill -TERM "$runner_pid" 2>/dev/null || true
      for i in {1..10}; do
        kill -0 "$runner_pid" 2>/dev/null || break
        sleep 0.1
      done
      kill -KILL -- "-$runner_pid" 2>/dev/null || kill -KILL "$runner_pid" 2>/dev/null || true
      wait "$runner_pid" 2>/dev/null || true
    fi
    exit 130
  }
  trap stop_provider TERM INT

  build_cmd
  # The runner is its own detached process: entering the tree here is how a
  # new 2.x session learns its directory.
  cd "$work" 2>/dev/null || work_ok=0

  # A fresh session holds nothing before this attempt. A resumed one needs its
  # prior messages recorded first, or an earlier turn's final answer would read
  # as this attempt's.
  if [ -z "$resume" ]; then
    echo '[]' >"$baseline"
    baseline_ready=1
  elif [ "$work_ok" -eq 1 ] && provider_baseline "$resume" "$baseline"; then
    baseline_ready=1
  fi

  # Publish the session as soon as it exists: a supervisor that cancels or
  # crashes mid-attempt still needs an id to resume from.
  announce_session() {
    [ "$announced_session" -eq 0 ] || return 0
    announced_session=1
    lock_acquire "$tdir"
    if [ "$(json_read "$tdir/task.json" '.current_attempt')" != "$attempt" ] \
      || task_is_terminal "$tdir" || [ -f "$dir/result.json" ]; then
      lock_release
      return 0
    fi
    task_update "$tdir" '.session_id = $session' --arg session "$1"
    event_append "$tdir" session_discovered \
      "$(jq -c -n --arg attempt "$attempt" --arg session "$1" --argjson reused "$([ -n "$resume" ] && echo true || echo false)" \
        '{attempt: $attempt, session_id: $session, reused: $reused}')"
    lock_release
  }

  # Export, snapshot progress, and describe this attempt's turn. Fails when the
  # export does, leaving the caller on the stream alone.
  read_turn() {
    provider_export "$1" >"$export_file" || { rm -f "$export_file"; return 1; }
    snapshot_provider_progress "$dir" "$export_file"
    turn="$(provider_turn "$export_file" "$baseline")"
    rm -f "$export_file"
    [ -n "$turn" ]
  }

  set +e
  if [ "$work_ok" -eq 0 ]; then
    printf 'ERROR: working tree not found or not accessible: %s\n' "$work" >"$dir/stderr.log"
    exit_code=1
  elif command -v setsid >/dev/null 2>&1; then
    if command -v timeout >/dev/null 2>&1; then
      setsid timeout "$hard_timeout" "${cmd[@]}" "$spec" >"$dir/raw.jsonl" 2>"$dir/stderr.log" &
    else
      setsid "${cmd[@]}" "$spec" >"$dir/raw.jsonl" 2>"$dir/stderr.log" &
    fi
    runner_pid=$!
    printf '%s\n' "$runner_pid" >"$dir/provider.pid"
    persist_process_identity "$dir/provider-process.json" "$runner_pid"
    session="$resume"
    if [ -n "$session" ]; then announce_session "$session"; fi

    # Each export boots a private server, so read one when the stream moved,
    # and otherwise every sixth poll: often enough to catch a final answer
    # whose CLI never exits, cheap enough to leave running for half an hour.
    while kill -0 "$runner_pid" 2>/dev/null; do
      # A linked worker lives in the shared service: if the service dies, the
      # Attempt ends now as infrastructure instead of waiting for a stall.
      # Two misses in a row, so one slow probe does not kill a healthy worker.
      if [ "$linked" -eq 1 ] && [ -n "$session" ]; then
        if [ "$(probe_service "$session")" = "unreachable" ]; then misses=$((misses + 1)); else misses=0; fi
      fi
      if [ "$misses" -ge 2 ]; then
        service_lost=1
        kill -TERM -- "-$runner_pid" 2>/dev/null || kill -TERM "$runner_pid" 2>/dev/null || true
        sleep 0.5
        kill -KILL -- "-$runner_pid" 2>/dev/null || true
        wait "$runner_pid" 2>/dev/null
        break
      fi
      if [ -z "$session" ]; then
        session="$(stream_session "$dir/raw.jsonl")"
        [ -n "$session" ] || session="$(provider_session_by_title "$session_title")"
        if [ -n "$session" ]; then announce_session "$session"; fi
      fi
      if [ -n "$session" ] && [ "$baseline_ready" -eq 1 ]; then
        raw_size="$(wc -c <"$dir/raw.jsonl" 2>/dev/null || echo 0)"
        tick=$((tick + 1))
        if [ "$raw_size" != "$last_size" ] || [ "$tick" -ge 6 ]; then
          last_size="$raw_size"
          tick=0
          snapshot_stream_progress "$dir" "$dir/raw.jsonl"
          if read_turn "$session" \
            && [ "$(jq -r '.verdict' <<<"$turn")" = "final" ] \
            && [ "$(jq -r '.idle' <<<"$turn")" = "true" ]; then
            provider_complete=1
            kill -TERM -- "-$runner_pid" 2>/dev/null || true
            wait "$runner_pid" 2>/dev/null
            break
          fi
        fi
      fi
      # Until the session is known a cancel has nothing to resume from: look
      # again soon rather than after a full poll interval.
      if [ -z "$session" ] && [ "$poll_interval" -gt 1 ] 2>/dev/null; then sleep 1; else sleep "$poll_interval"; fi
    done

    if [ "$provider_complete" -eq 1 ]; then
      exit_code=0
    elif [ "$service_lost" -eq 1 ]; then
      exit_code=1
    else
      wait "$runner_pid"
      exit_code=$?
    fi
  else
    run_with_timeout "${cmd[@]}" "$spec" >"$dir/raw.jsonl" 2>"$dir/stderr.log" &
    runner_pid=$!
    printf '%s\n' "$runner_pid" >"$dir/provider.pid"
    persist_process_identity "$dir/provider-process.json" "$runner_pid"
    wait "$runner_pid"
    exit_code=$?
  fi
  set -e
  runner_pid=""

  if [ -n "$resume" ]; then session="$resume"; fi
  [ -n "${session:-}" ] || session="$(stream_session "$dir/raw.jsonl")"
  [ -n "$session" ] || [ "$work_ok" -eq 0 ] || session="$(provider_session_by_title "$session_title")"
  [ -z "$session" ] || announce_session "$session"
  cost="$(stream_cost "$dir/raw.jsonl")"
  report="$(stream_final_report "$dir/raw.jsonl")"
  local stream_done=0
  [ -z "$report" ] || stream_done=1

  # The export is the provider's own record of how the turn ended: it wins
  # over the stream whenever it can be read and was baselined.
  if [ -n "$session" ] && [ "$baseline_ready" -eq 1 ] && read_turn "$session"; then
    verdict="$(jq -r '.verdict' <<<"$turn")"
    turn_report="$(jq -r '.report' <<<"$turn")"
    turn_cost="$(jq -r '.cost // empty' <<<"$turn")"
    [ -z "$turn_cost" ] || cost="$turn_cost"
    case "$verdict" in
      final)
        provider_complete=1
        if [ -n "$turn_report" ] && { ! printf '%s\n' "$report" | grep -Eq '^[[:space:]]*STATUS:[[:space:]]*(DONE|DONE_WITH_CONCERNS|BLOCKED)[[:space:]]*$' \
          || printf '%s\n' "$turn_report" | grep -Eq '^[[:space:]]*STATUS:[[:space:]]*(DONE|DONE_WITH_CONCERNS|BLOCKED)[[:space:]]*$'; }; then
          report="$turn_report"
        fi
        ;;
    esac
  fi

  # The CLI process can exit just before its last JSONL write becomes visible.
  # Give a successful turn a short bounded chance to publish its STATUS block.
  if [ "$exit_code" -eq 0 ] && ! printf '%s\n' "$report" \
    | grep -Eq '^[[:space:]]*STATUS:[[:space:]]*(DONE|DONE_WITH_CONCERNS|BLOCKED)[[:space:]]*$'; then
    for _ in {1..15}; do
      sleep 0.2
      turn_report="$(stream_final_report "$dir/raw.jsonl")"
      if printf '%s\n' "$turn_report" \
        | grep -Eq '^[[:space:]]*STATUS:[[:space:]]*(DONE|DONE_WITH_CONCERNS|BLOCKED)[[:space:]]*$'; then
        report="$turn_report"
        stream_done=1
        break
      fi
    done
    if [ "$stream_done" -eq 0 ] && [ -n "$session" ] && [ "$baseline_ready" -eq 1 ] && read_turn "$session"; then
      turn_report="$(jq -r '.report' <<<"$turn")"
      if printf '%s\n' "$turn_report" \
        | grep -Eq '^[[:space:]]*STATUS:[[:space:]]*(DONE|DONE_WITH_CONCERNS|BLOCKED)[[:space:]]*$'; then
        report="$turn_report"
        provider_complete=1
      fi
    fi
  fi

  snapshot_stream_progress "$dir" "$dir/raw.jsonl"

  if [ "$exit_code" -eq 0 ] && [ "$provider_complete" -eq 0 ] && [ "$stream_done" -eq 0 ]; then
    exit_code=4
    report="${report}"$'\n\n'"ERROR: OpenCode exited before producing a provider-final response. Resume this session."
  fi

  if [ -z "$report" ]; then
    report="$(stream_errors "$dir/raw.jsonl"; tail -c 2000 "$dir/stderr.log"; tail -c 2000 "$dir/raw.jsonl")"
  fi
  printf '%s\n' "$report" >"$dir/worker-report.txt"
  record_changed_files "$dir" "$work"

  case "$exit_code" in
    0)   transport="finished" ;;
    4)   transport="incomplete" ;;
    124) transport="timeout" ;;
    130) transport="cancelled" ;;
    *)   transport="failed" ;;
  esac
  worker="$(parse_worker_report "$dir/worker-report.txt" | jq -r '.worker')"
  stream_errors "$dir/raw.jsonl" >"$dir/provider-errors.log"
  [ -s "$dir/provider-errors.log" ] || rm -f "$dir/provider-errors.log"
  IFS='|' read -r class action <<<"$(classify_attempt "$exit_code" "$worker" "$session" "$dir/stderr.log" "$dir/provider-errors.log")"
  if [ "$linked" -eq 1 ] && [ "$provider_complete" -eq 0 ]; then
    case "$exit_code" in
      0|4|124|130) ;;
      *) if [ "$service_lost" -eq 1 ] || service_lost_in "$dir/stderr.log" \
           || { [ -n "$session" ] && [ "$(probe_service "$session")" = "unreachable" ]; }; then
           service_lost=1
           class=service_unavailable; action=retry_new_session
         fi ;;
    esac
    if [ "$service_lost" -eq 1 ]; then
      printf '%s\n' "ERROR: the OpenCode service went away while this linked worker ran. Retry once it is back (delegate.sh link-status)." >>"$dir/worker-report.txt"
      lock_acquire "$tdir"
      event_append "$tdir" service_lost "$(jq -c -n --arg a "$attempt" --arg s "${session:-}" '{attempt: $a, session_id: $s}')"
      lock_release
    elif [ "$exit_code" -eq 124 ]; then
      interrupt_linked_session "$tdir" "$session" timeout
    fi
  fi

  lock_acquire "$tdir"
  if [ ! -f "$dir/result.json" ]; then
    attempt_write_result "$dir" "${session:-}" "${cost:-}" "" "$exit_code" "$transport" "$class" "$action"
    attempt_finalize "$tdir" "$attempt" >/dev/null
  fi
  lock_release
  trap - TERM INT
}

# ------------------------------------------------------------------ resolution

require_task() {
  local id="${1:-}"
  [ -n "$id" ] || die "missing task id (see: delegate.sh list)"
  if ! task_exists "$id" && ! legacy_job_exists "$id" && valid_session_id "$id"; then
    # A Session id addresses the one Task that ever used it (current or
    # superseded). None or several is a usage error naming the matches.
    local d matches=""
    for d in "$state_root"/task_*/; do
      [ -f "${d}task.json" ] || continue
      task_session_ids "${d%/}" | grep -qxF -- "$id" || continue
      matches="${matches:+$matches }$(basename "${d%/}")"
    done
    case "$matches" in
      '') die "unknown task or session: $id (looked in $state_root; see: delegate.sh list)" ;;
      *' '*) die "session $id belongs to several tasks: $matches; address one by task id" ;;
    esac
    id="$matches"
  fi
  if task_exists "$id"; then
    task_id="$id"
    task_dir="$state_root/$id"
    # The Task's own repo config decides its stall threshold, not the caller's:
    # dispatch resolved it before task_dir was known. A flag or env value wins.
    if [ -z "$stall_cli" ]; then
      stall_threshold=""
      resolve_stall_threshold
    fi
    return 0
  fi
  if legacy_job_exists "$id"; then
    task_id="$id"
    task_dir="$state_root/$id"
    return 1
  fi
  die "unknown task: $id (looked in $state_root; see: delegate.sh list)"
}

# The pre-Task layout had no task.json. Read those directories, clearly labelled,
# rather than deleting them or pretending they are Tasks.
legacy_emit() {
  local dir="$state_root/$task_id" st code
  st="$(cat "$dir/status" 2>/dev/null || echo "running")"
  code="${st##* }"
  case "$code" in ''|*[!0-9]*) code=3 ;; esac
  if [ "$json_out" -eq 1 ]; then
    jq -n --arg id "$task_id" --arg state "${st%% *}" --arg dir "$dir" --argjson code "$code" \
      --rawfile report "$([ -f "$dir/result.txt" ] && echo "$dir/result.txt" || echo /dev/null)" \
      '{task_id: $id, job_id: $id, legacy: true, state: $state, exit_code: $code,
        state_dir: $dir, report: $report,
        note: "pre-Task job directory; no attempt/event history exists for it"}'
  else
    echo "LEGACY JOB: $task_id (pre-Task layout; no attempt or event history)"
    cat "$dir/result.txt" 2>/dev/null || echo "STATE: ${st%% *}"
  fi
  exit "$code"
}

task_exit_code() {
  local dir="$1" state current
  state="$(task_state "$dir")"
  [ "$state" != "cancelled" ] || { echo 130; return 0; }
  current="$(json_read "$dir/task.json" '.current_attempt')"
  if [ -z "$current" ] || [ "$current" = "null" ]; then echo 0; return 0; fi
  if [ ! -f "$dir/attempts/$current/result.json" ]; then echo 3; return 0; fi
  json_read "$dir/attempts/$current/result.json" '.exit_code // 0'
}

attempt_running() {
  local dir="$1" current
  current="$(json_read "$dir/task.json" '.current_attempt')"
  [ -n "$current" ] && [ "$current" != "null" ] || return 1
  [ ! -f "$dir/attempts/$current/result.json" ] || return 1
  return 0
}

# ------------------------------------------------------------------ operations

# The most recent thing the worker actually did, for the one-line RUNNING
# report. Prefers the provider's own rows; falls back to the CLI stream.
attempt_partial_cost() {
  stream_cost "$1/raw.jsonl"
}

attempt_activity() {
  local dir="$1" act=""
  act="$(jq -r 'map(select((.text // .tool) != null)) | .[0]
                | if . == null then empty
                  elif .tool then "tool " + .tool + (if .status then " (" + .status + ")" else "" end)
                  else (.text | gsub("\\s+"; " ")) end' \
        "$dir/provider-progress.json" 2>/dev/null || true)"
  if [ -z "$act" ]; then
    act="$(grep -o '"text":"[^"]*"' "$dir/raw.jsonl" 2>/dev/null | tail -1 | cut -c9- | tr -d '"' || true)"
  fi
  [ -n "$act" ] || return 0
  printf '%.200s' "$act"
}

emit_status() {
  local code
  lock_acquire "$task_dir"
  if [ "$json_out" -eq 1 ]; then json_status "$task_dir" | jq --arg why "$wait_returned" --argjson stall "${stall_threshold:-null}" \
      --arg act "$(attempt_running "$task_dir" && attempt_activity "$task_dir/attempts/$(json_read "$task_dir/task.json" '.current_attempt')")" \
      '.wait_returned = $why | .stall_threshold_seconds = $stall | .activity = (if $act == "" then null else $act end)'; else
    local adir
    if attempt_running "$task_dir"; then
      adir="$task_dir/attempts/$(json_read "$task_dir/task.json" '.current_attempt')"
      attempt_liveness "$adir" | jq -r \
        --arg why "$wait_returned" \
        --arg act "$(attempt_activity "$adir")" \
        --arg cost "$(attempt_partial_cost "$adir")" \
        '"RUNNING (elapsed \(.elapsed_seconds)s, idle \(.idle_seconds // "?")s, alive=\(.process_alive), possibly_stalled=\(.possibly_stalled), returned=\($why)\(if $cost == "" then "" else ", cost $" + $cost end))"
         + (if $act == "" then "" else "\nLAST: " + $act end)'
      render_status "$task_dir"
    else
      render_status "$task_dir"
    fi
  fi
  code="$(task_exit_code "$task_dir")"
  # A stalled return must not look like an ordinary poll timeout: exit 3 tells
  # the supervisor to poll again, which here would spin until the hard timeout.
  if [ "$code" -eq 3 ] && [ "$wait_returned" = "stalled" ]; then code=5; fi
  lock_release
  exit "$code"
}

do_status() {
  require_task "${positionals[0]:-$wait_job}" || legacy_emit
  emit_status
}

provider_process_alive() {
  local pid
  pid="$(attempt_provider_pid "$1")"
  [ -n "$pid" ] || return 0
  if [ -f "$1/provider-process.json" ]; then
    process_identity_alive "$1/provider-process.json" "$pid"
  else
    kill -0 "$pid" 2>/dev/null
  fi
}

# A provider error event in the stream. Read with grep, not jq: the last line of
# a live stream is routinely half-written.
attempt_stream_error() {
  grep -q '"type":"error"' "$1/raw.jsonl" 2>/dev/null
}

# One row per Task, so a supervisor watching several does not poll each in turn.
# The process exit answers only "is there anything to look at yet"; the per-Task
# disposition is in the table, because several Tasks have no single exit code.
do_wait_any() {
  local ids=("${positionals[@]}") id dir any=0 line
  [ "${#ids[@]}" -gt 0 ] || die "wait --any requires at least one task id"
  for id in "${ids[@]}"; do
    task_exists "$id" || die "unknown task: $id (see: delegate.sh list)"
    linked_result_notice "$state_root/$id"
  done
  local end=$((SECONDS + poll_timeout))
  while :; do
    any=0
    for id in "${ids[@]}"; do
      attempt_running "$state_root/$id" || { any=1; break; }
    done
    [ "$any" -eq 0 ] || break
    [ "$SECONDS" -lt "$end" ] || break
    sleep "$poll_interval"
  done

  if [ "$json_out" -eq 1 ]; then
    { for id in "${ids[@]}"; do json_status "$state_root/$id"; done; } | jq -s .
  else
    printf '%-34s %-20s %-10s %-6s %8s %8s\n' TASK STATE WORKER EXIT ELAPSED IDLE
    for id in "${ids[@]}"; do
      dir="$state_root/$id"
      line="$(json_status "$dir" | jq -r '[.task_id, .task_state, (.outcome.worker // "-"),
              ((.exit_code // "-")|tostring), ((.elapsed_seconds // 0)|tostring),
              ((.liveness.idle_seconds // "-")|tostring)] | @tsv')"
      printf '%-34s %-20s %-10s %-6s %8s %8s\n' $line
    done
  fi
  [ "$any" -eq 1 ] && exit 0
  exit 3
}

# A linked Task's result also reaches the chat as a native subagent
# notification; say so once (stderr, so --json stays clean) so a supervisor
# that blocked on run or wait ignores the duplicate report.
linked_result_notice() {
  task_linked "$1" || return 0
  echo "NOTE: $(basename "$1") is linked: its result is also delivered to the chat as a subagent notification (background-result); ignore that duplicate." >&2
}

# Blocking until there is something worth reporting: the attempt ended, the
# provider went quiet for longer than the stall threshold, or the stream carried
# an error. A long poll is only safe because it stops early on trouble.
do_wait() {
  [ "$wait_any" -eq 0 ] || do_wait_any
  require_task "${positionals[0]:-$wait_job}" || legacy_emit
  linked_result_notice "$task_dir"
  local end=$((SECONDS + poll_timeout)) current adir idle
  while attempt_running "$task_dir"; do
    # Re-resolve every pass: a concurrent retry can move the Task to a new
    # attempt, and a cached directory would report a dead stream forever.
    current="$(json_read "$task_dir/task.json" '.current_attempt')"
    adir="$task_dir/attempts/$current"
    # A 2.x client that is killed (timeout, cancel) writes a transport error
    # as it dies. Once the provider is gone the runner is only finalizing:
    # keep waiting for its result instead of reporting a live error.
    if attempt_stream_error "$adir" && provider_process_alive "$adir"; then
      wait_returned="provider_error"; break
    fi
    if [ "$no_stall_return" -eq 0 ]; then
      idle="$(attempt_liveness "$adir" | jq -r '.idle_seconds // empty')"
      case "$idle" in
        ''|*[!0-9]*) ;;
        *) if [ "$idle" -gt "$stall_threshold" ]; then wait_returned="stalled"; break; fi ;;
      esac
    fi
    if [ "$SECONDS" -ge "$end" ]; then break; fi
    sleep "$poll_interval"
  done
  emit_status
}

do_cancel() {
  require_task "${positionals[0]:-$wait_job}" || legacy_emit
  local current adir pid i stopped_sid=""
  lock_acquire "$task_dir"
  if task_is_terminal "$task_dir"; then lock_release; emit_status; fi
  current="$(json_read "$task_dir/task.json" '.current_attempt')"
  if attempt_running "$task_dir"; then
    adir="$task_dir/attempts/$current"
    pid="$(attempt_pid "$adir")"
    if [ -n "$pid" ] && attempt_alive "$adir"; then
      attempt_signal "$adir" TERM
      for i in {1..30}; do
        attempt_alive "$adir" || break
        sleep 0.1
      done
      if attempt_alive "$adir"; then
        attempt_signal "$adir" KILL
      fi
    fi
    record_changed_files "$adir" "$(json_read "$task_dir/task.json" '.cwd')"
    printf '%s\n' "Cancelled by the supervisor before the worker reported." >"$adir/worker-report.txt"
    attempt_write_result "$adir" "$(json_read "$task_dir/task.json" '.session_id // ""')" "" "" 130 cancelled cancelled none
    attempt_finalize "$task_dir" "$current" >/dev/null
    stopped_sid="$(json_read "$task_dir/task.json" '.session_id // ""')"
  elif [ -n "$current" ] && [ "$current" != "null" ] \
    && [ "$(task_state "$task_dir")" = "running" ]; then
    # Completion won the result-file race but had not yet folded its result.
    attempt_finalize "$task_dir" "$current" >/dev/null
  fi
  if [ "$keep_task" -eq 0 ]; then
    task_update "$task_dir" \
      '.state = "cancelled" | .outcome.supervisor = "cancelled" | .recommended_action = "none"
       | .disposition = {decision: "cancel", reason: $reason, at: $_now}' \
      --arg reason "${reason:-cancelled by the supervisor}"
    if [ "$keep_session" -eq 1 ]; then task_update "$task_dir" '.keep_session = true'; fi
    event_append "$task_dir" task_cancelled \
      "$(jq -c -n --arg reason "${reason:-cancelled by the supervisor}" '{reason: $reason}')"
  fi
  lock_release
  # After the kill: the client is gone, now make sure the turn is too.
  [ -z "$stopped_sid" ] || interrupt_linked_session "$task_dir" "$stopped_sid" cancel
  if [ "$keep_task" -eq 0 ]; then
    archive_finished_task_sessions "$task_dir" || true
  fi
  emit_status
}

do_policy() {
  local requested="${positionals[0]:-}"
  if [ -n "$requested" ]; then
    case "$requested" in
      off|explicit|auto)
        if [ "$repo_write" -eq 1 ]; then repo_conf_set "$policy_key" "$requested"; else conf_set "$policy_key" "$requested"; fi ;;
      *) die "invalid policy: $requested (want off|explicit|auto)" ;;
    esac
  fi
  local current worker researcher
  current="$(resolve_policy)"
  worker="$(conf_get "$model_key")"
  researcher="$(conf_get "$research_model_key")"
  if [ "$json_out" -eq 1 ]; then
    jq -n --arg policy "$current" --arg model "$worker" --arg conf "$conf_file" --arg agent "$agent_name" \
      --arg research "$researcher" \
      --argjson retention "$(conf_number "$retention_key" "$default_retention_days")" \
      --argjson raw_retention "$(conf_number "$raw_retention_key" "$default_raw_retention_days")" \
      '{delegation_policy: $policy, worker_model: (if $model == "" then null else $model end),
        research_model: (if $research != "" then $research elif $model != "" then $model else null end),
        agent: $agent, conf_file: $conf,
        retention_days: $retention, raw_retention_days: $raw_retention}'
  else
    echo "DELEGATION_POLICY: $current"
    echo "WORKER_MODEL: ${worker:-none}"
    echo "RESEARCH_MODEL: ${researcher:-${worker:-none}}"
    echo "CONF: $conf_file"
    echo "RETENTION_DAYS: $(conf_number "$retention_key" "$default_retention_days")"
    echo "RAW_RETENTION_DAYS: $(conf_number "$raw_retention_key" "$default_raw_retention_days")"
  fi
}

# "value<US>source" for one key (<US> = unit separator, so an empty value keeps
# its position). Source is the file that set it, "default" when FALLBACK
# applies, empty when nothing is set and there is no fallback.
config_entry() {
  local key="$1" fallback="${2-}" file value
  file="$(conf_get_from "$key")"
  if [ -n "$file" ]; then
    value="$(sed -n "s/^$key=//p" "$file" | tail -1)"
    printf '%s\x1f%s\n' "$value" "$file"
  elif [ -n "$fallback" ]; then
    printf '%s\x1fdefault\n' "$fallback"
  else
    printf '\x1f\n'
  fi
}

# The effective config for this cwd and where each value came from. A retention
# key or an unknown key in a repo file is warned about and ignored.
do_config() {
  local repo line key warnings=() warnings_json='[]' out_json w
  local policy policy_src
  local model_value model_src research_value research_src
  local readonly_value readonly_src stall_value stall_src link_value link_src
  local retention_value retention_src raw_value raw_src

  repo="$(repo_conf)"
  if [ "${positionals[0]:-}" = "unset" ]; then
    [ "$repo_write" -eq 1 ] \
      || die "removing a key is a repo operation: delegate.sh config --repo unset KEY"
    [ -n "${positionals[1]:-}" ] || die "config --repo unset requires a key"
    repo_conf_unset "${positionals[1]}"
    return 0
  fi
  [ "$repo_write" -eq 0 ] \
    || die "--repo with config means: delegate.sh config --repo unset KEY"

  # An invalid policy in a repo file is a hard error, as in the global file.
  policy="$(resolve_policy)"
  policy_src="$(conf_get_from "$policy_key")"

  if [ -n "$model" ]; then model_value="$model"; model_src="flag"; else
    IFS=$'\x1f' read -r model_value model_src <<<"$(config_entry "$model_key")"
  fi
  IFS=$'\x1f' read -r research_value research_src <<<"$(config_entry "$research_model_key")"
  # The runtime hands a researcher with no model of its own the worker's, so the
  # report shows that value and where it came from.
  if [ -z "$research_src" ]; then research_value="$model_value"; research_src="$model_src"; fi
  IFS=$'\x1f' read -r readonly_value readonly_src <<<"$(config_entry "$readonly_key" "$default_readonly_agents")"
  if [ -n "$stall_cli" ]; then stall_value="$stall_cli"; stall_src="flag"; else
    IFS=$'\x1f' read -r stall_value stall_src <<<"$(config_entry "$stall_key" "$default_stall_seconds")"
  fi
  IFS=$'\x1f' read -r link_value link_src <<<"$(config_entry "$link_key" "$default_link")"
  IFS=$'\x1f' read -r retention_value retention_src <<<"$(config_entry "$retention_key" "$default_retention_days")"
  IFS=$'\x1f' read -r raw_value raw_src <<<"$(config_entry "$raw_retention_key" "$default_raw_retention_days")"

  if [ -n "$repo" ]; then
    while IFS= read -r line; do
      case "$line" in ''|'#'*) continue ;; *=*) ;; *) continue ;; esac
      key="${line%%=*}"
      case "$key" in
        "$policy_key"|"$model_key"|"$research_model_key"|"$readonly_key"|"$stall_key"|"$link_key") ;;
        "$retention_key"|"$raw_retention_key")
          warnings+=("WARNING: $repo: $key is global only; ignored") ;;
        *) warnings+=("WARNING: $repo: unknown key $key; ignored") ;;
      esac
    done <"$repo"
  fi
  [ "${#warnings[@]}" -eq 0 ] || warnings_json="$(printf '%s\n' "${warnings[@]}" | jq -R . | jq -s .)"

  out_json="$(jq -n \
    --arg pk "$policy_key" --arg pv "$policy" --arg ps "${policy_src:-default}" \
    --arg mk "$model_key" --arg mv "$model_value" --arg ms "$model_src" \
    --arg rk "$research_model_key" --arg rv "$research_value" --arg rs "$research_src" \
    --arg ok "$readonly_key" --arg ov "$readonly_value" --arg os "${readonly_src:-default}" \
    --arg sk "$stall_key" --arg sv "$stall_value" --arg ss "${stall_src:-default}" \
    --arg lk "$link_key" --arg lv "$link_value" --arg ls "${link_src:-default}" \
    --arg tk "$retention_key" --arg tv "$retention_value" --arg ts "${retention_src:-default}" \
    --arg wk "$raw_retention_key" --arg wv "$raw_value" --arg ws "${raw_src:-default}" \
    --argjson warnings "$warnings_json" \
    '{($pk): {value: $pv, source: $ps},
      ($mk): {value: (if $ms == "" then null else $mv end),
              source: (if $ms == "" then "unset" else $ms end)},
      ($rk): {value: (if $rs == "" then null else $rv end),
              source: (if $rs == "" then "unset" else $rs end)},
      ($ok): {value: $ov, source: $os},
      ($sk): {value: $sv, source: $ss},
      ($lk): {value: $lv, source: $ls},
      ($tk): {value: $tv, source: $ts},
      ($wk): {value: $wv, source: $ws},
      warnings: $warnings}')"

  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "$out_json"
  else
    printf '%s\n' "$out_json" \
      | jq -r 'del(.warnings) | to_entries[] | "\(.key)=\(.value.value // "")  # \(.value.source)"'
  fi
  for w in ${warnings[@]+"${warnings[@]}"}; do printf '%s\n' "$w" >&2; done
}

# ---------------------------------------------------------------------- launch

preflight() {
  command -v opencode >/dev/null 2>&1 \
    || die "opencode not found on PATH — run scripts/install.sh --doctor" 127
  command -v jq >/dev/null 2>&1 \
    || die "jq not found on PATH (required to parse output) — run scripts/install.sh --doctor" 127
  require_supported_opencode
  if [ "$save_default" -eq 1 ]; then
    [ -n "$model" ] || die "--save-default requires --model"
    if [ "$repo_write" -eq 1 ]; then
      if [ "$role" = "researcher" ]; then repo_conf_set "$research_model_key" "$model"; else repo_conf_set "$model_key" "$model"; fi
    elif [ "$role" = "researcher" ]; then conf_set "$research_model_key" "$model"
    else conf_set "$model_key" "$model"
    fi
  fi
  local policy policy_source
  policy="$(resolve_policy)"
  policy_source="$(conf_get_from "$policy_key")"
  [ "$policy" != "off" ] \
    || die "OpenCode is disabled ($policy_key=off in ${policy_source:-$conf_file}); native subagents are unaffected. Enable OpenCode with: delegate.sh policy explicit"
  resolve_model
  ensure_agent
  mkdir -p "$state_root"
  prune_state
}

# The worker is started by cd-ing into its tree, and retries run from wherever
# the supervisor happens to be: record the tree as an absolute path.
resolve_cwd() {
  [ -n "$cwd" ] || return 0
  [ -d "$cwd" ] || die "working tree not found: $cwd"
  cwd="$(cd "$cwd" && pwd)"
}

task_title() {
  printf '%s' "$1" | sed -n '/[^[:space:]]/{s/^[[:space:]]*//;s/[[:space:]]*$//;p;q;}' | cut -c1-100
}

# spawn_attempt ATTEMPT_DIR — detach the runner and record its pid.
spawn_attempt() {
  local adir="$1" pid
  local args=(--__run "$adir" --timeout "$hard_timeout" --model "$model" --role "$role")
  if [ -n "$cwd" ]; then args+=(--cwd "$cwd"); fi
  if [ -n "$resume" ]; then args+=(--resume "$resume"); fi
  git_porcelain "${cwd:-$PWD}" >"$adir/git-before.txt"
  if command -v setsid >/dev/null 2>&1; then
    setsid bash "$self_path" "${args[@]}" "$spec" >/dev/null 2>"$adir/launcher.err" </dev/null &
  else
    nohup bash "$self_path" "${args[@]}" "$spec" >/dev/null 2>"$adir/launcher.err" </dev/null &
  fi
  pid=$!
  printf '%s\n' "$pid" >"$adir/pid"
  persist_process_identity "$adir/process.json" "$pid"
}

# Parallel delegations are allowed: well-scoped tasks in one tree do not fight.
# But the launch-to-finish tree diff cannot tell two workers apart, so say so
# once, on stderr, where it cannot corrupt --json output.
warn_shared_tree() {
  local exclude="${1:-}" others
  others="$(tasks_live_in_tree "$(worktree_key "${cwd:-$PWD}")" "$exclude" | paste -sd, - || true)"
  [ -n "$others" ] || return 0
  echo "NOTE: another delegation is live in this worktree ($others); changed_files cannot tell the two apart — compare worker_attributed_files" >&2
}

# A Task that finished and never got a decision is invisible until someone goes
# looking. Say so on stderr, scoped to this tree, so it cannot break --json and
# cannot nag about unrelated repos.
note_awaiting_tasks() {
  local pending count shown
  pending="$(tasks_awaiting_in_tree "$(worktree_key "${cwd:-$PWD}")")"
  [ -n "$pending" ] || return 0
  count="$(printf '%s\n' "$pending" | wc -l | tr -d ' ')"
  shown="$(printf '%s\n' "$pending" | sed -n '1,3p' | paste -sd, -)"
  if [ "$count" -gt 3 ]; then
    echo "NOTE: $count Task(s) in this worktree await your decision: $shown, … (+$((count - 3)) more; delegate.sh list --active)" >&2
  else
    echo "NOTE: $count Task(s) in this worktree await your decision: $shown" >&2
  fi
}

do_launch() {
  [ -n "$spec" ] || die "missing task spec"
  [[ "$launched_by" =~ ^[A-Za-z0-9_-]{1,64}$ ]] || die "--launched-by takes letters, digits, _ and -"
  [ -z "$launch_agent_id" ] || [[ "$launch_agent_id" =~ ^[A-Za-z0-9_.:-]{1,128}$ ]] || die "--agent-id: unsupported characters"
  inherit_session_role
  preflight
  resolve_cwd

  # Decided before the Task exists, so a --link usage error leaves nothing.
  # A Session resumed into a new Task keeps the server it was created on: a
  # linked one stays linked. A new Session follows OPENCODE_SUBAGENT_LINK.
  local resumed="$resume" prior
  [ -z "$resume" ] || [ -z "$link_flag" ] \
    || die "--link/--no-link choose the server for a new Session; --resume keeps its Session's own"
  if [ -n "$resume" ]; then
    link_mode="standalone"; link_reason=""; link_parent=""
    prior="$(session_owner_task "$resume")"
    if [ -n "$prior" ] && task_linked "$state_root/$prior"; then
      link_mode="linked"
      link_parent="$(json_read "$state_root/$prior/task.json" '.parent_session_id // ""')"
    fi
  else
    resolve_link
  fi

  task_id="task_$(date +%Y%m%d-%H%M%S)-$RANDOM"
  task_dir="$state_root/$task_id"
  while ! mkdir "$task_dir" 2>/dev/null; do
    task_id="task_$(date +%Y%m%d-%H%M%S)-$RANDOM"
    task_dir="$state_root/$task_id"
  done

  warn_shared_tree "$task_id"
  note_awaiting_tasks

  lock_acquire "$task_dir"
  task_create "$task_dir" "$task_id" "${cwd:-$PWD}" "$model" "$hard_timeout" "$(task_title "$spec")"
  task_update "$task_dir" '.launched_by = $by | .launch_agent_id = (if $aid == "" then null else $aid end)' \
    --arg by "$launched_by" --arg aid "$launch_agent_id"

  local adir sid="" tree="${cwd:-$PWD}"
  if [ "$link_mode" = linked ] && [ -z "$resume" ]; then
    oc_flags=(${svc_flags[@]+"${svc_flags[@]}"})
    local link_parent_was="$link_parent"
    if ! sid="$(create_linked_session "$task_dir" "$link_parent" "$agent_name $task_id/attempt_001")"; then
      link_mode="standalone"; link_reason="create_failed"; link_parent=""; sid=""
      echo "WARNING: could not create a linked session under $link_parent_was; task $task_id runs standalone (create_failed)" >&2
      oc_flags=(--standalone)
    fi
  fi
  record_link "$task_dir"
  [ "$link_mode" != linked ] || oc_flags=(${svc_flags[@]+"${svc_flags[@]}"})
  [ -z "$sid" ] || resume="$sid"
  adir="$(attempt_create "$task_dir" 1 initial "" "$resume" "$reason" "$spec")"
  attempt_register "$task_dir" attempt_001
  if [ -n "$sid" ] && ! link_session_to_tree "$task_dir" "$sid" "$tree"; then
    fail_linked_move "$task_dir" "$adir" "$sid" "$tree"
    lock_release
    return 0
  fi
  spawn_attempt "$adir"
  lock_release
  # A Session resumed into a brand-new Task is in use again: unarchive it so it
  # stays visible while the new Task runs. Its settle re-archives it.
  if [ -n "$resumed" ]; then
    set_session_archived "$task_dir" "$resumed" false 0 || true
  fi
}

# The newest Task that owns SESSION, or nothing.
session_owner_task() {
  local d found=""
  for d in "$state_root"/task_*/; do
    [ -f "${d}task.json" ] || continue
    [ "$(json_read "${d}task.json" '.session_id // ""')" = "$1" ] || continue
    found="$(basename "${d%/}")"
  done
  printf '%s' "$found"
}

do_retry() {
  require_task "${positionals[0]:-}" || die "cannot retry a pre-Task job directory; start a new task instead"
  spec="${positionals[1]:-}"
  [ -n "$spec" ] || die "retry requires a correction: delegate.sh retry TASK --reason R \"<correction>\""
  [ -n "$reason" ] || die "retry requires --reason (it becomes the durable supervisor decision)"
  local task_role_name
  task_role_name="$(task_role "$task_dir")"
  [ -z "$role_flag" ] || [ "$role_flag" = "$task_role_name" ] \
    || die "task $task_id runs the $task_role_name role; start a new task for --role $role_flag"
  set_role "$task_role_name"

  # The flag as given, before any default fills $model in: a bare retry keeps
  # the Task's model instead of whatever the config says now, and an explicit
  # --model overrides it (and is persisted below, so later retries keep the
  # new model). --save-default still requires the flag itself, never the
  # inherited model.
  local model_flag="$model" task_model
  [ "$save_default" -eq 0 ] || [ -n "$model_flag" ] || die "--save-default requires --model"
  task_model="$(json_read "$task_dir/task.json" '.model // ""')"
  [ "$task_model" != "null" ] || task_model=""
  if [ -z "$model_flag" ] && [ -n "$task_model" ]; then model="$task_model"; fi

  preflight

  # --link/--no-link pick the server of the new Session this retry creates.
  if [ -n "$link_flag" ]; then
    [ "$new_session" -eq 1 ] && [ -z "$resume" ] \
      || die "--link/--no-link on retry need --new-session (a reused Session keeps its server)"
    resolve_link
  fi

  local prev index session adir prev_session explicit_resume superseded
  lock_acquire "$task_dir"
  ! task_is_terminal "$task_dir" \
    || die "task $task_id is $(task_state "$task_dir"); it cannot be retried"
  ! attempt_running "$task_dir" \
    || die "attempt $(json_read "$task_dir/task.json" '.current_attempt') is still running; wait for it or: delegate.sh cancel $task_id --keep-task"
  prev="$(json_read "$task_dir/task.json" '.current_attempt')"
  index=$(( $(json_read "$task_dir/task.json" '.attempt_count') + 1 ))
  cwd="${cwd:-$(json_read "$task_dir/task.json" '.cwd')}"
  resolve_cwd
  session="$(json_read "$task_dir/task.json" '.session_id // ""')"
  [ "$session" != "null" ] || session=""
  prev_session="$session"
  explicit_resume="$resume"
  if [ "$new_session" -eq 1 ]; then session=""; fi
  if [ -n "$resume" ]; then session="$resume"; fi
  resume="$session"
  superseded=""
  if [ -n "$prev_session" ] && [ "$session" != "$prev_session" ]; then superseded="$prev_session"; fi

  # A new Session for a linked Task is a new linked child of the same parent,
  # unless --link/--no-link re-decided it above. The superseded Session stays
  # on the server it was created on: a linked one is never archived, a
  # standalone one is archived through --standalone.
  local prev_server
  prev_server="$(json_read "$task_dir/task.json" '.link // "standalone"')"
  [ -z "$link_flag" ] || record_link "$task_dir"
  use_task_server "$task_dir"
  local link_parent_id
  # The original parent is gone (deleted chat): nest under the current caller
  # when it can be linked, else run standalone with link_fallback recorded.
  if [ -z "$session" ] && [ -z "$link_flag" ] && task_linked "$task_dir"; then
    link_parent_id="$(json_read "$task_dir/task.json" '.parent_session_id // ""')"
    if [ "$(probe_service "$link_parent_id")" = not_found ]; then
      resolve_link
      if [ "$link_mode" != linked ] || [ "$link_parent" = "$link_parent_id" ]; then
        link_mode="standalone"; link_parent=""; link_reason="parent_not_found"
      fi
      event_append "$task_dir" link_parent_gone \
        "$(jq -c -n --arg o "$link_parent_id" --arg n "$link_parent" \
          '{parent_session_id: $o, new_parent_session_id: (if $n == "" then null else $n end)}')"
      record_link "$task_dir"
      use_task_server "$task_dir"
    fi
  fi
  if [ -z "$session" ] && task_linked "$task_dir"; then
    link_parent_id="$(json_read "$task_dir/task.json" '.parent_session_id // ""')"
    session="$(create_linked_session "$task_dir" "$link_parent_id" "$agent_name $task_id/$(attempt_id_for "$index")")" \
      || { lock_release; die "could not create a linked session under $link_parent_id for task $task_id" 1; }
    link_session_to_tree "$task_dir" "$session" "${cwd:-$PWD}" \
      || { provider_set_archived "$session" true || true; lock_release
           die "linked session $session could not be moved into ${cwd:-$PWD}; no worker was launched" 1; }
    resume="$session"
  fi

  if [ "$skip_decision" -eq 0 ]; then
    record_decision "$task_dir" retry "$reason" "$prev"
  fi

  # An explicit --model on this retry becomes the Task's model, so a later
  # bare retry inherits it rather than the model the Task started with.
  if [ -n "$model_flag" ]; then
    task_model="$(json_read "$task_dir/task.json" '.model // ""')"
    [ "$task_model" != "null" ] || task_model=""
    if [ "$task_model" != "$model" ]; then
      task_update "$task_dir" '.model = $model' --arg model "$model"
    fi
  fi

  adir="$(attempt_create "$task_dir" "$index" retry "$prev" "$session" "$reason" "$spec")"
  attempt_register "$task_dir" "$(attempt_id_for "$index")"
  spawn_attempt "$adir"
  lock_release
  # The superseded Session's purpose ended with the decision to replace it, so
  # archive it now instead of leaving it listed for the Task's remaining life.
  if [ -n "$superseded" ] && [ "$prev_server" != linked ]; then
    if task_linked "$task_dir"; then
      # retry --link: the Task is linked now, its old Session is not.
      oc_flags=(--standalone)
      if provider_set_archived "$superseded" true; then
        event_append "$task_dir" session_archived \
          "$(jq -c -n --arg s "$superseded" '{session_id: $s, root_session_id: $s}')"
      fi
      oc_flags=(${svc_flags[@]+"${svc_flags[@]}"})
    else
      set_session_archived "$task_dir" "$superseded" true || true
    fi
  fi
  # A different Session explicitly resumed into this Task is in use again.
  if [ -n "$explicit_resume" ] && [ "$explicit_resume" != "$prev_session" ]; then
    set_session_archived "$task_dir" "$explicit_resume" false 0 || true
  fi
}

# The legacy entrypoint: resume by session id. Reattach to whatever Task owns
# that session so the correction lands in the same audit trail.
do_resume() {
  local session="${positionals[0]:-}"
  spec="${positionals[1]:-}"
  [ -n "$session" ] || die "resume requires a session id: delegate.sh resume SESSION_ID \"<fix>\""
  [ -n "$spec" ] || die "resume requires a correction: delegate.sh resume SESSION_ID \"<fix>\""

  local d found="" candidate
  for d in "$state_root"/task_*/; do
    [ -f "${d}task.json" ] || continue
    [ "$(json_read "${d}task.json" '.session_id')" = "$session" ] || continue
    task_is_terminal "${d%/}" && continue
    candidate="$(basename "${d%/}")"
    [ -z "$found" ] || die "session $session belongs to multiple open Tasks ($found, $candidate); retry one by Task id"
    found="$candidate"
  done

  if [ -n "$found" ]; then
    positionals=("$found" "$spec")
    # A `decide retry` immediately before this already carries the reasoning;
    # don't record a second, emptier decision for the same correction.
    if [ -z "$reason" ] \
      && [ "$(json_read "$state_root/$found/task.json" '.disposition.decision // ""')" = "retry" ]; then
      reason="$(json_read "$state_root/$found/task.json" '.disposition.reason // ""')"
      skip_decision=1
    fi
    reason="${reason:-resumed by session id}"
    do_retry
    return
  fi

  resume="$session"
  do_launch
}

emit_launch() {
  if [ "$json_out" -eq 1 ]; then
    json_status "$task_dir"
  else
    echo "TASK: $task_id"
    echo "JOB: $task_id"
    echo "ATTEMPT: $(json_read "$task_dir/task.json" '.current_attempt')"
    print_watch "$task_dir/attempts/$(json_read "$task_dir/task.json" '.current_attempt')"
  fi
}

do_start() { do_launch; emit_launch; }

do_blocking_run() {
  do_launch
  if [ "$json_out" -ne 1 ]; then
    echo "TASK: $task_id"
    echo "JOB: $task_id"
  fi
  poll_timeout=$((hard_timeout + 60))
  # `run` promises to block until the attempt ends; only the hard timeout stops it.
  no_stall_return=1
  positionals=("$task_id")
  wait_job="$task_id"
  do_wait
}

# ---------------------------------------------------------------- verification
# Runs outside the worker's OpenCode turn, by the supervisor, and is recorded
# whether it passes or fails. A worker claiming its tests pass is not this.

# Re-executable and still legible in the audit record, unlike printf %q.
shell_quote() {
  local a out=""
  for a in "$@"; do
    case "$a" in
      ''|*[!A-Za-z0-9_./=:@,+-]*) out+="'${a//\'/\'\\\'\'}' " ;;
      *) out+="$a " ;;
    esac
  done
  printf '%s' "${out% }"
}

do_verify() {
  require_task "${positionals[0]:-}" || die "cannot verify a pre-Task job directory"
  local cmdline
  if [ "${#positionals[@]}" -gt 2 ]; then
    cmdline="$(shell_quote "${positionals[@]:1}")"
  else
    cmdline="${positionals[1]:-}"
  fi
  [ -n "$cmdline" ] || die "verify requires a command: delegate.sh verify TASK -- pnpm test"
  # A result measured while anything is still editing the tree means nothing —
  # this Task's own worker, or another Task's now that delegations run in
  # parallel.
  local siblings
  siblings="$(tasks_live_in_tree "$(worktree_key "$(json_read "$task_dir/task.json" '.cwd')")" "$task_id" | paste -sd, - || true)"
  [ -z "$siblings" ] \
    || die "another delegation is still editing this worktree ($siblings); verification must run outside every worker's turn"
  lock_acquire "$task_dir"
  ! attempt_running "$task_dir" \
    || die "attempt $(json_read "$task_dir/task.json" '.current_attempt') is still running; verification must run outside the worker's turn"

  local work vid vdir started ended code result
  work="${cwd:-$(json_read "$task_dir/task.json" '.cwd')}"
  vdir="$task_dir/verifications"
  mkdir -p "$vdir"
  vid="$(verification_next_id "$task_dir")"
  task_update "$task_dir" '.verification_count = (.verification_count + 1)'
  event_append "$task_dir" verification_started \
    "$(jq -c -n --arg id "$vid" --arg cmd "$cmdline" --arg cwd "$work" '{verification: $id, command: $cmd, cwd: $cwd}')"

  started="$(now_iso)"
  set +e
  ( cd "$work" && bash -c "$cmdline" ) >"$vdir/$vid.stdout" 2>"$vdir/$vid.stderr"
  code=$?
  set -e
  ended="$(now_iso)"
  case "$code" in
    0)       result="passed" ;;
    126|127) result="error" ;;
    *)       result="failed" ;;
  esac

  jq -n \
    --arg id "$vid" \
    --arg attempt "$(json_read "$task_dir/task.json" '.current_attempt')" \
    --arg command "$cmdline" \
    --arg cwd "$work" \
    --arg label "$label" \
    --arg started "$started" \
    --arg ended "$ended" \
    --argjson code "$code" \
    --arg result "$result" \
    --arg stdout_file "$vdir/$vid.stdout" \
    --arg stderr_file "$vdir/$vid.stderr" \
    --arg stdout_tail "$(tail -c 4000 "$vdir/$vid.stdout" 2>/dev/null || true)" \
    --arg stderr_tail "$(tail -c 4000 "$vdir/$vid.stderr" 2>/dev/null || true)" \
    '{verification_id: $id, attempt: $attempt, label: (if $label == "" then null else $label end),
      command: $command, cwd: $cwd, started_at: $started, ended_at: $ended,
      exit_code: $code, result: $result,
      stdout_file: $stdout_file, stderr_file: $stderr_file,
      stdout_tail: $stdout_tail, stderr_tail: $stderr_tail}' \
    | write_atomic "$vdir/$vid.json"

  task_update "$task_dir" \
    '.outcome.verification = $result
     | .last_verification = {id: $id, command: $command, result: $result, exit_code: $code, at: $_now}
     | .recommended_action = (if $result == "passed" then "inspect_diff"
                              elif $result == "error" then "repair_infrastructure"
                              else "resume_same_session" end)
     | .failure_class = (if $result == "passed" then .failure_class
                         elif $result == "error" then "verification_error"
                         else "verification_failed" end)' \
    --arg result "$result" --arg id "$vid" --arg command "$cmdline" --argjson code "$code"
  event_append "$task_dir" "verification_$result" \
    "$(jq -c -n --arg id "$vid" --arg cmd "$cmdline" --argjson code "$code" \
      --arg tail "$(tail -c 2000 "$vdir/$vid.stdout" 2>/dev/null || true)" \
      '{verification: $id, command: $cmd, exit_code: $code, output_tail: $tail}')"
  lock_release

  if [ "$json_out" -eq 1 ]; then
    cat "$vdir/$vid.json"
  else
    echo "VERIFICATION: $vid $result (exit $code)"
    echo "COMMAND: $cmdline"
    echo "CWD: $work"
    echo "--- OUTPUT ---"
    tail -c 4000 "$vdir/$vid.stdout" 2>/dev/null || true
    tail -c 4000 "$vdir/$vid.stderr" 2>/dev/null || true
  fi
  [ "$result" = "passed" ] && return 0
  [ "$result" != "error" ] || exit 2
  exit 1
}

# ------------------------------------------------------------------- decisions

# record_decision TASKDIR DECISION REASON [ATTEMPT] — caller holds the lock.
record_decision() {
  local dir="$1" decision="$2" why="$3" attempt="${4:-}"
  task_update "$dir" \
    '.disposition = {decision: $decision, reason: $reason, at: $_now}' \
    --arg decision "$decision" --arg reason "$why"
  event_append "$dir" supervisor_decision \
    "$(jq -c -n --arg decision "$decision" --arg reason "$why" --arg attempt "$attempt" \
      --arg verification "$(json_read "$dir/task.json" '.outcome.verification')" \
      --arg worker "$(json_read "$dir/task.json" '.outcome.worker')" \
      '{decision: $decision, reason: $reason,
        attempt: (if $attempt == "" then null else $attempt end),
        worker_outcome_at_decision: $worker,
        verification_at_decision: $verification}')"
}

do_decide() {
  require_task "${positionals[0]:-}" || die "cannot record a decision on a pre-Task job directory"
  local decision="${positionals[1]:-}"
  case "$decision" in
    accept|retry|reject|cancel|take_over|continue_waiting) ;;
    "") die "decide requires a decision: accept|retry|reject|cancel|take_over|continue_waiting" ;;
    *)  die "unknown decision: $decision (want accept|retry|reject|cancel|take_over|continue_waiting)" ;;
  esac
  case "$decision" in
    retry|reject|take_over)
      [ -n "$reason" ] || die "--reason is required for '$decision'" ;;
  esac
  if [ "$decision" = "cancel" ]; then
    positionals=("$task_id")
    do_cancel
    return
  fi
  lock_acquire "$task_dir"
  case "$decision" in
    accept|reject|take_over)
      ! attempt_running "$task_dir" \
        || die "attempt $(json_read "$task_dir/task.json" '.current_attempt') is still running; wait for it or cancel it first" ;;
  esac
  case "$(task_state "$task_dir"):$decision" in
    accepted:*|cancelled:*|taken_over:*|rejected:accept|rejected:reject|rejected:retry|rejected:continue_waiting)
      die "task $task_id is $(task_state "$task_dir"); decision '$decision' is not allowed" ;;
  esac

  record_decision "$task_dir" "$decision" "$reason" "$(json_read "$task_dir/task.json" '.current_attempt')"
  case "$decision" in
    accept)
      task_update "$task_dir" '.state = "accepted" | .outcome.supervisor = "accepted" | .recommended_action = "none"'
      event_append "$task_dir" task_accepted \
        "$(jq -c -n --arg reason "$reason" --arg verification "$(json_read "$task_dir/task.json" '.outcome.verification')" \
          '{reason: $reason, verification_at_acceptance: $verification}')" ;;
    reject)
      task_update "$task_dir" '.state = "rejected" | .outcome.supervisor = "rejected" | .recommended_action = "take_over"'
      event_append "$task_dir" task_rejected "$(jq -c -n --arg reason "$reason" '{reason: $reason}')" ;;
    take_over)
      task_update "$task_dir" '.state = "taken_over" | .outcome.supervisor = "taken_over" | .recommended_action = "none"'
      event_append "$task_dir" supervisor_takeover "$(jq -c -n --arg reason "$reason" '{reason: $reason}')" ;;
    retry)
      task_update "$task_dir" '.outcome.supervisor = "retry" | .recommended_action = "resume_same_session"' ;;
    continue_waiting)
      task_update "$task_dir" '.outcome.supervisor = "continue_waiting"' ;;
  esac
  case "$decision" in
    accept|reject|take_over)
      if [ "$keep_session" -eq 1 ]; then task_update "$task_dir" '.keep_session = true'; fi ;;
  esac
  lock_release
  case "$decision" in
    accept|reject|take_over) archive_finished_task_sessions "$task_dir" || true ;;
  esac
  emit_status
}

# ------------------------------------------------------------------ inspection

# Explicit retroactive sweep: archive the Sessions of every finished Task and
# every Superseded Session of a still-open Task. Idempotent. --dry-run lists
# the root Sessions it would patch and patches nothing. Per-Session failures
# (for example a Session deleted by hand) are counted in the summary; the
# sweep itself still exits 0, since a stale Session must not fail every run.
# A Session currently owned by an open Task is never swept, even when a
# finished Task's history still names it after adoption.
do_archive() {
  local d dir tid state current keep id kept=0 linked_kept=0 would=0 live_ids=" " seen_ids=" " ids="" roots=""
  session_archive_ok=0
  session_archive_fail=0
  for d in "$state_root"/task_*/; do
    [ -f "${d}task.json" ] || continue
    dir="${d%/}"
    case "$(task_state "$dir")" in
      accepted|rejected|cancelled|taken_over) continue ;;
    esac
    current="$(json_read "$dir/task.json" '.session_id // ""')"
    if [ -n "$current" ] && [ "$current" != "null" ]; then live_ids="$live_ids$current "; fi
  done
  for d in "$state_root"/task_*/; do
    [ -f "${d}task.json" ] || continue
    dir="${d%/}"
    tid="$(basename "$dir")"
    state="$(task_state "$dir")"
    current="$(json_read "$dir/task.json" '.session_id // ""')"
    [ "$current" != "null" ] || current=""
    keep="$(json_read "$dir/task.json" '.keep_session // false')"
    case "$state" in
      accepted|rejected|cancelled|taken_over)
        if [ "$keep" = "true" ]; then kept=$((kept + 1)); continue; fi
        ;;
    esac
    # Linked Sessions stay visible under their parent chat.
    if task_linked "$dir"; then
      linked_kept=$((linked_kept + 1))
      if [ "$dry_run" -eq 0 ]; then
        event_append "$dir" session_archive_skipped \
          "$(jq -c -n --arg s "$current" '{session_id: (if $s == "" then null else $s end), reason: "linked", sweep: true}')"
      fi
      continue
    fi
    ids="$(task_session_ids "$dir")"
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      case "$state" in
        accepted|rejected|cancelled|taken_over) ;;
        *) [ "$id" != "$current" ] || continue ;;
      esac
      case "$live_ids" in *" $id "*) continue ;; esac
      case "$seen_ids" in *" $id "*) continue ;; esac
      seen_ids="$seen_ids$id "
      roots+="$tid $id"$'\n'
      if [ "$dry_run" -eq 1 ]; then
        would=$((would + 1))
        if [ "$json_out" -eq 0 ]; then echo "WOULD ARCHIVE: $tid session $id"; fi
      else
        set_session_archived "$dir" "$id" true || true
      fi
    done <<<"$ids"
  done
  if [ "$json_out" -eq 1 ]; then
    printf '%s' "$roots" | jq -R -s \
      --argjson dry "$([ "$dry_run" -eq 1 ] && echo true || echo false)" \
      --argjson archived "$session_archive_ok" \
      --argjson failed "$session_archive_fail" \
      --argjson would "$would" \
      --argjson kept "$kept" \
      --argjson linked "$linked_kept" \
      '{dry_run: $dry,
        roots: [split("\n") | .[] | select(length > 0) | split(" ") | {task_id: .[0], session_id: .[1]}],
        archived_sessions: $archived, failed_sessions: $failed,
        would_archive: $would, kept_tasks: $kept, linked_tasks: $linked}'
    return 0
  fi
  if [ "$dry_run" -eq 1 ]; then
    echo "dry-run: $would session(s) would be archived; $kept finished Task(s) kept visible by --keep-session"
  else
    echo "archived $session_archive_ok session(s); $session_archive_fail failed; $kept finished Task(s) kept visible by --keep-session"
  fi
}

do_list() {
  note_awaiting_tasks
  local d rows
  rows="$(
    for d in "$state_root"/task_*/; do
      [ -f "${d}task.json" ] || continue
      jq -c '{task_id, title, state, outcome, attempt_count, current_attempt,
              session_id, model, cwd, created_at, updated_at,
              failure_class, recommended_action, verification_count}' "${d}task.json" 2>/dev/null || true
    done | jq -s --argjson active "$only_active" --argjson limit "$limit" \
      'sort_by(.updated_at) | reverse
       | (if $active == 1 then map(select(.state == "running" or .state == "awaiting_supervisor")) else . end)
       | .[0:$limit]'
  )"
  if [ "$json_out" -eq 1 ]; then
    echo "$rows"
  else
    if [ "$(echo "$rows" | jq 'length')" -eq 0 ]; then echo "no tasks in $state_root"; return 0; fi
    echo "$rows" | jq -r '
      (["TASK","STATE","WORKER","VERIF","ATT","UPDATED","TITLE"] | @tsv),
      (.[] | [.task_id, .state, .outcome.worker, .outcome.verification,
              (.attempt_count | tostring), .updated_at, (.title // "-")] | @tsv)' \
      | column -t -s "$(printf '\t')" 2>/dev/null \
      || echo "$rows" | jq -r '.[] | "\(.task_id)  \(.state)  \(.outcome.worker)  \(.title // "-")"'
  fi
}

do_show() {
  require_task "${positionals[0]:-}" || legacy_emit
  lock_acquire "$task_dir"
  if [ "$json_out" -eq 1 ]; then json_task "$task_dir" --full; lock_release; return 0; fi
  json_task "$task_dir" --full | jq -r '
    "TASK: \(.task_id)",
    "TITLE: \(.title // "-")",
    "STATE: \(.state)",
    "CWD: \(.cwd)",
    "MODEL: \(.model)   AGENT: \(.agent)",
    "LAUNCHED BY: \(.launched_by // "shell")\(if .launch_agent_id then " agent=\(.launch_agent_id)" else "" end)",
    "SESSION: \(.session_id // "unknown")",
    "LINK: \(.link // "standalone")\(if .parent_session_id then " parent=\(.parent_session_id)" else "" end)\(if .link_fallback_reason then " fallback=\(.link_fallback_reason)" else "" end)",
    "OUTCOME: transport=\(.outcome.transport) worker=\(.outcome.worker) verification=\(.outcome.verification) supervisor=\(.outcome.supervisor)",
    (if .failure_class then "FAILURE: \(.failure_class)" else empty end),
    "NEXT: \(.recommended_action)",
    (if .disposition then "DISPOSITION: \(.disposition.decision) — \(.disposition.reason // "no reason recorded") (\(.disposition.at))" else empty end),
    "",
    "ATTEMPTS (\(.attempt_count)):",
    (.attempts[] |
      "  \(.attempt_id) \(.kind)\(if .retry_of then " of \(.retry_of)" else "" end)"
      + " session=\(.session_id // .requested_session // "-")"
      + " transport=\(.transport) worker=\(.worker)"
      + "\(if .failure_class then " failure=\(.failure_class)" else "" end)"
      + "\(if .authoritative == false then " [stale]" else "" end)"),
    "",
    "VERIFICATIONS (\(.verifications | length)):",
    (.verifications[] | "  \(.verification_id) \(.result) exit=\(.exit_code) — \(.command)"),
    "",
    "HISTORY:",
    (.events[] | "  \(.seq | tostring) \(.ts) \(.type)"
      + "\(if .attempt then " attempt=\(.attempt)" else "" end)"
      + "\(if .verification then " \(.verification)" else "" end)"
      + "\(if .command then " command=\(.command)" else "" end)"
      + "\(if .decision then " decision=\(.decision)" else "" end)"
      + "\(if .question then " question=\(.question)" else "" end)"
      + "\(if .reason then " — \(.reason)" else "" end)")'
  lock_release
}

do_attempts() {
  require_task "${positionals[0]:-}" || legacy_emit
  local a out
  lock_acquire "$task_dir"
  out="$(for a in "$task_dir"/attempts/attempt_*/; do [ -d "$a" ] && json_attempt "${a%/}"; done | jq -s '.')"
  if [ "$json_out" -eq 1 ]; then echo "$out"; else
    echo "$out" | jq -r '.[] |
      "\(.attempt_id) \(.kind)\(if .retry_of then " (retry of \(.retry_of))" else "" end)",
      "  request: \(.attempt_dir)/request.md",
      "  session: \(.session_id // .requested_session // "-")  reused=\(.session_reused)",
      "  transport=\(.transport) worker=\(.worker) exit=\(.exit_code // "-")",
      "  reason: \(.reason // "-")",
      ""'
  fi
  lock_release
}

do_events() {
  require_task "${positionals[0]:-}" || legacy_emit
  lock_acquire "$task_dir"
  if [ "$json_out" -eq 1 ]; then
    jq -s '.' "$task_dir/events.jsonl"
  else
    jq -r '"\(.seq)\t\(.ts)\t\(.type)\t\(. | del(.seq, .ts, .type) | tojson)"' "$task_dir/events.jsonl"
  fi
  lock_release
}

do_logs() {
  require_task "${positionals[0]:-}" || legacy_emit
  local attempt file
  attempt="${positionals[1]:-$(json_read "$task_dir/task.json" '.current_attempt')}"
  [ -n "$attempt" ] && [ "$attempt" != "null" ] || die "task $task_id has no attempts yet"
  [ -d "$task_dir/attempts/$attempt" ] || die "unknown attempt: $attempt (see: delegate.sh attempts $task_id)"
  case "$stream" in
    report)   file="worker-report.txt" ;;
    request)  file="request.md" ;;
    raw)      file="raw.jsonl" ;;
    stderr)   file="stderr.log" ;;
    progress) file="provider-progress.json" ;;
    result)   file="result.json" ;;
    meta)     file="meta.json" ;;
    changed)  file="changed-files.txt" ;;
    *) die "unknown stream: $stream (want report|request|raw|stderr|progress|result|meta|changed)" ;;
  esac
  [ -f "$task_dir/attempts/$attempt/$file" ] \
    || die "no $stream for $task_id/$attempt (retention may have pruned it)"
  cat "$task_dir/attempts/$attempt/$file"
}

# Recover a valid final STATUS block that reached raw.jsonl after the runner
# had already saved no_report. Preserve the supervisor's later disposition and
# verification; only the worker result and its derived Task fields change.
sync_recovered_result() {
  local dir="$1" attempt="$2" worker="$3"
  task_update "$dir" '
    .outcome.worker = $worker
    | .failure_class = (if $worker == "blocked" then "worker_blocked" else null end)
    | if .state == "awaiting_supervisor" then
        .recommended_action = (if $worker == "blocked" then "supervisor_decision" else "verify" end)
        | .outcome.supervisor = (if $worker == "blocked" then "decision_required" else "pending" end)
      else . end' --arg worker "$worker"
  if ! jq -e --arg attempt "$attempt" 'select(.type == "result_recovered" and .attempt == $attempt)' \
    "$dir/events.jsonl" >/dev/null 2>&1; then
    event_append "$dir" result_recovered \
      "$(jq -c -n --arg attempt "$attempt" --arg worker "$worker" \
        '{attempt: $attempt, source: "raw_final_stream", old_worker: "no_report", worker: $worker}')"
  fi
}

recover_final_report() {
  local dir="$1" attempt adir raw report parsed worker result_worker tmp
  attempt="$(json_read "$dir/task.json" '.current_attempt')"
  [ -n "$attempt" ] && [ "$attempt" != null ] || return 1
  adir="$dir/attempts/$attempt"
  raw="$adir/raw.jsonl"
  [ -f "$adir/result.json" ] || return 1
  [ "$(json_read "$adir/result.json" '.transport')" = finished ] || return 1
  [ "$(json_read "$adir/result.json" '.authoritative')" = true ] || return 1
  result_worker="$(json_read "$adir/result.json" '.worker')"
  if [ "$result_worker" != no_report ]; then
    [ "$(json_read "$adir/result.json" '.recovered_from_stream')" = true ] || return 1
    if [ "$(json_read "$dir/task.json" '.outcome.worker')" = "$result_worker" ] \
      && jq -e --arg attempt "$attempt" 'select(.type == "result_recovered" and .attempt == $attempt)' \
        "$dir/events.jsonl" >/dev/null 2>&1; then return 1; fi
    lock_acquire "$dir"
    sync_recovered_result "$dir" "$attempt" "$result_worker"
    lock_release
    echo report_recovered
    return 0
  fi
  [ "$result_worker" = no_report ] || return 1
  [ "$(json_read "$dir/task.json" '.outcome.worker')" = no_report ] || return 1
  [ -s "$raw" ] || return 1

  report="$(stream_final_report "$raw")"
  [ -n "$report" ] || return 1
  tmp="$adir/recovered-report.$$.tmp"
  printf '%s\n' "$report" >"$tmp"
  parsed="$(parse_worker_report "$tmp")"
  worker="$(jq -r .worker <<<"$parsed")"
  case "$worker" in done|done_with_concerns|blocked) ;; *) rm -f "$tmp"; return 1 ;; esac

  lock_acquire "$dir"
  # A concurrent supervisor may have retried or cancelled while we parsed.
  if [ "$(json_read "$dir/task.json" '.current_attempt')" != "$attempt" ] \
    || [ "$(json_read "$adir/result.json" '.worker')" != no_report ]; then
    lock_release
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$adir/worker-report.txt"
  jq --argjson parsed "$parsed" --arg report "$report" '
    def normalize_reported_path:
      gsub("`"; "") | sub("^[[:space:]]+"; "") | sub("[[:space:]]+$"; "")
      | sub("^\\./"; "") | sub("[[:space:]]*\\(.*$"; "")
      | sub("[[:space:]]+[-\u2014\u2013][[:space:]].*$"; "")
      | sub("[[:space:]]+$"; "");
    . + $parsed
    | .report = ($report + "\n")
    | .recovered_from_stream = true
    | .failure_class = (if $parsed.worker == "blocked" then "worker_blocked" else null end)
    | .recommended_action = (if $parsed.worker == "blocked" then "supervisor_decision" else "verify" end)
    | (.worker_files_changed | map(normalize_reported_path) | map(select(length > 0 and (test("[[:space:]]") | not)))) as $claimed
    | .worker_attributed_files = (.changed_files | map(select(. as $f | $claimed | index($f))))
    | .unattributed_files = (.changed_files - .worker_attributed_files)' "$adir/result.json" \
    | write_atomic "$adir/result.json"
  sync_recovered_result "$dir" "$attempt" "$worker"
  lock_release
  echo report_recovered
}

do_recover() {
  local d id out repaired results=()
  for d in "$state_root"/task_*/; do
    [ -f "${d}task.json" ] || continue
    id="$(basename "${d%/}")"
    if [ "$reports_only" -eq 1 ]; then out=unchanged; else out="$(reconcile_task "${d%/}")"; fi
    repaired="$(recover_final_report "${d%/}" || true)"
    [ -z "$repaired" ] || out="${out}+${repaired}"
    results+=("$(jq -c -n --arg id "$id" --arg finding "$out" \
      --arg state "$(task_state "${d%/}")" \
      --arg attempt "$(json_read "${d}task.json" '.current_attempt')" \
      '{task_id: $id, reconciliation: $finding, state: $state, current_attempt: $attempt}')")
  done
  if [ "${#results[@]}" -eq 0 ]; then
    [ "$json_out" -eq 1 ] && echo '[]' || echo "no tasks in $state_root"
    return 0
  fi
  if [ "$json_out" -eq 1 ]; then
    printf '%s\n' "${results[@]}" | jq -s '.'
  else
    printf '%s\n' "${results[@]}" | jq -r '"\(.task_id)  \(.reconciliation)  state=\(.state)  attempt=\(.current_attempt // "-")"'
  fi
}

# -------------------------------------------------------------------- dispatch

# The flag as given, before the default fills it in: retry needs to tell
# "no --role" (keep the Task's) from an explicit one.
role_flag="$role"
set_role "$role"

if [ -n "$runner_attemptdir" ]; then
  spec="${positionals[0]:-}"
  do_run
  exit 0
fi

# Without this, `delegate.sh --any T1 T2` would fall through to a launch and
# start a delegation whose task text is a task id.
[ "$wait_any" -eq 0 ] || [ "$op" = "wait" ] || [ -n "$wait_job" ] \
  || die "--any applies to wait: delegate.sh wait --any TASK [TASK...]"

case "$op" in
  "")
    if [ -n "$wait_job" ]; then op="wait"; else op="start"; spec="${positionals[0]:-}"; fi
    ;;
  start|run) spec="${positionals[0]:-}" ;;
esac

# One resolved value for every op, so `wait` and the liveness JSON agree. What
# the flag/env said is kept first: `config` reports such a value as a flag's.
stall_cli="$stall_threshold"
resolve_stall_threshold

case "$op" in
  start)    do_start ;;
  run)      do_blocking_run ;;
  retry)    do_retry; emit_launch ;;
  resume)   do_resume; emit_launch ;;
  status)   do_status ;;
  wait)     do_wait ;;
  cancel)   do_cancel ;;
  verify)   do_verify ;;
  decide)   do_decide ;;
  list)     do_list ;;
  show)     do_show ;;
  attempts) do_attempts ;;
  events)   do_events ;;
  logs)     do_logs ;;
  recover)  do_recover ;;
  archive)  do_archive ;;
  policy)   do_policy ;;
  config)   do_config ;;
  link-status) do_link_status ;;
  *)        die "unknown operation: $op" ;;
esac
